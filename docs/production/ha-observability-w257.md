# HA observability (W257): instance aux lease metrics, alerts, dashboard

W257 closes the data-plane HA observability gap on the pgrust side: the
instance aux listener now exposes the leader-lease tracker snapshot through
`/v1/status` `ext.ha_lease_*`, native `/metrics`, and the Python aux bridge,
with two Prometheus alert rules and Grafana panels. Supervisor/etcd metrics
remain a follow-up. Scope: code + unit/fixture/static validation only; no new
live HA scrape or alert drill and no new hardware test. pgrust HA remains
`production_supported=false`.

## What changed

- **Lease snapshot (`crates/backend/postmaster/instaux/src/ha.rs`)**
  - `LeaseStatus { valid, block, role, term, epoch, remaining_ms,
    wall_remaining_ms }` derived from `Tracker::status_at(now_mono, now_wall)`
    under the existing monitor lock; `status_at` now also reports
    `Problem::Expired` when the wall deadline has passed even if the monotonic
    deadline has not (W256 dual-clock gate surfaced in status).
  - `remaining_ms = min(monotonic_deadline - now, wall_deadline - now_wall)`
    clamped to 0; `wall_remaining_ms` is the wall-only remaining time.
  - Invalid/expired/missing/invalid-parse/stale-term/within-margin/standby
    state yields `valid=false`, `remaining_ms=0`, `role="none"`,
    `block=<HaBlock label>`; valid primary/standby yields `valid=true` with
    `role="primary"|"standby"` and `block="ok"`/`"ha_lease_role_standby"`.
  - Snapshot is returned only when `pgrust.ha_lease_file` is configured; when
    HA is not configured `ext` keys and `/metrics` series are absent, so
    existing status_v1 golden/key-set tests and non-HA dashboards are
    unchanged.
- **`/v1/status` ext fields**: `ha_lease_valid` (bool), `ha_lease_block`,
  `ha_lease_role`, `ha_lease_term`, `ha_lease_epoch`, `ha_lease_remaining_ms`,
  `ha_lease_wall_remaining_ms` (all emitted only when HA is configured).
- **Native `/metrics` gauges** (`instaux/src/metrics.rs`):
  `pgrust_instance_aux_ha_lease_valid`,
  `pgrust_instance_aux_ha_lease_remaining_ms`,
  `pgrust_instance_aux_ha_lease_wall_remaining_ms`,
  `pgrust_instance_aux_ha_lease_term`,
  `pgrust_instance_aux_ha_lease_epoch`,
  `pgrust_instance_aux_ha_lease_role_info{role}`,
  `pgrust_instance_aux_ha_lease_block_info{block}`.
- **Aux bridge** (`deploy/monitoring/pgrust_aux_bridge.py`): parses
  `ext.ha_lease_*` and emits the same seven gauges into the textfile output;
  absent when the ext fields are absent.
- **Alerts** (`deploy/monitoring/alerts.yml`, 41 total rules in 7 groups):
  - `PgrustHALeaseInvalid` (critical, `for: 1m`):
    `pgrust_instance_aux_ha_lease_valid == 0`.
  - `PgrustHALeaseExpiring` (warning, `for: 30s`):
    `pgrust_instance_aux_ha_lease_valid == 1 and
    pgrust_instance_aux_ha_lease_remaining_ms < 2000`.
  Both have promtool unit tests (firing labels/severity/annotations plus
  healthy baseline empty expectations).
- **Dashboard** (`deploy/monitoring/dashboards/pgrust-overview.json`): row id
  65 "HA lease (W256/W257, optional pgrust.ha_lease_file)" and panels 66
  (validity + remaining_ms + wall_remaining_ms) and 67 (term/epoch/role/block
  info); dashboard is now 67 panel entries (7 rows + 60 stat/timeseries),
  112 PromQL targets, covering 36 SQL + 36 native aux + 26 watcher + 2 bridge
  timestamp metrics.
- **Docs/tests**: monitoring README and dashboard README metric/alert maps,
  observability runbook alert/response section and §8.3 bridged sources,
  HA deployment runbook monitoring checklist, HA qualification checklist.

## Validation (local, 2026-12-30)

- Rust: `instaux` lib **27 passed** (new
  `status_ext_and_metrics_expose_ha_lease_snapshot`, includes invalid/expired
  block labels); `init_small` lib 22 passed; `pgrust_ha_supervisor` 28
  integration tests passed; `cargo fmt --check` and `clippy --all-targets -D
  warnings` on `instaux`/`init_small`/`pgrust_ha_supervisor` clean.
- Monitoring unit/fixture tests: `python3 -m unittest discover -s
  deploy/monitoring/tests -p 'test_*.py'` **17 passed** (new
  `test_ha_lease_ext_metrics_and_absent_when_unconfigured`: no HA series when
  ext absent; valid/invalid field sets; metric values/labels).
- Static dashboard validator: `python3 scripts/ops/test_monitoring_dashboards.py
  --json` **PASS** (36 SQL, 36 native aux, 26 watcher, 2 bridge-only, 41 alert
  expressions, 67 panels, 112 targets, 0 errors); `--self-test` **10 passed**;
  `deploy/monitoring/tests/test_dashboards.py` updated to the new contract.
- `scripts/ops/test_observability_live_drill.sh` **13 passed** (41 rules all
  covered by severity-checked unit tests).
- promtool 3.17.0 (local Docker `prom/prometheus:latest` = 3.17.0):
  `promtool check rules deploy/monitoring/alerts.yml` -> **SUCCESS: 41 rules
  found**; `promtool test rules deploy/monitoring/tests/alerts_unit_tests.yml`
  -> **SUCCESS**.
- Repo gates: `doc-paths`, `script-lint`, `security-ratchet`, `git diff
  --check` clean.

## Honest limits / remaining gaps

- No new live Prometheus/Grafana/Alertmanager drill in W257; the new gauges,
  rules, and dashboard panels are validated by Rust unit tests, bridge fixture
  tests, static dashboard contract validation, and promtool unit tests only.
  The next live observability drill (or HA live run) must exercise HA
  configured with real etcd/supervisor and verify scrape, alert firing, and
  dashboard values on Linux.
- Supervisor/`etcd` metrics and alerts (`pgrust-ha` process/fence/etcd quorum)
  are still not shipped; W257 only covers the instance aux lease snapshot and
  the supervision process remains observable via systemd/journald/lease file.
- No live VM suspend/clock-jump fault injection or new hardware power-loss
  round; dual-clock behavior remains covered by unit/e2e tests from W255/W256.
- Runtime lease keepalive during blocking fence (W256 follow-up) was not
  implemented in W257; W258 later added acquisition-scoped background
  keepalive and final `leader_ready` re-verification with offline
  fake-etcd/mock-aux tests only (`docs/production/ha-acquisition-keepalive-w258.md`).
  `pgrust-ha status` read-only CLI is not implemented.
- `pgrust HA production_supported=false`; native PostgreSQL 18 remains the
  production source of truth.
