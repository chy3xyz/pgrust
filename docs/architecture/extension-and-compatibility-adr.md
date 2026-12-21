# ADR-0001: Extension and PostgreSQL Compatibility Boundary

- Status: Proposed (awaiting coordinator/product ratification)
- Date: 2026-12-22
- Workstream: W10 (production-readiness swarm)
- Scope: extension loading, external plugin APIs, and the user-facing meaning of
  "PostgreSQL-compatible" for extensions and procedural languages.
- Related: `docs/production/GOALS.md` (G4, W10), `docs/design/carve-ratifications.md`,
  `docs/compatibility-matrix.md`, `docs/production/ecosystem-gap-analysis.md`.

## Decision (summary)

**Recommendation: Option B — explicitly in-tree-only extensions, with prioritized
in-tree coverage and published migration guidance.** pgrust keeps the ratified
no-dlopen / no-C-extension-loading boundary from
`docs/design/carve-ratifications.md` §2. There is no general-purpose third-party
extension ABI in the v0.4-beta / near-term product, and no Rust or WASM plugin ABI
is chartered at this time.

The product contract is:

1. Extension-style functionality ships only as in-tree Rust crates registered
   with pgrust's built-in fmgr/registry machinery; `probin` is a registry key,
   never a shared-object path.
2. `CREATE EXTENSION` works for the bundled extension catalog (control files and
   SQL scripts staged from `crates/contrib/*/extension/` and
   `crates/pl/plpgsql/extension/`); unlisted C libraries and out-of-set catalog
   objects fail cleanly with PostgreSQL-taxonomy errors, not silent partial
   installs.
3. Out-of-process services and SQL-level integration (FDW/dblink, ETL, or a
   separate PostgreSQL 18 system of record) are supported as *integration
   patterns*, not as a transparent extension-compatibility shim.

Option A (a new thread-safe native Rust/WASM plugin ABI) remains a possible
future direction only through the existing re-open trigger: a native plugin API
being formally chartered. Option C (an out-of-process C-extension shim) is not
recommended as an in-server compatibility layer because it cannot provide
transparent access to pgrust's planner, executor, access methods, or memory
contexts without recreating PostgreSQL's C process model alongside pgrust.

## Context

### What pgrust is today

- pgrust is a Rust reimplementation targeting PostgreSQL 18.6 wire and SQL
  dialect compatibility (`README.md` lines 31–36; `Cargo.toml` workspace).
- It is a **single-process, thread-per-connection** server: backends are threads
  sharing one address space, not forked processes
  (`docs/design/carve-ratifications.md` §4; `README.md` "Implementation").
- The executor is Gravity (vectorized/JIT), and columnar storage is the in-tree
  `pgrcolumnar` table access method (`README.md` "What's new in v0.4-beta").
- Storage aims at PostgreSQL 18 on-disk/WAL compatibility for supported
  encodings (`README.md` "Building from source"; `docs/design/carve-ratifications.md`
  §1 and §11).
- The repository is licensed AGPL-3.0 with PostgreSQL-Licensed portions and
  third-party notices (`LICENSE`, `NOTICE`, `README.md` "License").

### The ambiguous state this ADR resolves

pgrust "looks like Postgres": the wire protocol, SQL surface, catalogs
(`pg_extension`, `pg_proc`, `pg_available_extensions`), `psql`, and even
`CREATE EXTENSION` DDL work. The README says extensions "don't work out of the
box: there is no stable extension ABI in pgrust yet" while also saying pgrust
"ships a large number of them" (`README.md` lines 263–267). Users can
therefore reasonably assume one of three incompatible product promises:

- arbitrary PostgreSQL `.so` extensions might load (they cannot);
- the bundled extension list is a stable, fully-supported compatibility
  catalogue (only in-tree Rust ports exist, with varying maturity);
- a plugin API is coming (none is currently specified or chartered).

