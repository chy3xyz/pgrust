# Clean 24–72h soak host wake guard runbook (W139/W169)

Status: operational runbook for host-awake preflight, monitoring, and evidence
verification around long soak runs. Tooling: `scripts/soak/host_wake_guard.sh`
(+ `scripts/soak/host_wake_guard.py`) and offline tests
`scripts/soak/test_host_wake_guard.sh`. It does not change soak analyzer
thresholds or start/stop servers/containers.

## Why: W139 clamshell-sleep gap (2026-12-23)

The W139 clean 24h 5k-idle Linux soak (`w139-soak-24h-clean`, started
2026-12-22T23:01:14Z, expected completion ~2026-12-23T23:02Z) was run on a
macOS host with `caffeinate -dimsu -t 120000` (PID 23344). Despite that
assertion, `pmset -g log` proves the host entered **Clamshell Sleep**:

- `2026-12-23 10:39:34 +0800` (= `2026-12-23T02:39:34Z`): `Entering DarkWake
  state due to 'Clamshell Sleep' ... Using AC (Charge:53%)`
- `2026-12-23 10:39:39 +0800`: `Entering Sleep state due to 'Clamshell Sleep'
  ... Using Batt (Charge:53%)`
- periodic `DarkWake`/`Maintenance Sleep` cycles until
- `2026-12-23 14:22:43 +0800` (= `2026-12-23T06:22:43Z`): `Wake from Deep
  Idle ... Using BATT (Charge:53%)`

