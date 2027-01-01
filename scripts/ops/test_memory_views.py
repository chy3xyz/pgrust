#!/usr/bin/env python3
"""Static consistency checks for the memory broker/pool SQL views (W223).

Stdlib-only. Fails closed when the declarations in scripts/memory-broker-views.sql,
the Rust builtin table (crates/gravity/hosts/src/membroker/view.rs) and the
row constants in membroker/{pool,settings}.rs drift apart, and checks the
pgrust_memory_pool / memctx / queries.sql wiring added in W223.

Run: python3 scripts/ops/test_memory_views.py

When run from an unpacked release tarball (BUILD_INFO.json at the root, no
Cargo.toml) the Rust/SQL source inputs are absent by design: the script prints
an explicit repo-only SKIP message and exits 77. In a source checkout, missing
inputs remain a hard failure (exit 1).
"""

from __future__ import annotations

import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SQL = ROOT / "scripts" / "memory-broker-views.sql"
VIEW_RS = ROOT / "crates" / "gravity" / "hosts" / "src" / "membroker" / "view.rs"
POOL_RS = ROOT / "crates" / "gravity" / "hosts" / "src" / "membroker" / "pool.rs"
SETTINGS_RS = ROOT / "crates" / "gravity" / "hosts" / "src" / "membroker" / "settings.rs"
SIMPLE_QUERY_RS = ROOT / "crates" / "backend" / "tcop" / "postgres" / "src" / "simple_query.rs"
QUERIES_SQL = ROOT / "deploy" / "monitoring" / "queries.sql"

MOD_RS = ROOT / "crates" / "gravity" / "hosts" / "src" / "membroker" / "mod.rs"
STACK_MEM_RS = ROOT / "crates" / "backend" / "tcop" / "postgres" / "src" / "stack_mem.rs"
REPO_ONLY_INPUTS = (
    SQL,
    VIEW_RS,
    POOL_RS,
    SETTINGS_RS,
    SIMPLE_QUERY_RS,
    QUERIES_SQL,
    MOD_RS,
    STACK_MEM_RS,
)

POOL_COLS = ["kind", "name", "value", "source", "note"]
SETTINGS_COLS = ["kind", "name", "value", "default_value", "source", "set_by", "doc"]


def is_packaged_tarball() -> bool:
    return (ROOT / "BUILD_INFO.json").is_file() and not (ROOT / "Cargo.toml").is_file()


def check_repo_only_inputs() -> bool:
    """Return False after announcing a packaged-tarball skip; fail elsewhere."""
    missing = [str(path.relative_to(ROOT)) for path in REPO_ONLY_INPUTS if not path.is_file()]
    if not missing:
        return True
    if is_packaged_tarball():
        print(
            "memory-views contract: SKIP (repo-only source inputs absent from "
            "packaged tarball: %s)" % ", ".join(missing)
        )
        return False
    raise SystemExit(
        "memory-views check: missing required repository input(s): %s" % ", ".join(missing)
    )


def read(path: Path) -> str:
    try:
        return path.read_text(encoding="utf-8")
    except OSError as exc:
        raise SystemExit("memory-views check: cannot read %s: %s" % (path, exc)) from exc


def parse_sql_functions(sql: str) -> dict[str, list[str]]:
    funcs: dict[str, list[str]] = {}
    pat = re.compile(
        r"CREATE\s+OR\s+REPLACE\s+FUNCTION\s+([a-zA-Z_][a-zA-Z0-9_]*)\s*\((.*?)\)\s*RETURNS",
        re.S,
    )
    for m in pat.finditer(sql):
        name, body = m.group(1), m.group(2)
        cols = re.findall(r"\bOUT\s+([a-zA-Z_][a-zA-Z0-9_]*)\s+([a-zA-Z0-9_\[\]]+)", body)
        funcs[name] = [c for c, _ in cols]
    return funcs


def parse_views(sql: str) -> dict[str, str]:
    views: dict[str, str] = {}
    pat = re.compile(
        r"CREATE\s+OR\s+REPLACE\s+VIEW\s+([a-zA-Z_][a-zA-Z0-9_]*)\s+AS\s+(.*?);",
        re.S,
    )
    for m in pat.finditer(sql):
        views[m.group(1)] = " ".join(m.group(2).split())
    return views