The ratified carve is unambiguous about the mechanism:
`docs/design/carve-ratifications.md` §2 ("no-dlopen / no C-extension loading")
states that pgrust never loads C shared objects, there is no dlopen path,
`probin` is a registry key, and extensions are in-tree Rust ports. Its re-open
trigger is "A native Rust plugin API being chartered. (That API would be a new,
thread-safe contract — it does not resurrect the C ABI.)"

This ADR turns that mechanism into a product decision and a compatibility
contract, and defines the work needed to make the boundary understandable and
operable.

### Why the PostgreSQL C extension ABI / dlopen is rejected

This is an architectural consequence, not an unfinished port:

1. **Thread model vs process-private assumptions.** C extensions compiled for
   PostgreSQL assume a forked backend process: mutable process globals,
   `_PG_init` running once in a process context, process-lifetime allocations,
   per-process signal state, and copy-on-write isolation between backends.
   pgrust backends are threads in one process
   (`docs/design/carve-ratifications.md` §4). Shared globals, hook-pointer
   mutation, and extension-private caches become cross-thread data races.
2. **Error handling by `longjmp`.** PostgreSQL C extensions use `ereport(ERROR)`
   / `PG_TRY` / `sigsetjmp` to unwind the C stack. Unwinding by `longjmp`
   through Rust frames (with destructors, ownership guards, and Rust libraries)
   is undefined behavior; pgrust's error model is `PgResult`/Rust error
   propagation, not `setjmp`/`longjmp`.
3. **Ambient backend state and memory contexts.** C extension entry points
   receive `fcinfo` and reach ambient thread-local/global state (`MyProc`,
   `CurrentMemoryContext`, `ActiveSnapshot`, error context stacks, relcache,
   catalog caches). pgrust's memory manager, arenas, snapshot handling, and
   internal Rust types are not the C structs/ABI the extension was compiled
   against. There is no stable C ABI for pgrust internals to hand to an
   external object.
4. **Fault containment.** A single process means a segfault, abort, or memory
   corruption in an in-process native extension kills the whole server, not
   one backend. `docs/production/GOALS.md` "Baseline" calls this out as a known
   blocker ("a fatal signal/UB kills the whole server").
5. **Hook and background-worker semantics.** Extensions expect to register
   process-global hooks (`ExecutorStart_hook`, utility hooks, etc.) and to run
   as postmaster-forked background workers. In the threaded model these require
   a new, explicitly synchronized lifecycle and capability contract, not C ABI
   compatibility.
6. **`PG_MODULE_MAGIC`, V1 function-call ABI, and catalog code.** A PostgreSQL
   extension `.so` is compiled against a specific major version's server
   headers, function-manager calling convention, tuple/relation representation,
   and catalog layout. pgrust's `probin` loader resolves an in-tree registry
   key and returns a Rust function pointer; an unknown key produces C's
   `58P01` file-miss taxonomy rather than opening a file
   (`crates/backend/utils/fmgr/dfmgr/src/lib.rs`; fences in
   `docs/design/carve-ratifications.md` §2).
7. **Fenced product surface.** The DDL/resolver fences are intentional and
   user-visible: `CREATE FUNCTION ... LANGUAGE` outside `sql`/`internal`/`c`/
   `plpgsql` is `0A000` "not supported yet";
   `CREATE PROCEDURAL LANGUAGE` with an unregistered handler is `0A000`;
   `CREATE ACCESS METHOD` outside the closed in-tree set is `0A000`;
   `archive_library` and OAuth validator libraries that are not registered
   in-tree fail with C-like errors; `LOAD` of an unregistered library is
   `58P01`. Guard sites are tabulated in
   `docs/design/carve-ratifications.md` §2 and referenced crates such as
   `crates/backend/commands/proclang/src/lib.rs`,
   `crates/backend/commands/amcmds/src/lib.rs`,
   `crates/backend/utils/fmgr/fmgr_core/src/lib.rs`,
   `crates/backend/postmaster/pgarch/src/lib.rs`,
   `crates/backend/libpq/auth_oauth/src/lib.rs`, and
   `crates/backend/commands/functioncmds/src/lib.rs`.