`caffeinate` prevents idle sleep but **cannot override clamshell lid-close
sleep**. `soak_long.sh --status` at 06:33:43Z reported `max_gap_s=13349
missed_intervals~453` (saved evidence:
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w139-soak/status-gap-check-0635z.txt`
and `.../pmset-sleep-wake-2026-12-23.log`; verified with `--verify-log`: max
continuous sleep episode 13,389 s = 3h43m09s, 13,329 s total sleep-state time,
2 clamshell events, 1 full wake, 12 darkwake events). The run is
**gap-tainted/incomplete evidence, not a clean 24h result**. Analyzer/analyzer
thresholds are unchanged and must not be relaxed to hide a host gap. W171
also gates sample cadence in `soak_report.py`/`soak_long.sh` (default 0
allowed missed intervals): re-analysis of a read-only W139 copy fails
`sample_cadence` (`missed_intervals=681`, `max_gap_s=13349`) while memory and
slope checks still pass; evidence under
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w171-long-soak-cadence/`. The
already-running W139 automation still uses its old worktree scripts, so its
final collect remains gap-tainted; rerun cleanly with this gate and the guard.

## Required owner actions before a clean run (macOS host)

`host_wake_guard.sh` never runs `sudo`, never changes `pmset` settings, and
never touches a running soak/container. The owner must choose one:

1. **Lid open + AC power + caffeinate** (recommended for this Mac): keep the
   lid open for the whole run, stay on AC power, and run
   `caffeinate -dimsu -t <hold+margin seconds>` (e.g. `300000` ≈ 83h for a 72h
   run; `-w <pid>` also works). Preflight fails by default on battery or
   discharging even on AC; `--allow-battery` is only an explicit non-gated
   warning override, never clean-gate evidence.
2. **Manual lid-sleep disable (owner/admin, not automated):**
   `sudo pmset -a disablesleep 1` before the run, and restore
   `sudo pmset -a disablesleep 0` after collection. Still keep AC power; the
   guard warns/does not verify the manual pmset setting.
3. **Dedicated Linux host/VM:** never-suspend power configuration, lid-less
   host/VM or masked suspend targets, and a `systemd-inhibit` sleep/idle block
   inhibitor (preflight checks this when `systemd-inhibit` exists). No macOS
   `caffeinate`/lid behavior applies.

Battery power, a closed lid/clamshell at any point, lost `caffeinate`, or any
sleep/gap in the run window invalidates a clean 24h/72h claim. Preserve the
artifacts, record the gap honestly, and rerun in a fresh output directory.

## Exact command flow (24h; use `--duration 73h`/hold+margin for 72h)

```bash
ART=/Users/nx3/ws_outrepo/pgrust-linux-artifacts/<new-clean-run>
GUARD=scripts/soak/host_wake_guard.sh

# 1. Host wake-lock + preflight evidence (macOS; keep lid open on AC).
nohup caffeinate -dimsu -t 300000 > "$ART/caffeinate.log" 2>&1 &
echo $! > "$ART/caffeinate.pid"
bash "$GUARD" --check --evidence-dir "$ART/host-wake-guard"
bash "$GUARD" --preflight-file \
  "$ART/host-wake-guard/host-wake-guard-preflight.json"

# 2. Start the guard BEFORE the detached container/soak. Use --duration
#    longer than the soak (e.g. 25h for 24h, 73h for 72h) or 0 until stopped.
#    It writes $ART/host-wake-guard/host-wake-guard.{json,log,pid}.
nohup bash "$GUARD" --watch --evidence-dir "$ART/host-wake-guard" \
  --duration 25h --interval 30 > "$ART/host-wake-guard/watch.stdout" 2>&1 &
# Wait for the pid/JSON to exist before launching the soak:
cat "$ART/host-wake-guard/host-wake-guard.pid"
bash "$GUARD" --status --evidence-dir "$ART/host-wake-guard"

# 3. Start the soak detached (existing linux_container_soak.sh/soak_long.sh
#    commands; --duration 24h/72h, fresh --run-dir/output dir).

# 4. While running (read-only, alongside soak --status):
bash "$GUARD" --status --evidence-dir "$ART/host-wake-guard"
bash scripts/soak/soak_long.sh --status --output-dir "$ART/out-24h-clean/run/soak"

# 5. After the soak completes/collects, verify both guard and host pmset logs.
bash "$GUARD" --status --evidence-dir "$ART/host-wake-guard"
bash "$GUARD" --verify-log "$ART/host-wake-guard/host-wake-guard.log" \
  --evidence-dir "$ART/host-wake-guard"
pmset -g log > "$ART/pmset-at-end.log"
START_EPOCH="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["started_epoch"])' \
  "$ART/host-wake-guard/host-wake-guard.json")"
bash "$GUARD" --verify-log "$ART/pmset-at-end.log" \
  --since "$START_EPOCH" --evidence-dir "$ART/host-wake-guard-pmset-verify"

# If guard --duration outlives the finished/collected soak, stop it cleanly:
# kill -TERM "$(cat "$ART/host-wake-guard/host-wake-guard.pid")"
# (clean stop exits 0 with status=stopped; any violation exits 1/status=failed)
```

For a saved `pmset -g log` capture on a host without the guard log, run
`host_wake_guard.sh --verify-log SAVED_PMSET_LOG --since START_EPOCH` (the
window defaults to the whole file when `--since/--until` are omitted). The
parser reports sleep intervals (`Entering Sleep state` through full `Wake
from`, spanning `DarkWake` cycles), clamshell counts, wake/darkwake counts, and
fails on any sleep episode above `--max-sleep-s` (default 0), any `Clamshell
Sleep` event, or an incomplete sleep episode.

## Exit codes and evidence

- `0`: clean/pass. `1`: preflight/pass failure, watch violation, or verify-log
  sleep/clamshell/incomplete violation. `2`: usage/config error. `3`:
  prerequisite/runtime error (missing `python3`, required macOS commands, or
  missing/unparseable log file).
- Preflight files: `host-wake-guard-preflight.json` / `.txt` under
  `--evidence-dir` (includes per-check status, power/lid/caffeinate state, and
  last-24h pmset sleep summary as a historical warning only).
- Watch files: `host-wake-guard.json` (`schema=pgrust-host-wake-guard/1`:
  `status` running/completed/stopped/failed, `clean`, start/end epochs,
  `max_gap_s`, `gap_limit_s`, `power_source`, `clamshell_state`,
  `caffeinate_*`, pmset counts/max sleep, `violations[]`),
  `host-wake-guard.log` (start/sample/violation/end lines), and
  `host-wake-guard.pid` (present only while running; stale pid/missing JSON is
  reported by `--status`).
- Verify files: `host-wake-guard-verify.json` / `.txt` under
  `--evidence-dir`.
- Preflight/watch do not alter soak CSV/summary/thresholds. A guard/verify
  failure means the host window is not clean: do not report the run as a clean
  24h/72h PASS; collect/inspect soak artifacts honestly and rerun on a
  wake-safe host. W171's `soak_report.py`/`soak_long.sh` cadence gate also
  fails closed on host/VM gaps (`[FAIL] sample_cadence`, default 0 missed
  intervals), so a gap-tainted collect cannot produce `summary.pass=true`;
  thresholds remain unchanged.

Linux example (dedicated host/VM; adapt output dirs):

```bash
systemd-inhibit --list --mode=block | grep -Ei 'sleep|idle'
bash scripts/soak/host_wake_guard.sh --check --evidence-dir "$ART/host-wake-guard"
nohup bash scripts/soak/host_wake_guard.sh --watch \
  --evidence-dir "$ART/host-wake-guard" --duration 25h --interval 30 \
  > "$ART/host-wake-guard/watch.stdout" 2>&1 &
```

## W169 validation / evidence

Offline tests (`scripts/soak/test_host_wake_guard.sh`) use PATH shims and
synthetic fixtures for uname/pmset/ioreg/systemd-inhibit/date, including the
W139 clamshell gap fixture, a clean run, wall-clock jump, lid-close, battery,
dirty-start, TERM-stop and status/stale checks. They are wired into
`scripts/ci/verify-all.sh --lane script-dry-runs`. Local validation evidence
(actual host preflight, short clean watch dry-run, W139 saved-log verification
outputs, offline/environment logs) is preserved outside the repo under
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w169-soak-guard/`.
