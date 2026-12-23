#!/usr/bin/env python3
"""Helper for scripts/soak/host_wake_guard.sh.

Stdlib-only JSON/log helpers:
  parse-log        parse saved pmset (`pmset -g log`) or host-wake-guard logs,
                   summarize sleep/clamshell/wake events, fail on sleep/gaps
  write-json       atomically write guard state JSON from key=value/TSV files
  show-status      print guard monitor state and return 0 (clean) / 1 (dirty)
  verify-preflight print saved preflight state and return 0 (clean) / 1 (dirty)

Exit codes: 0 clean/pass, 1 violation/fail, 3 missing/unusable input.
Compatible with Python 3.8+ (stdlib only).
"""

import argparse
import datetime
import json
import os
import re
import sys
import time

SCHEMA_VERIFY = "pgrust-host-wake-guard-verify/1"
PMSET_LINE_RE = re.compile(
    r"^(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2} [+-]\d{4})\s+(\S+)\s+(.*)$"
)
GUARD_LINE_RE = re.compile(r"^(\S+)\s+host_wake_guard\s+(.*)$")
KV_RE = re.compile(r"([A-Za-z0-9_]+)=([^\s]+)")
INT_RE = re.compile(r"^-?\d+$")
FLOAT_RE = re.compile(r"^-?\d+\.\d+$")


def iso_utc(epoch):
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(int(epoch)))


def parse_epoch_or_iso(text):
    text = text.strip()
    if INT_RE.match(text):
        return int(text)
    value = text
    if value.endswith("Z"):
        value = value[:-1] + "+00:00"
    dt = datetime.datetime.fromisoformat(value)
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=datetime.timezone.utc)
    return int(dt.timestamp())


def parse_pmset_ts(text):
    dt = datetime.datetime.strptime(text, "%Y-%m-%d %H:%M:%S %z")
    return int(dt.timestamp())


def parse_scalar(value):
    if value == "true":
        return True
    if value == "false":
        return False
    if value == "null":
        return None
    if INT_RE.match(value):
        return int(value)
    if FLOAT_RE.match(value):
        return float(value)
    return value


def atomic_write(path, text):
    directory = os.path.dirname(os.path.abspath(path))
    if directory and not os.path.isdir(directory):
        os.makedirs(directory)
    tmp = "%s.tmp.%d" % (path, os.getpid())
    with open(tmp, "w", encoding="utf-8") as handle:
        handle.write(text)
    os.replace(tmp, path)


def read_lines(path):
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as handle:
            return handle.read().splitlines()
    except OSError as exc:
        sys.stderr.write("host_wake_guard: cannot read %s: %s\n" % (path, exc))
        return None


def parse_pmset_events(lines, since, until):
    events = []
    for line in lines:
        match = PMSET_LINE_RE.match(line.strip())
        if not match:
            continue
        stamp, kind, message = match.groups()
        try:
            epoch = parse_pmset_ts(stamp)
        except ValueError:
            continue
        message = message.strip()
        clamshell = "Clamshell Sleep" in message
        enter_sleep = "Entering Sleep state" in message
        enter_darkwake = "Entering DarkWake state" in message
        # "DarkWake from ..." contains "Wake from"; only a full Wake closes a
        # sleep episode (DarkWake cycles inside clamshell sleep do not).
        wake_from = (
            message.startswith("Wake from")
            or "FullWake from" in message
            or (
                kind == "Wake"
                and "Wake from" in message
                and not message.startswith("DarkWake from")
            )
        )
        darkwake_from = message.startswith("DarkWake from")
        if not (clamshell or enter_sleep or wake_from or darkwake_from):
            continue
        if until is not None and epoch > until:
            continue
        events.append(
            {
                "epoch": epoch,
                "at": iso_utc(epoch),
                "raw_at": stamp,
                "source": "pmset",
                "kind": kind,
                "message": message,
                "clamshell": clamshell,
                "enter_sleep": enter_sleep,
                "enter_darkwake": enter_darkwake,
                "wake_from": wake_from,
                "darkwake_from": darkwake_from,
            }
        )
    events.sort(key=lambda item: (item["epoch"], item["kind"]))
    return events