**System-library exception.** `crates/backend/utils/adt/pg_locale/src/icu_ffi.rs`
dlopens the system libicu. That is outside the carve because libicu is a
thread-safe system library with no PostgreSQL ABI, no backend globals, and no
`longjmp` error handling (`docs/design/carve-ratifications.md` §2 scope note).
Likewise system GSSAPI/libpam bindings are system-library FFI, not extension
loading. A future native binding must meet the same bar.

## Evaluation criteria

| Criterion | What it means here |
|---|---|
| Safety under the single-process thread model | Can a third party's code crash, corrupt, race, or bypass pgrust's memory/error/interrupt model? Does it remain safe under parallel query and cancellation? |
| ABI stability | Is there a versioned contract that can survive pgrust internal refactors and PostgreSQL-version parity changes without silently breaking binaries? |
| Performance | Are extension calls and data movement in the hot path (planner/executor/AM/FDW) preserved, or is each call serialized/IPC-bound? |
| Ecosystem reach | Which real PostgreSQL extensions and user workloads can run, and can third parties write new extensions without upstreaming into pgrust? |
| Engineering cost | Build, test, docs, security review, support, and maintenance burden relative to the analytical-replica → primary-DB wedge plan in `docs/production/GOALS.md`. |
| AGPL licensing implications | Compatibility of distributing/linking third-party plugin code with pgrust's AGPL-3.0 license and PostgreSQL-Licensed portions; clarity of the license boundary for plugin authors and commercial adopters. |

## Options considered

### Option A — Thread-safe native plugin ABI (Rust and/or WASM)

Create a new extension contract: out-of-tree plugins are loaded into pgrust
through a versioned plugin interface (native Rust dynamic libraries behind a
stable opaque ABI, and/or WebAssembly modules executed by an embedded runtime
such as wasmtime; `wasmtime` is already a workspace-level dependency for the
wasm tooling in `Cargo.toml`).

**What it would require beyond "expose some functions":**

- **No ambient state.** Plugins receive explicit opaque handles for
  session/transaction/statement context and services; no reliance on global
  pointers or process-wide hooks. Parallel workers and thread migration must be
  defined.
- **Thread-safe error and panic/trap model.** Results returned across the
  boundary without `longjmp`; native plugin panics/UB cannot poison the process
  (WASM gives trap isolation and memory sandboxing; native Rust `dylib`
  plugins are trusted code in the same address space).
- **Ownership and memory accounting.** Explicit allocator/arena APIs, lifetime
  rules, and integration with the single memory budget/query-cancel policy
  described in `README.md`.
- **Capability and hook surface.** Stable interfaces for scalar functions,
  operators/casts/types, FDW/table AM/index AM, procedural languages, triggers,
  background workers, archive modules, WAL/format hooks, and OAuth validators,
  each with a security model (which capabilities a plugin may request).
- **Versioning and distribution.** A stable ABI (Rust does not have a stable
  dylib ABI, so either an opaque C-ABI facade, a serialized interface, or a
  WASM component ABI), semver/compatibility checks, manifests, signing,
  install/load paths, and catalog bootstrap without dlopen-style untracked
  objects.
- **Runtime correctness and performance.** Transaction/MVCC/snapshot
  semantics, WAL/replication correctness, cancellation, stack/memory limits,
  Sanitizer/proof/test infrastructure, and benchmarks showing acceptable
  call overhead.
- **Security review and support.** Threat model for untrusted code, sandbox
  limits (WASM fuel/memory/timeouts), vulnerability process, and compatibility
  guarantees.

**Strengths:** long-term third-party ecosystem and domain-specific extensions
without upstreaming every feature; WASM offers a credible safety story for
untrusted logic.

