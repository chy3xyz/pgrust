# Extension Support Boundary (pgrust v0.4-beta)

Status: product boundary reference (2026-12-28, W205). Applies to pgrust
`v0.4-beta` and the logical migration/upgrade tooling in `scripts/ops/`.
Related: `docs/architecture/extension-and-compatibility-adr.md`,
`docs/design/carve-ratifications.md` §2, `docs/compatibility-matrix.md` §8,
`docs/production/ecosystem-gap-analysis.md` §1,
`scripts/ops/native_pg_migrate.sh`, `scripts/ops/logical_upgrade.sh`,
`scripts/ops/cutover_drill.sh`, `docs/runbooks/upgrade.md`.

## Bottom line

- **pgrust has no native/C extension ABI and no `dlopen`/shared-object
  loading path.** `probin` is an in-tree registry key, not a `.so`/`.dylib`
  path. Arbitrary community/vendor PostgreSQL C extensions cannot be loaded
  into pgrust, now or by configuration.
- **Only bundled in-tree extensions are supported**: the extension
  `*.control` files staged in the target share directory
  (`<pgrust>/share/extension/*.control`). Presence in that directory means
  the build ships the control/SQL; it is **not** a per-extension maturity or
  production-support claim (see `docs/compatibility-matrix.md` §8).
- **Unsupported without exception** (unless an extension is independently
  reimplemented in-tree and bundled in the target share): PostGIS,
  TimescaleDB, Citus, pg_partman, PL/Python (`plpython3u`), PL/Perl,
  PL/Tcl, and any third-party C `.so` extension. Requests for them fail with
  PostgreSQL-taxonomy errors, and migrations fail closed before cutover
  rather than failing late during restore.
- No promise is made of runtime `.so` loading, a PostgreSQL C ABI shim, or a
  plugin ABI. The re-open trigger is a separately chartered native Rust
  plugin API (`docs/architecture/extension-and-compatibility-adr.md`), which
  would not resurrect the C ABI.

## Bundled extension set (derive from the target share, never assume)

The set is whatever `<target-share>/extension/*.control` contains in the
release/build you deploy. Source tree `crates/contrib/*/extension/` +
`crates/pl/plpgsql/extension/` has 50 controls; test-only modules
(`injection_points`, `test_custom_types`) are not staged in release
artifacts. The W168/W199 arm64 release artifact used for W205 live drills
stages **48** controls:

```text
amcheck autoinc bloom btree_gin btree_gist citext cube dblink dict_int
dict_xsyn earthdistance file_fdw fuzzystrmatch hstore insert_username intagg
intarray isn lo ltree moddatetime pageinspect pg_buffercache pg_cron
pg_freespacemap pg_logicalinspect pg_prewarm pg_stat_statements pg_surgery
pg_trgm pg_visibility pg_walinspect pgcrypto pgrowlocks pgstattuple plpgsql
postgres_fdw refint seg sslinfo tablefunc tcn tsm_system_rows tsm_system_time
unaccent uuid-ossp vector xml2
```

How to check a deployed artifact read-only:

```bash
ls "$PGRUST_BIN/share/extension"/*.control
# or, inside a running target:
psql -d postgres -c "SELECT name, default_version, installed_version FROM pg_available_extensions ORDER BY 1"
```

Build profiles differ (`--features seams_init/<name>`; `main_main/full`
enables the contrib set). A control file present in one release may be
absent in another; always check the exact target share directory used for
migration.

## Migration/upgrade preflight (fail-closed)

Both migration scripts default to fail-closed extension preflight and accept
an explicit `--extension-preflight` flag (documented for drill scripts; the
check is always on):

- `scripts/ops/native_pg_migrate.sh` — pgrust/native source -> official
  PostgreSQL 18 target. Target extensions come from the native target
  extension directory (`--extension-dir` or derived from `--new-pg-bin`,
  e.g. `share/postgresql/18/extension/*.control`).
- `scripts/ops/logical_upgrade.sh` — pgrust/native source -> pgrust target.
  Target extensions come from `--extension-dir` or the target pgrust share
  `share/extension/*.control` (resolved beside `--new-pgrust-bin` or via
  `--share-dir`).

Preflight queries source `pg_extension` (`extname|extversion`) per database
before any dump or target creation (including in `--dry-run`/`--check`), and:

1. rejects malformed extension metadata (safe name/version characters);
2. fails closed if a source extension other than the always-bundled
   `plpgsql` is not provided by a target control file, listing
   `db:ext=version` and the target extension directory;
3. warns (does not fail) when a source extension version differs from the
   target control `default_version`; `pg_restore` creates the target default
   and `--update-extensions` explicitly runs `ALTER EXTENSION ... UPDATE`
   (fail-closed) where needed. Version differences are then verified after
   restore;
4. reports `extensions_preflight_ok`, `extensions_preflight_missing`, and
   `extensions_preflight_allowed_missing` counters in dry-run/summary lines.

`--allow-missing-extension NAME` (repeatable) is an **explicit unsafe
override**: it downgrades a missing target extension from failure to a
warning and counts it in `extensions_preflight_allowed_missing`. It exists
only for deliberate manual export/remediation; objects/functions from that
extension will fail after restore. It never silences version mismatches.

If preflight fails, no dump or target data directory is created. Remediation
options: remove/export the extension-dependent objects manually before
migration, or use a target build/share that bundles the extension (pgrust
in-tree or native PostgreSQL contrib/vendor package). There is no runtime
C-extension loading fallback.

## Cutover drill integration

`scripts/ops/cutover_drill.sh` wraps `logical_upgrade.sh` /
`native_pg_migrate.sh` and always runs their `--dry-run --extension-preflight
--require-quiesced` preflight before migration, so unsupported source
extensions block the drill/cutover before target creation. Live W205 drill
evidence covers a supported `pgcrypto`+`hstore` native PG18 -> pgrust cutover
and fail-closed unsupported-extension and active-writer negatives; see
`docs/production/upgrade-live-results.md` and
`docs/production/verification-gaps.md`.

## Non-promises

- No arbitrary C extension loading, no `dlopen`, no PostgreSQL ABI or
  `PG_MODULE_MAGIC` compatibility, no in-process third-party `.so`.
- No guarantee that a bundled control file is production-mature; support
  level and per-extension verification remain open (ADR Phase 1 catalog).
- No guarantee that native PostgreSQL extensions not listed in the target
  share can be migrated; they must be removed/exported beforehand.