def build_pmset_summary(events, since, until, max_sleep_s):
    # Sleep episodes span DarkWake cycles: they start at Entering Sleep /
    # Clamshell Sleep and end at a full Wake from. Individual sleep-state
    # intervals (Entering Sleep -> next DarkWake/Wake) are also reported.
    episodes = []
    current = None
    for event in events:
        if event["clamshell"] or event["enter_sleep"]:
            if current is None:
                current = {
                    "start_epoch": event["epoch"],
                    "start_at": event["at"],
                    "trigger": event["message"],
                    "clamshell": bool(event["clamshell"]),
                }
            elif event["clamshell"]:
                current["clamshell"] = True
        if event["wake_from"] and current is not None:
            current["end_epoch"] = event["epoch"]
            current["end_at"] = event["at"]
            episodes.append(current)
            current = None
    if current is not None:
        end_epoch = until
        if end_epoch is None:
            end_epoch = int(time.time())
        if end_epoch < current["start_epoch"]:
            end_epoch = current["start_epoch"]
        current["end_epoch"] = end_epoch
        current["end_at"] = iso_utc(end_epoch)
        current["incomplete"] = True
        episodes.append(current)

    window_start = since if since is not None else None
    window_end = until
    clipped = []
    max_episode_s = 0
    total_episode_s = 0
    for episode in episodes:
        start = episode["start_epoch"]
        end = episode["end_epoch"]
        if window_start is not None and end < window_start:
            continue
        if window_end is not None and start > window_end:
            continue
        clip_start = max(start, window_start) if window_start is not None else start
        clip_end = min(end, window_end) if window_end is not None else end
        if clip_end < clip_start:
            continue
        duration = int(clip_end - clip_start)
        item = {
            "start_epoch": clip_start,
            "start_at": iso_utc(clip_start),
            "end_epoch": clip_end,
            "end_at": iso_utc(clip_end),
            "duration_s": duration,
            "trigger": episode["trigger"],
            "clamshell": bool(episode["clamshell"]),
            "incomplete": bool(episode.get("incomplete", False)),
        }
        clipped.append(item)
        if duration > max_episode_s:
            max_episode_s = duration
        total_episode_s += duration

    # Individual sleep-state intervals for total_sleep_s and diagnostics.
    sleep_state_intervals = []
    state_start = None
    for event in events:
        if event["enter_sleep"] and state_start is None:
            state_start = event["epoch"]
        if (event["wake_from"] or event["darkwake_from"]) and state_start is not None:
            sleep_state_intervals.append((state_start, event["epoch"]))
            state_start = None
    if state_start is not None:
        end_epoch = until if until is not None else int(time.time())
        if end_epoch < state_start:
            end_epoch = state_start
        sleep_state_intervals.append((state_start, end_epoch))
    total_sleep_state_s = 0
    for start, end in sleep_state_intervals:
        if window_start is not None and end < window_start:
            continue
        if window_end is not None and start > window_end:
            continue
        clip_start = max(start, window_start) if window_start is not None else start
        clip_end = min(end, window_end) if window_end is not None else end
        if clip_end > clip_start:
            total_sleep_state_s += int(clip_end - clip_start)

    in_window = []
    for event in events:
        if since is not None and event["epoch"] < since:
            continue
        if until is not None and event["epoch"] > until:
            continue
        in_window.append(event)

    sleep_events = sum(1 for event in in_window if event["enter_sleep"])
    clamshell_events = sum(1 for event in in_window if event["clamshell"])
    wake_events = sum(1 for event in in_window if event["wake_from"])
    darkwake_events = sum(1 for event in in_window if event["darkwake_from"])
    clamshell_episodes = sum(1 for item in clipped if item["clamshell"])
    incomplete = any(item["incomplete"] for item in clipped)

    violations = []
    if max_episode_s > max_sleep_s:
        violations.append(
            {
                "kind": "sleep_interval",
                "detail": "max_sleep_s=%d exceeds allowed %d"
                % (max_episode_s, max_sleep_s),
            }
        )
    if clamshell_events > 0 or clamshell_episodes > 0:
        violations.append(
            {
                "kind": "clamshell_sleep",
                "detail": "clamshell sleep detected (events=%d episodes=%d)"
                % (clamshell_events, clamshell_episodes),
            }
        )
    if incomplete:
        violations.append(
            {
                "kind": "incomplete_sleep",
                "detail": "sleep episode has no Wake from event in window",
            }
        )
    clean = len(violations) == 0
    summary = {
        "schema": SCHEMA_VERIFY,
        "source_format": "pmset",
        "events_total": len(events),
        "events_in_window": len(in_window),
        "sleep_events": sleep_events,
        "clamshell_events": clamshell_events,
        "wake_events": wake_events,
        "darkwake_events": darkwake_events,
        "max_sleep_s": int(max_episode_s),
        "total_sleep_s": int(total_sleep_state_s),
        "total_episode_s": int(total_episode_s),
        "clamshell_sleep_episodes": clamshell_episodes,
        "incomplete_sleep": bool(incomplete),
        "episodes": clipped,
        "violations": violations,
        "clean": clean,
    }
    event_rows = []
    for event in in_window:
        types = []
        if event["enter_sleep"]:
            types.append("sleep")
        if event["clamshell"]:
            types.append("clamshell")
        if event["wake_from"]:
            types.append("wake")
        if event["darkwake_from"]:
            types.append("darkwake")
        for event_type in types:
            event_rows.append(
                {
                    "epoch": event["epoch"],
                    "at": event["at"],
                    "type": event_type,
                    "detail": event["message"],
                }
            )
    summary["events"] = event_rows
    return summary