**Costs/risks:** large new API surface and permanent compatibility burden; no
existing PostgreSQL C extensions are compatible without rewrites; native
plugins reintroduce whole-server crash/UB risk; in-process hook/AM extensions
still need deep pgrust internals exposed; AGPL linking/distribution questions
for plugin authors; investment competes directly with data-safety and
analytical-wedge gates (GOALS priority order: Data safety > Compatibility >
Performance > Feature breadth).

### Option B — Explicitly in-tree-only extensions + prioritized in-tree coverage

Codify the existing ratified model as the product contract:

- Only bundled in-tree Rust extensions are available. There is no public
  third-party extension ABI and no dlopen of PostgreSQL-ABI code.
- Maintain a versioned, documented **bundled extension catalog** (name,
  version, build feature, maturity, known gaps) backed by what is actually
  staged and registered. Today the repository has 50 `.control` files under
  `crates/contrib/*/extension/` and `crates/pl/plpgsql/extension/` (49 contrib
  controls plus `plpgsql.control`), and 47 optional `seams_init` features
  (46 in the `contrib` feature list plus `pgcrypto`); `main_main/full` is the
  shipped set (`crates/backend/main/main_main/Cargo.toml`,
  `crates/_support/seams_init/Cargo.toml`, `README.md` "Building from
  source"). `pgvector`, `bloom`, `tsm_system_rows`, and `tsm_system_time` are
  linked unconditionally in `seams_init`; test modules
  (`injection_points`, `test_custom_types`) are staged only for test builds.
  Presence of a control file is not a maturity claim; each bundled extension
  still needs its own verification status.
- Prioritize in-tree work by the two wedges: (1) analytical replica/columnar
  data movement, observability, and common compatibility types/functions;
  (2) bounded single-node primary essentials. Defer broad "most of contrib"
  parity claims unless each claim is reproducible by documented tests.
- Improve migration guidance and compatibility diagnostics (clear error
  messages, documented alternatives, supported schema patterns), and keep
  official PostgreSQL 18 client tools as the documented operational bridge for
  dump/restore where native tools do not exist (`README.md` Docker/building
  sections; `docs/runbooks/operations.md` §12).

**Strengths:** preserves the safety property of the threaded single process;
zero new ABI stability burden; lowest near-term cost; aligns with the explicit
wedge and the ratified carve; faster path to trustworthy analytical replica.

**Costs/risks:** cannot run PostGIS, TimescaleDB, Citus, pg_partman, or custom
C extensions; requires compiling and maintaining each port in-tree; users must
migrate schemas/features or keep native PostgreSQL as source of truth; third
parties cannot ship extensions independently (upstream contribution/patches
only; `README.md` "Contributing" says PRs are not actively accepted right now).

### Option C — Out-of-process extension service / compatibility shim

Run extension functionality in a separate process and bridge it to pgrust.
Two very different shapes:

1. **Service/FDW pattern (viable integration pattern).** An external process
   exposes an API, and pgrust SQL calls it through an in-tree FDW/dblink/SQL
   functions or the application layer. The service owns its own data model and
   semantics; pgrust retains SQL planning/execution for pgrust tables.
2. **Transparent C-extension compatibility shim (not viable in-process).**
   Load PostgreSQL `.so` files in a helper process that emulates PostgreSQL
   backend internals and synchronizes transactions/snapshots/catalog with
   pgrust. To support PostGIS/planner/AM/type hooks transparently, the helper
   would need a real C PostgreSQL backend (its own data directory, memory
   contexts, fmgr, executor, WAL), essentially running a second database with
   CDC/2PC or proxying queries; it cannot call pgrust's Rust internals or share
   pgrust transactions. Alternatively embedding pgrust as a library behind a
   PostgreSQL-compatible C facade would require reimplementing the C server
   ABI surface that §2 rejects.

**What Option C would require (service pattern):** a stable API/contract,
authentication and authorization between server and sidecar, transaction and
snapshot boundaries, failure/retry semantics, observability, and acceptance
that planner/executor/AM hooks, custom indexes, and in-transaction writes are
not transparent.

**Strengths:** process isolation from crashes; avoids exposing pgrust
internals; clear process/license boundary; can reuse external software behind
SQL/FDW.

**Costs/risks:** IPC/serialization latency and data copies; no transparent
PostgreSQL extension compatibility; high complexity for consistency/failover;
not a substitute for planner/executor hooks or custom storage/PL extensions;
AGPL boundary needs legal review but is generally cleaner across a process
boundary.

## Comparison

| Criterion | A: native Rust/WASM plugin ABI | B: in-tree only | C: out-of-process service/shim |
|---|---|---|---|
| Safety under single-process thread model | WASM good (sandbox/traps), native dylib weak (trusted, whole-server crash/UB still possible); requires new context/error/memory contract | Strongest: all code compiled, tested, memory-managed in-tree; unsafe confined to reviewed code | Good crash isolation; new consistency/auth/DoS surface; shim adds a second stateful database |
| ABI stability | New permanent contract to design and support; Rust has no stable dylib ABI; WASM needs host interface versioning | No external ABI; internal refactors stay free | Stable SQL/HTTP/wire boundary, but semantic compatibility (transactions, hooks) is incomplete |
| Performance | Native near-zero overhead possible but unsafe; WASM boundary/serialization costs; AM/executor hot paths hard | Native Rust in-tree calls; best hot-path performance | IPC/network/serialization overhead; unsuitable for hot-path index/scan/filter hooks |
| Ecosystem reach | New ecosystem only; existing C extensions still need rewrites; long-term potentially broad | Limited to what pgrust ships; upstreaming required | Can integrate external services/APIs; **does not** give transparent C-extension ecosystem |
| Engineering cost | Very high (API, SDK, sandbox, security, tests, compatibility guarantees) | Low–moderate (per-extension porting and verification); prioritized by wedge | High for transparent shim and near-impossible without C PostgreSQL; moderate for documented service/FDW pattern |
| AGPL licensing implications | In-process linking of third-party plugins raises AGPL combined-work/distribution questions; WASM loading still needs counsel review; plugin licenses may be incompatible | Cleanest distribution story: all bundled code is under repo AGPL/PostgreSQL/third-party notices (`LICENSE`, `NOTICE`); external users interact over network/SQL | Process boundary makes separate licensing/ownership clearer; still requires legal review of AGPL §13 network-use obligations for hosted pgrust |

## Recommendation and rationale

Adopt **Option B** for the v0.4-beta → v1 horizon and make it explicit in user
documentation, bundle metadata, and support policy.

Rationale:

1. **Consistency with ratified architecture and priorities.** The carve
   already rejects C ABI/dlopen for thread-model safety
   (`docs/design/carve-ratifications.md` §2, §4). GOALS orders
   data safety > compatibility > performance > feature breadth. A new plugin
   ABI is a large, permanent compatibility and security commitment that does
   not serve the near-term analytical-replica wedge.
2. **The ambiguous promise is the real problem.** Users need a truthful
   boundary and migration paths more than a speculative plugin API. Explicit
   in-tree-only framing removes the "looks like Postgres, so my extension
   should load" failure mode.
3. **Ecosystem reach is not actually solved by A or C in the near term.**
   Existing C extensions require PostgreSQL C internals and will not run
   unmodified under a new Rust/WASM ABI; a transparent out-of-process shim
   would require a second PostgreSQL engine. Neither is a shortcut to PostGIS
   or TimescaleDB compatibility.
4. **Option B keeps the re-open trigger honest.** If demand for external
   plugins becomes concrete, the architecture can charter a new thread-safe
   contract under §2's trigger; nothing in Option B precludes it, and the
   boundary documentation defines the contract that a future API must satisfy.
5. **Out-of-process integration remains available.** Document the service/FDW
   pattern as the supported migration path when a dependency cannot be
   ported; do not market it as PostgreSQL C-extension compatibility.

## Phased plan

| Phase | Timeframe / gate | Work | Exit criteria |
|---|---|---|---|
| 0 — Publish boundary | Now (W10) | Ratify this ADR; publish `docs/compatibility-matrix.md` and `docs/production/ecosystem-gap-analysis.md`; add extension boundary language to release notes/status docs; fix doc drift that implies SQL_ASCII or arbitrary extension support | User-facing docs state in-tree-only + no C ABI in one consistent place; docs reviewed by coordinator |
| 1 — Bundled catalog and analytical wedge | 0–6 months (Wedge 1) | Generate a versioned bundled-extension catalog from `crates/contrib/*/extension/*.control` + `seams_init` features (name, version, build feature, test status, known gaps); prioritize/verify extensions needed for analytical replica/data movement (e.g. parquet ingest, FDW/dblink patterns, observability, common types); ensure release tarballs stage the documented control/SQL share files; document migration recipes for PostGIS/TimescaleDB/Citus/pg_partman/PLs | Catalog reproducible from repo; every listed extension has a documented support level; release artifact `pg_available_extensions` matches catalog; migration guide published |
| 2 — Bounded primary hardening | 6–12 months (Wedge 2) | Close extension gaps for primary wedges only on concrete demand; add extension upgrade/dump-restore drills using official PostgreSQL 18 client tools where supported; resolve extension/format upgrade policy with W7; keep no-dlopen fences and add regression tests for clean errors | Extension-related data-safety/upgrade drills pass against supported catalog; error taxonomy pinned; no external ABI claimed |
| 3 — Re-open review (conditional) | 12+ months or concrete demand | Only if §2 re-open trigger is chartered: write an RFC for a thread-safe plugin API (prefer WASM sandbox for untrusted logic; native Rust dylibs only as trusted modules behind stable facade); define ABI versioning, capability/security model, memory/error/cancel integration, SDK, conformance/bench gates; legal review of AGPL implications | Product decision on A: continue B or charter an implementation lane; no partial undocumented ABI |

## Migration guidance for users of unsupported extensions and PLs

The extensions below are **not** in pgrust's in-tree catalog (no matching
crates/control files under `crates/contrib` or `crates/pl`; only the vendored
PostgreSQL reference tree under `crates/postgres-18.6-reference/` contains C
sources). They cannot be loaded through `CREATE EXTENSION` or `CREATE LANGUAGE`
in product builds.

