# Isolation "slow tests" investigation — retracted (host sleep artifact)

Status: W33 follow-up, 2026-12-22. This note records what initially looked like
extremely slow pgrust isolation tests and the evidence that the wall-clock
delay was caused by the macOS host entering sleep, not by pgrust execution.

## What was observed

In the W30 overlay run (`docs/production/isolation-live-results.md`), the
overlay schedule reached 86 `ok` / 0 `not ok` before the manual stop, but four
tests appeared to take far longer than normal:

- `w5-ml-flip` — 621.9 s reported
- `d839-pgrc-rr-view` — 838.7 s reported
- `lockrows-d3818-left-fills` — 1034.6 s reported
- `lockrows-d3611-joined-lock` — 1059.3 s reported

A manual W33 run of the same four tests started at 2026-12-22 06:13 CST. The
pgrust server log showed:

```text
2026-12-22 06:13:20 ... CREATE TABLE fa ...
2026-12-22 06:28:31 ... checkpoint starting: time
2026-12-22 06:28:41 ... checkpoint complete: write=9.323 s ...
2026-12-22 06:33:31 ... checkpoint starting: time
2026-12-22 06:49:35 ... checkpoint complete: write=964.693 s ... sync=0.011 s
```

and an internal step-gap diagnostic:

```text
step-gap: 2004 ms without a poll on thread pg:backend:1063, ended by a tick at
crates/gravity/driver/src/hostimpl/raw.rs:43; step:
gravity_driver::hostimpl::dml::raw::lock::{{closure}}
gravity: ledger: L1 stmt=36 thread=ThreadId(72) draw of 2097152 B past the grant
```

## Root cause: host sleep, not pgrust

`pmset -g log` on the same macOS host shows repeated sleep intervals matching
the apparent long test/checkpoint durations:

```text
2026-12-22 06:13:27 +0800 Sleep   Entering Sleep state due to 'Dark Wake Thermal Emergency' ... 904 secs
2026-12-22 06:28:31 +0800 DarkWake ...
2026-12-22 06:33:29 +0800 Sleep   Entering Sleep state due to 'Sleep Service Back to Sleep' ... 966 secs
2026-12-22 06:49:35 +0800 DarkWake ...
2026-12-22 06:50:28 +0800 Sleep   Entering Sleep state due to 'Sleep Service Back to Sleep' ... 971 secs
2026-12-22 07:06:39 +0800 DarkWake ...
2026-12-22 07:06:50 +0800 Sleep   ... 284 secs
2026-12-22 07:11:34 +0800 DarkWake ...
2026-12-22 07:11:49 +0800 Sleep   ... 415 secs
```

The wall-clock time between the first `CREATE TABLE` and the next checkpoint
(06:13:20 → 06:28:31) and the 964.7 s checkpoint `write=` time line up exactly
with the 904 s and 966 s host sleep windows. A 379-buffer checkpoint with
`sync=0.011 s` and no CPU activity is not a plausible 16-minute pgrust write;
the host was suspended. The W35 expanded SQL-regression run also observed
multi-minute "host setup stall" windows in the same time period (e.g. 4m50s
and 16m55s wall time with tests actually executing in seconds).

The W33 `step-gap` / memory-ledger lines remain worth reviewing separately as
diagnostics, but they are not a 10+ minute hang.

## Conclusion and next step

- **Retract** the hypothesis that the four isolation tests are pathologically
  slow in pgrust. Their observed wall time is explained by host sleep; the
  tests' SQL output files were generated normally after wake.
- Re-run the four tests and the full overlay/vendor isolation schedule on an
  awake host (or Linux/CI container) to get real per-test timings and a full
  pass/fail count. Prefer running long schedules in CI where the host cannot
  sleep; a `caffeinate -i` wrapper can prevent macOS idle sleep locally, but
  did not prevent the observed macOS thermal-emergency / sleep-service sleep.
- Keep the `step-gap` and `gravity: ledger` diagnostics on the watch list as
  potential slow-query/lock-stall observability signals, independent of this
  retraction.

> **Update (W50 follow-up):** the Linux arm64 full 510-test isolation run
> confirmed the retraction: all 510 tests passed with a 146.4 s sum of
> per-test runtimes (max 9.0 s); `w5-ml-flip`, `d839-pgrc-rr-view`,
> `lockrows-d3818-left-fills`, and `lockrows-d3611-joined-lock` ran in
> 148–843 ms. A 2354 s wall gap in that run was again a macOS host sleep
> artifact, recorded in [`isolation-linux-results.md`](isolation-linux-results.md).

> **Update (W176, 2026-12-23):** a macOS arm64 rerun of the full 510-test
> schedule was blocked by host wake safety: `host_wake_guard.sh --check`
> reported battery/discharging and clamshell/lid closed (exit 1) while the W139
> soak's `caffeinate` assertion was active; no new long macOS wall-time
> evidence was collected. A bounded 15-test subset (5 vendor + 10 `pgrc-*`
> overlay specs) compiled and passed 15/15 in 5 s against the existing W166
> full-feature artifact, and a full `--dry-run` selected/runnable 510/510.
> Host-sleep caveats still apply to any long local macOS run; see
> [`isolation-linux-results.md`](isolation-linux-results.md) and the evidence
> under `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w176-isolation/macos/`.