def parse_monitor_events(lines, since, until):
    events = []
    for line in lines:
        stripped = line.strip()
        match = GUARD_LINE_RE.match(stripped)
        if not match:
            continue
        stamp, rest = match.groups()
        fields = dict(KV_RE.findall(rest))
        epoch_text = fields.get("epoch", "")
        try:
            epoch = int(epoch_text) if INT_RE.match(epoch_text) else parse_epoch_or_iso(stamp)
        except (ValueError, TypeError):
            continue
        if until is not None and epoch > until:
            continue
        events.append(
            {
                "epoch": epoch,
                "at": iso_utc(epoch),
                "stamp": stamp,
                "fields": fields,
            }
        )
    events.sort(key=lambda item: item["epoch"])
    return events


def build_monitor_summary(events, since, until, max_sleep_s):
    in_window = []
    for event in events:
        if since is not None and event["epoch"] < since:
            continue
        if until is not None and event["epoch"] > until:
            continue
        in_window.append(event)

    violations = []
    sleep_intervals = []
    clamshell_events = 0
    sleep_events = 0
    wake_events = 0
    incomplete = False
    end_clean_value = None
    for event in in_window:
        fields = event["fields"]
        name = fields.get("event", "")
        if name == "violation":
            kind = fields.get("kind", "unknown")
            gap_text = fields.get("gap_s", "")
            gap_s = int(gap_text) if INT_RE.match(gap_text) else 0
            detail = fields.get("detail", kind)
            violations.append(
                {
                    "epoch": event["epoch"],
                    "at": event["at"],
                    "kind": kind,
                    "detail": detail,
                }
            )
            if kind in ("wall_gap", "pmset_sleep", "sleep_interval"):
                sleep_events += 1
                if gap_s > 0:
                    sleep_intervals.append(
                        {
                            "start_epoch": event["epoch"] - gap_s,
                            "start_at": iso_utc(event["epoch"] - gap_s),
                            "end_epoch": event["epoch"],
                            "end_at": event["at"],
                            "duration_s": gap_s,
                            "trigger": kind,
                            "clamshell": False,
                            "incomplete": False,
                        }
                    )
            elif kind in ("clamshell_closed", "clamshell_sleep"):
                clamshell_events += 1
            elif kind == "incomplete_sleep":
                incomplete = True
            elif kind == "wake" or kind == "pmset_wake":
                wake_events += 1
        elif name == "end":
            clean_text = fields.get("clean", "")
            if clean_text in ("true", "false"):
                end_clean_value = clean_text == "true"

    max_interval_s = 0
    total_sleep_s = 0
    for item in sleep_intervals:
        if item["duration_s"] > max_interval_s:
            max_interval_s = item["duration_s"]
        total_sleep_s += item["duration_s"]

    if max_interval_s > max_sleep_s and not any(
        v["kind"] in ("wall_gap", "pmset_sleep", "sleep_interval") for v in violations
    ):
        violations.append(
            {
                "kind": "sleep_interval",
                "detail": "max_sleep_s=%d exceeds allowed %d"
                % (max_interval_s, max_sleep_s),
            }
        )
    if clamshell_events > 0 and not any(
        v["kind"] in ("clamshell_closed", "clamshell_sleep") for v in violations
    ):
        violations.append(
            {
                "kind": "clamshell_sleep",
                "detail": "clamshell sleep/closed-lid event(s)=%d" % clamshell_events,
            }
        )
    if end_clean_value is False and not violations:
        violations.append(
            {
                "kind": "guard_dirty",
                "detail": "monitor log ended with clean=false",
            }
        )
    clean = len(violations) == 0
    return {
        "schema": SCHEMA_VERIFY,
        "source_format": "monitor",
        "events_total": len(events),
        "events_in_window": len(in_window),
        "sleep_events": sleep_events,
        "clamshell_events": clamshell_events,
        "wake_events": wake_events,
        "darkwake_events": 0,
        "max_sleep_s": int(max_interval_s),
        "total_sleep_s": int(total_sleep_s),
        "total_episode_s": int(total_sleep_s),
        "clamshell_sleep_episodes": clamshell_events,
        "incomplete_sleep": bool(incomplete),
        "episodes": sleep_intervals,
        "violations": violations,
        "clean": clean,
        "events": [],
    }