| Dependency | Status | Near-term migration path | If you must have it today |
|---|---|---|---|
| **PostGIS** | Unsupported (no C extension loading; not ported in-tree) | Keep native PG 18 as source of truth and project geometry into ordinary columns (lat/lon/scalar/binary) for the analytical replica; do precomputation on PG 18. Use app/service-level geo logic or an external service via SQL/FDW/ETL. | Keep the geospatial database on PostgreSQL 18; do not expect pgrust to run PostGIS schemas directly. |
| **TimescaleDB** | Unsupported (not ported in-tree) | Use pgrust native declarative partitioning plus `pgrcolumnar` tables for time-series analytics; replace hypertable retention/compression with partition maintenance and columnar storage; load via ETL/COPY parquet (ingest-only). | Keep TimescaleDB on PostgreSQL 18; feed pgrust an analytical replica schema without TimescaleDB objects. |
| **Citus** | Unsupported (pgrust wedge is single-node; no distributed extension) | Keep the Citus cluster as source of truth; replicate or ETL an analytics schema into single-node pgrust; avoid Citus-specific functions/DDL in replicated schemas (logical replication compatibility to be verified separately). | Keep distributed writes on PostgreSQL/Citus; treat pgrust as a downstream analytical engine, not a Citus node. |
| **pg_partman** | Unsupported (not ported in-tree) | Use native declarative partitioning; implement partition creation/retention in application jobs or SQL scheduled by the included in-tree `pg_cron` (verify `pg_cron` maturity for your build); keep partition maintenance out of the hot path. | Keep pg_partman on PostgreSQL 18, or move maintenance to external scheduler/cron before migrating. |
| **PL/Python, PL/Perl, PL/Tcl** | Unsupported: `CREATE FUNCTION ... LANGUAGE <pl>` returns `0A000: language "<pl>" is not supported yet`; README says not supported yet (`README.md` lines 263–267; `docs/design/carve-ratifications.md` §2) | Rewrite functions/triggers in SQL or PL/pgSQL (in-tree `crates/pl/plpgsql`), or move procedural logic to the application/service layer; call external services from the application; keep untrusted language logic out of replicated schemas. | Keep workloads requiring embedded Python/Perl/Tcl on PostgreSQL 18, or refactor before using pgrust as primary. |