def parse_rust_const(path: Path, name: str) -> int:
    text = read(path)
    m = re.search(r"pub\s+const\s+%s\s*:\s*usize\s*=\s*(\d+)\s*;" % re.escape(name), text)
    if not m:
        raise SystemExit("memory-views check: missing %s in %s" % (name, path))
    return int(m.group(1))


def parse_switches() -> list[tuple[str, str]]:
    text = read(SETTINGS_RS)
    m = re.search(r"const\s+SWITCHES\s*:\s*\[Switch;\s*(\d+)\]\s*=\s*\[(.*?)\n\];", text, re.S)
    if not m:
        raise SystemExit("memory-views check: SWITCHES table not found")
    declared = int(m.group(1))
    entries = re.findall(
        r"Switch\s*\{\s*name:\s*\"([^\"]+)\",\s*var:\s*\"([^\"]+)\",",
        m.group(2),
        re.S,
    )
    if len(entries) != declared:
        raise AssertionError(
            "SWITCHES declares %d entries but has %d" % (declared, len(entries))
        )
    return entries


def main() -> int:
    if not check_repo_only_inputs():
        return 77
    sql = read(SQL)
    view_rs = read(VIEW_RS)
    pool_rs = read(POOL_RS)
    settings_rs = read(SETTINGS_RS)
    simple_query_rs = read(SIMPLE_QUERY_RS)
    queries_sql = read(QUERIES_SQL)
    checks = 0

    funcs = parse_sql_functions(sql)
    views = parse_views(sql)
    for fn in ("pgrust_memory_pool", "pgrust_memory_settings"):
        if fn not in funcs:
            raise AssertionError("missing SQL function %s" % fn)
        if fn not in views:
            raise AssertionError("missing SQL view %s" % fn)
        if "DROP VIEW IF EXISTS %s;" % fn not in sql:
            raise AssertionError("missing DROP VIEW IF EXISTS %s" % fn)
        if "DROP FUNCTION IF EXISTS %s();" % fn not in sql:
            raise AssertionError("missing DROP FUNCTION IF EXISTS %s()" % fn)
        checks += 4

    # Rust row-column constants must match the SQL OUT columns in order.
    pool_cols = parse_rust_const(POOL_RS, "POOL_COLS")
    settings_cols = parse_rust_const(SETTINGS_RS, "SETTINGS_COLS")
    assert pool_cols == len(funcs["pgrust_memory_pool"]) == len(POOL_COLS), (
        pool_cols,
        funcs["pgrust_memory_pool"],
    )
    assert funcs["pgrust_memory_pool"] == POOL_COLS, funcs["pgrust_memory_pool"]
    assert settings_cols == len(funcs["pgrust_memory_settings"]) == len(SETTINGS_COLS), (
        settings_cols,
        funcs["pgrust_memory_settings"],
    )
    assert funcs["pgrust_memory_settings"] == SETTINGS_COLS, funcs["pgrust_memory_settings"]
    assert "pub struct Row" in pool_rs and "pub struct Row" in settings_rs
    for field in ("pub kind:", "pub name:", "pub value:", "pub source:"):
        assert field in pool_rs, "pool row field %s" % field
    assert "pub note:" in pool_rs
    assert "pub const POOL_COLS: usize = 5;" in pool_rs
    assert "CREATE OR REPLACE VIEW pgrust_memory_pool AS SELECT * FROM pgrust_memory_pool();" in sql
    assert "pgrust_memory_pool" in views and views["pgrust_memory_pool"] == "SELECT * FROM pgrust_memory_pool()"
    checks += 9

    # Every SQL builtin must be registered in BROKER_BUILTINS, and vice versa.
    sql_funcs = set(funcs)
    rust_funcs = set(re.findall(r'name:\s*"(pgrust_memory_[a-z0-9_]+)"', view_rs))
    missing_rust = sql_funcs - rust_funcs
    missing_sql = rust_funcs - sql_funcs
    assert not missing_rust, "SQL functions missing from BROKER_BUILTINS: %s" % sorted(missing_rust)
    assert not missing_sql, "Rust builtins missing from SQL: %s" % sorted(missing_sql)
    assert 'PGRUST_MEMORY_POOL_FOID: Oid = 9082' in view_rs
    assert re.search(r'name:\s*"pgrust_memory_pool"', view_rs)
    assert "PGRUST_MEMORY_POOL_FOID" in view_rs
    assert re.search(r"foid:\s*PGRUST_MEMORY_POOL_FOID,\s*name:\s*\"pgrust_memory_pool\"", view_rs)
    # Every SQL function and view is dropped before being recreated.
    for fn in sorted(sql_funcs):
        assert "DROP FUNCTION IF EXISTS %s();" % fn in sql, "missing drop for %s" % fn
        assert "CREATE OR REPLACE FUNCTION %s(" % fn in sql, fn
    for v in sorted(views):
        assert "DROP VIEW IF EXISTS %s;" % v in sql, "missing drop for view %s" % v
        assert "CREATE OR REPLACE VIEW %s AS" % v in sql, v
    checks += 7 + len(sql_funcs) * 2 + len(views) * 2

    # Settings switches: unique env var/name, idle-tail and allocator rows present, size literal matches.
    switches = parse_switches()
    names = [n for n, _ in switches]
    vars_ = [v for _, v in switches]
    assert len(set(names)) == len(names), "duplicate switch name"
    assert len(set(vars_)) == len(vars_), "duplicate switch env variable"
    for want in (
        "allocator",
        "pool_mcx",
        "pool_gravity",
        "pool_cache",
        "pool_buffers",
        "pool_keepers",
        "pool_debug",
        "pool_idle_tail",
        "pool_peak_release",
    ):
        assert want in names, "missing settings switch %s" % want
    by_name = dict(switches)
    assert by_name["allocator"] == "PGRUST_ALLOCATOR"
    assert by_name["pool_idle_tail"] == "PGRUST_POOL_IDLE_TAIL"
    assert by_name["pool_peak_release"] == "PGRUST_POOL_PEAK_RELEASE"
    checks += 6

    # Wiring: memctx uses the pagepool accounting surface, queries.sql documents the new view/range.
    assert "pagepool::accounting()" in simple_query_rs
    assert "pagepool::write_memctx_pool(" in simple_query_rs
    assert "FROM pgrust_memory_pool" in queries_sql
    assert "9070-9082" in queries_sql
    assert "idle_tail" in pool_rs and "allocator_env_unknown" in pool_rs
    assert "pub mod pool;" in read(MOD_RS)
    # W237: stack accounting and allocator-retained definition wired in Rust, memctx, SQL comment and contract.
    for needle in (
        '"stack"',
        '"retained"',
        '"mapped_bytes"',
        '"resident_bytes"',
        '"pool_present_free"',
        '"resident_source"',
        '"live_source"',
        '"resident_minus_live_plus_not_resident"',
        "pagegive::thread_stacks()",
        "memruntime::allocator_accounting()",
    ):
        assert needle in pool_rs, "pool.rs missing W237 %s" % needle
    for needle in (
        '("thread_stacks", stack_resident',
        '"measured: resident Rss of main + pthread stack mappings',
        '"pool_present_free"',
        '"mimalloc_resident"',
    ):
        assert needle in view_rs, "view.rs missing W237 %s" % needle
    for needle in (
        "format_stack_census",
        "format_thread_stacks",
        "pagegive::thread_stacks()",
        "memruntime::allocator_accounting()",
        "write_memctx_allocator_retained",
        "pin_excluded_kb",
    ):
        assert needle in simple_query_rs or needle in read(STACK_MEM_RS), (
            "memctx/stack_mem missing W237 %s" % needle
        )
    assert "kind 'stack'" in sql
    assert "allocator-retained decomposition" in sql
    assert "resident_source" in sql
    checks += 21

    print(
        "memory-views contract: OK (%d checks; %d functions, %d views, %d settings switches)"
        % (checks, len(sql_funcs), len(views), len(switches))
    )
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except AssertionError as exc:
        print("memory-views contract: FAIL: %s" % exc, file=sys.stderr)
        sys.exit(1)