def format_verify_text(summary):
    lines = []
    since = summary.get("since_epoch")
    until = summary.get("until_epoch")
    lines.append(
        "host_wake_guard verify-log: source=%s format=%s"
        % (summary["source"], summary["source_format"])
    )
    lines.append(
        "  window: since=%s until=%s max_sleep_s_allowed=%s"
        % (
            since if since is not None else "begin",
            until if until is not None else "end",
            summary["max_sleep_s_allowed"],
        )
    )
    lines.append(
        "  events: total=%d in_window=%d sleep_events=%d clamshell_events=%d wake_events=%d darkwake_events=%d"
        % (
            summary["events_total"],
            summary["events_in_window"],
            summary["sleep_events"],
            summary["clamshell_events"],
            summary["wake_events"],
            summary["darkwake_events"],
        )
    )
    lines.append(
        "  sleep: max_sleep_s=%d total_sleep_s=%d incomplete=%s"
        % (
            summary["max_sleep_s"],
            summary["total_sleep_s"],
            "yes" if summary["incomplete_sleep"] else "no",
        )
    )
    episodes = summary.get("episodes", [])
    if episodes:
        longest = max(episodes, key=lambda item: item["duration_s"])
        lines.append(
            "  longest_sleep: start=%s end=%s duration_s=%d trigger=%s"
            % (
                longest["start_at"],
                longest["end_at"],
                longest["duration_s"],
                longest["trigger"].replace("\n", " ")[:120],
            )
        )
    for violation in summary.get("violations", []):
        lines.append(
            "  violation: kind=%s detail=%s"
            % (violation.get("kind", "unknown"), violation.get("detail", ""))
        )
    lines.append(
        "  result=%s clean=%s"
        % ("PASS" if summary["clean"] else "FAIL", "true" if summary["clean"] else "false")
    )
    return "\n".join(lines) + "\n"


def cmd_parse_log(args):
    lines = read_lines(args.file)
    if lines is None:
        return 3
    try:
        since = parse_epoch_or_iso(args.since) if args.since is not None else None
        until = parse_epoch_or_iso(args.until) if args.until is not None else None
    except ValueError as exc:
        sys.stderr.write("host_wake_guard: invalid --since/--until: %s\n" % exc)
        return 2
    if args.max_sleep_s < 0:
        sys.stderr.write("host_wake_guard: --max-sleep-s must be >= 0\n")
        return 2
    if since is not None and until is not None and since > until:
        sys.stderr.write("host_wake_guard: --since is after --until\n")
        return 2

    monitor_raw = parse_monitor_events(lines, since, until)
    pmset_raw = parse_pmset_events(lines, since, until)
    if monitor_raw:
        summary = build_monitor_summary(monitor_raw, since, until, args.max_sleep_s)
    elif pmset_raw or any(
        "Entering Sleep state" in line or "Clamshell Sleep" in line or "Wake from" in line
        for line in lines
    ):
        summary = build_pmset_summary(pmset_raw, since, until, args.max_sleep_s)
    else:
        sys.stderr.write(
            "host_wake_guard: no pmset sleep/wake events or monitor log lines found in %s\n"
            % args.file
        )
        return 3

    summary["source"] = args.file
    summary["since_epoch"] = since
    summary["until_epoch"] = until
    summary["max_sleep_s_allowed"] = args.max_sleep_s
    # Keep events out of the persisted JSON only if requested? Keep them: small
    # for monitor logs (only pmset-style events/window) and useful evidence.
    text = format_verify_text(summary)
    if args.json_out:
        atomic_write(args.json_out, json.dumps(summary, indent=2) + "\n")
    if args.txt_out:
        atomic_write(args.txt_out, text)
    if args.events_tsv:
        rows = []
        for event in summary.get("events", []):
            detail = event.get("detail", "").replace("\t", " ").replace("\n", " ")
            rows.append(
                "%s\t%s\t%s\n" % (event["epoch"], event["type"], detail)
            )
        atomic_write(args.events_tsv, "".join(rows))
    sys.stdout.write(text)
    return 0 if summary["clean"] else 1