For data migration, plan on PostgreSQL 18 client tools (`pg_dump`/`pg_restore`)
where supported by the documented drill (pgrust does not ship native
`pg_dump`/`pg_restore`; see `docs/compatibility-matrix.md` and
`docs/runbooks/operations.md` §12). Columnar tables from v0.3 require dump and
restore into v0.4 (`README.md`). Non-UTF8 dumps must be restored into a UTF8
database, using client encoding conversion
(`docs/design/carve-ratifications.md` §11 addendum).

## Consequences

- **Positive:** one consistent public answer to "can I load my extension?";
  no new ABI/sandbox security burden before production gates; preserves
  single-process memory/thread safety; in-tree ports stay simple to build,
  test, stage, and audit.
- **Negative:** ecosystem breadth remains limited; users with hard PostGIS/
  TimescaleDB/Citus/pg_partman/PL dependencies are not addressable as primary
  migration targets; porting requests become upstream sequencing decisions.
- **Risks / mitigations:** bundled extension presence could still be read as
  full support unless the catalog states maturity and verification status
  (Phase 1); doc drift (e.g., older references to SQL_ASCII in
  `docs/runbooks/operations.md` §2 vs the §11 addendum ruling UTF8-only) must
  be corrected by the owning docs lane; AGPL obligations for hosted pgrust
  remain a legal review item (W4/G2).