def read_tsv_rows(path):
    if not path or not os.path.exists(path):
        return []
    rows = []
    with open(path, "r", encoding="utf-8", errors="replace") as handle:
        for line in handle:
            line = line.rstrip("\n")
            if not line:
                continue
            rows.append(line.split("\t"))
    return rows


def cmd_write_json(args):
    state = {}
    if args.state_file:
        lines = read_lines(args.state_file)
        if lines is None:
            return 3
        for line in lines:
            if not line.strip():
                continue
            key, sep, value = line.partition("=")
            if not sep:
                continue
            state[key] = parse_scalar(value)

    if args.violations_file:
        violations = []
        for row in read_tsv_rows(args.violations_file):
            epoch = int(row[0]) if row and INT_RE.match(row[0]) else 0
            kind = row[1] if len(row) > 1 else "unknown"
            detail = row[2] if len(row) > 2 else ""
            violations.append(
                {
                    "epoch": epoch,
                    "at": iso_utc(epoch) if epoch else "",
                    "kind": kind,
                    "detail": detail,
                }
            )
        state["violations"] = violations

    if args.checks_file:
        checks = []
        for row in read_tsv_rows(args.checks_file):
            status = row[0] if len(row) > 0 else "warn"
            name = row[1] if len(row) > 1 else "unknown"
            detail = row[2] if len(row) > 2 else ""
            checks.append({"name": name, "status": status, "detail": detail})
        state["checks"] = checks

    if args.events_file:
        sleep_events = []
        for row in read_tsv_rows(args.events_file):
            epoch = int(row[0]) if row and INT_RE.match(row[0]) else 0
            event_type = row[1] if len(row) > 1 else "event"
            detail = row[2] if len(row) > 2 else ""
            sleep_events.append(
                {
                    "epoch": epoch,
                    "at": iso_utc(epoch) if epoch else "",
                    "type": event_type,
                    "detail": detail,
                }
            )
        state["sleep_wake_events"] = sleep_events

    atomic_write(args.out, json.dumps(state, indent=2) + "\n")
    return 0


def load_json(path):
    try:
        with open(path, "r", encoding="utf-8") as handle:
            return json.load(handle)
    except (OSError, ValueError) as exc:
        sys.stderr.write("host_wake_guard: cannot read JSON %s: %s\n" % (path, exc))
        return None


def pid_alive(pid):
    if pid <= 0:
        return False
    try:
        os.kill(pid, 0)
    except OSError:
        return False
    return True


def cmd_show_status(args):
    data = load_json(args.file)
    if data is None:
        return 3
    status = data.get("status", "unknown")
    clean = bool(data.get("clean", False))
    pid = int(data.get("pid", 0) or 0)
    alive = None
    if args.pid_file and os.path.exists(args.pid_file):
        try:
            with open(args.pid_file, "r", encoding="utf-8") as handle:
                pid_file_pid = int(handle.read().strip() or "0")
            if pid_file_pid > 0:
                pid = pid_file_pid
        except (OSError, ValueError):
            pass
    if pid > 0:
        alive = pid_alive(pid)
    stale = bool(status == "running" and alive is False)
    effective_clean = bool(clean and not stale)
    print("host_wake_guard status: %s" % args.file)
    print("  schema=%s status=%s clean=%s stale=%s" % (
        data.get("schema", "unknown"), status,
        "true" if effective_clean else "false",
        "true" if stale else "false"))
    print("  pid=%d alive=%s" % (pid, "unknown" if alive is None else ("yes" if alive else "no")))
    print("  started_at=%s ended_at=%s elapsed_s=%s" % (
        data.get("started_at", ""), data.get("ended_at", "unknown"),
        data.get("elapsed_s", "0")))
    print("  interval_s=%s gap_limit_s=%s max_gap_s=%s" % (
        data.get("interval_s", "?"), data.get("gap_limit_s", "?"),
        data.get("max_gap_s", "?")))
    print("  power_source=%s battery_seen=%s allow_battery=%s" % (
        data.get("power_source", "unknown"),
        "true" if data.get("battery_seen") else "false",
        "true" if data.get("allow_battery") else "false"))
    print("  clamshell_state=%s clamshell_closed_seen=%s" % (
        data.get("clamshell_state", "unknown"),
        "true" if data.get("clamshell_closed_seen") else "false"))
    print("  caffeinate_active=%s caffeinate_lost=%s" % (
        data.get("caffeinate_active", "unknown"),
        "true" if data.get("caffeinate_lost") else "false"))
    print("  pmset: max_sleep_s=%s sleep_events=%s clamshell_events=%s wake_events=%s darkwake_events=%s" % (
        data.get("pmset_max_sleep_s", 0), data.get("pmset_sleep_events", 0),
        data.get("pmset_clamshell_events", 0), data.get("pmset_wake_events", 0),
        data.get("pmset_darkwake_events", 0)))
    violations = data.get("violations", [])
    print("  violations=%d" % len(violations))
    for item in violations:
        print("    kind=%s detail=%s" % (item.get("kind", "unknown"), item.get("detail", "")))
    if stale:
        print("  stale: status=running but pid is not alive (incomplete/killed guard)")
    if effective_clean and status == "running":
        result = "RUNNING clean_so_far=true"
    elif effective_clean:
        result = "PASS"
    else:
        result = "FAIL"
    print("  result=%s" % result)
    return 0 if effective_clean else 1


def cmd_verify_preflight(args):
    data = load_json(args.file)
    if data is None:
        return 3
    if data.get("schema") != "pgrust-host-wake-guard-preflight/1":
        sys.stderr.write("host_wake_guard: %s is not a preflight JSON artifact\n" % args.file)
        return 3
    clean = bool(data.get("clean", False))
    print("host_wake_guard preflight-file: %s" % args.file)
    print("  schema=%s clean=%s rc=%s checked_at=%s os=%s" % (
        data.get("schema", "unknown"), "true" if clean else "false",
        data.get("rc", "?"), data.get("checked_at", ""), data.get("os", "")))
    print("  power_source=%s clamshell_state=%s caffeinate_active=%s" % (
        data.get("power_source", "unknown"), data.get("clamshell_state", "unknown"),
        data.get("caffeinate_active", "unknown")))
    for check in data.get("checks", []):
        print("  [%s] %s: %s" % (
            str(check.get("status", "?")).upper(), check.get("name", "?"),
            check.get("detail", "")))
    for check in data.get("checks", []):
        if check.get("status") == "fail":
            print("  failure: %s: %s" % (check.get("name", "?"), check.get("detail", "")))
    print("  result=%s" % ("PASS" if clean else "FAIL"))
    return 0 if clean else 1


def main(argv):
    parser = argparse.ArgumentParser(prog="host_wake_guard.py")
    sub = parser.add_subparsers(dest="command")
    sub.required = True

    p_parse = sub.add_parser("parse-log")
    p_parse.add_argument("--file", required=True)
    p_parse.add_argument("--since")
    p_parse.add_argument("--until")
    p_parse.add_argument("--max-sleep-s", type=int, default=0)
    p_parse.add_argument("--json-out")
    p_parse.add_argument("--txt-out")
    p_parse.add_argument("--events-tsv")

    p_write = sub.add_parser("write-json")
    p_write.add_argument("--out", required=True)
    p_write.add_argument("--state-file")
    p_write.add_argument("--violations-file")
    p_write.add_argument("--checks-file")
    p_write.add_argument("--events-file")

    p_status = sub.add_parser("show-status")
    p_status.add_argument("--file", required=True)
    p_status.add_argument("--pid-file")

    p_pre = sub.add_parser("verify-preflight")
    p_pre.add_argument("--file", required=True)

    args = parser.parse_args(argv)
    if args.command == "parse-log":
        return cmd_parse_log(args)
    if args.command == "write-json":
        return cmd_write_json(args)
    if args.command == "show-status":
        return cmd_show_status(args)
    if args.command == "verify-preflight":
        return cmd_verify_preflight(args)
    parser.print_help(sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