## Follow-up decisions and owners

Owners are role placeholders to be assigned by the swarm coordinator; no
individual is assumed.

| # | Decision / action | Suggested owner | Trigger / dependency |
|---|---|---|---|
| 1 | Ratify Option B as the public extension contract and update release/status docs | Architecture lead + Docs lead | This ADR review |
| 2 | Publish the bundled-extension catalog with per-extension support level, build feature, and verification status | Release lead + Extension maintainers | Phase 1; depends on G0/W1 verification gates |
| 3 | Resolve documentation drift on SQL_ASCII vs UTF8-only and stale references to `notes/`/`docs/design/wasm-crate-ledger.md` (actual path: `wasm/wasm-crate-ledger.md`) | Docs lead | G0 doc-consistency work |
| 4 | Decide support boundary for operational tools (native tools vs official PostgreSQL 18 clients) and test matrix | Release lead + W3/W7 | Depends on W3 backup/restore drills |
| 5 | Legal review of AGPL-3.0 distribution/network-use obligations and plugin/license boundary | Security/legal owner (W4) | G2 security baseline |
| 6 | Define metrics/evidence required to re-open §2 plugin-API trigger (concrete user demand, security model, sandbox choice, staffing) | Architecture lead + Product | Phase 3 review; not before Wedge 1 gates |
| 7 | Decide whether WASM sandboxed plugins (if ever chartered) are the only untrusted-code path; native Rust plugins trusted-only | Architecture lead + Security | Only if #6 opens |
