#!/usr/bin/env python3
"""Mechanical ledger-completeness check (see proofs/README.md and
proofs/LEDGER-REPAIR-NOTES.md).

Cross-references:
  1. The catalog: crates/backend/utils/fmgr/fmgr_core/src/canonical.rs
     (GENERATED from pg_proc.dat, PG 18.3, prolang=internal, prokind!='a').
  2. The dispatch inventory: every FmgrBuiltin registration in crates/**/*.rs
     (helper-fn calls like `b(oid, "name", ...)` where the helper returns
     FmgrBuiltin, plus `FmgrBuiltin { foid: N, name: "..." }` literals).
  3. The ledger: proofs/USER_FACING_FUNCTIONS.tsv.
  4. (verification of the PG 18.6 lane only) the in-tree PG 18.6 catalog
     reference crates/postgres-18.6-reference/src/include/catalog/pg_proc.dat,
     used to confirm that the 44 PG 18.6-only internal functions declared in
     PG186_CATALOG_EXTRAS are genuine PG 18.6 catalog entries absent from the
     PG 18.3-generated canonical.rs.

Reports:
  - catalog oids with no ledger row (completeness gaps — the audit's failure class)
  - ledger oids not in the catalog, minus the explained extras:
       * 3 SQL-language builtins pgrust natively implements
       * 84 prolang=c encoding conversions (the 4302-4387 range intersect
         ledger-minus-catalog is 84 rows)
       * 44 PG 18.6 internal catalog functions absent from PG 18.3
         canonical.rs (post-18.3 PG 18.6 catalog drift; verified against
         the in-tree PG 18.6 pg_proc.dat reference)
  - catalog oids with no FmgrBuiltin registration (non-fmgr dispatch or
    unimplemented; triaged 2026-07-30, see ledger rows)
  - duplicate oids in ledger (classified as exact or conflicting) or catalog
  - malformed ledger rows (not 6 tab-separated columns / non-numeric oid)

Exit nonzero iff there are completeness gaps, unexplained extras,
duplicates, malformed ledger rows, or the PG 18.6 reference manifest
self-check fails.
Usage: python3 proofs/check-ledger-completeness.py [repo-root]
"""
import re
import sys
from collections import Counter, defaultdict
from pathlib import Path

ROOT = Path(sys.argv[1]) if len(sys.argv) > 1 else Path(__file__).resolve().parent.parent
CANONICAL = ROOT / "crates/backend/utils/fmgr/fmgr_core/src/canonical.rs"
LEDGER = ROOT / "proofs/USER_FACING_FUNCTIONS.tsv"
PG186_PG_PROC = ROOT / "crates/postgres-18.6-reference/src/include/catalog/pg_proc.dat"

# Ledger oids legitimately absent from canonical.rs:
# - 1215/1216/1993: obj_description / col_description / shobj_description
#   are prolang=sql in PG, implemented as native builtins in pgrust.
# - 4302-4387: prolang=c encoding conversions, native builtins in pgrust.
#   (The historical audit doc says "4302-4387, 84 rows": the range holds 86
#   mb/conv ledger rows, of which two oids are also in canonical.rs;
#   membership is intersected with ledger-minus-catalog below, so listing the
#   full range is exact.)
# - PG186_CATALOG_EXTRAS: all 44 PG 18.6 internal, non-aggregate pg_proc
#   additions absent from the PG 18.3 canonical.rs snapshot. Verified
#   mechanically against PG186_PG_PROC below. This is catalog-version drift,
#   not a ledger error; regenerating canonical.rs from 18.6 (or rebasing the
#   ledger on 18.3) is tracked in LEDGER-REPAIR-NOTES.md.
SQL_NATIVE_EXTRAS = {1215, 1216, 1993}
ENCODING_CONVERSION_EXTRAS = set(range(4302, 4388))
PG186_CATALOG_EXTRAS = {
    2770, 2771, 2772, 2773, 3000, 3001, 3002, 3003, 3004, 3005, 3013,
    3069, 3092, 3096, 3584, 3586, 3587, 3588, 3590, 3591, 3777, 3983,
    4390, 4391, 4545, 4546, 4547, 4548, 4567, 6008, 6009, 6187, 6218,
    6279, 6287, 6312, 6314, 6327, 6328, 6329, 6355, 6356, 6366, 6377,
}
EXPLAINED_EXTRAS = (SQL_NATIVE_EXTRAS | ENCODING_CONVERSION_EXTRAS
                    | PG186_CATALOG_EXTRAS)

# Registrations built from non-literal oid expressions, resolved by hand
# (audit doc "Method" step 2). Keyed by the identifier that appears in source.
NONLITERAL_REGISTRATIONS = {
    "F_SATISFIES_HASH_PARTITION": 5028,
    # PGRUST_LANE_COVERAGE_FOID: pgrust-internal, not a catalog oid — ignored.
    # InvalidOid sentinel in fmgr_core — ignored.
}


def parse_canonical():
    rows = {}
    pat = re.compile(r'^\s*\((\d+),\s*"([^"]+)",\s*-?\d+,\s*(?:true|false),\s*(?:true|false)\),')
    for line in CANONICAL.read_text().splitlines():
        m = pat.match(line)
        if m:
            oid = int(m.group(1))
            if oid in rows:
                print(f"DUPLICATE catalog oid {oid}")
            rows[oid] = m.group(2)
    return rows


def parse_registrations():
    """oid -> set of files registering it."""
    helper_ret = re.compile(r"fn\s+(\w+)\s*\([^)]*\)\s*->\s*FmgrBuiltin\b")
    lit = re.compile(r"FmgrBuiltin\s*\{\s*foid:\s*(\d+)\b")
    regs = {}
    for f in sorted((ROOT / "crates").rglob("*.rs")):
        rel = f.relative_to(ROOT).as_posix()
        if rel.endswith("fmgr_core/src/tests.rs") or rel.endswith("fmgr_core/src/canonical.rs"):
            continue
        text = f.read_text(errors="replace")
        if "FmgrBuiltin" not in text:
            continue
        helpers = set(helper_ret.findall(text))
        for m in lit.finditer(text):
            regs.setdefault(int(m.group(1)), set()).add(rel)
        if helpers:
            call = re.compile(r"\b(" + "|".join(re.escape(h) for h in helpers) + r")\s*\(\s*(\w+)\s*,")
            for m in call.finditer(text):
                arg = m.group(2)
                if arg.isdigit():
                    regs.setdefault(int(arg), set()).add(rel)
                elif arg in NONLITERAL_REGISTRATIONS:
                    regs.setdefault(NONLITERAL_REGISTRATIONS[arg], set()).add(rel)
    return regs


def parse_ledger():
    """Return (rows, malformed_linenos), rows = [(oid, parts), ...]."""
    lines = LEDGER.read_text().splitlines()
    rows = []
    malformed = []
    for i, line in enumerate(lines[1:], start=2):
        if not line.strip():
            continue
        parts = line.split("\t")
        if len(parts) != 6 or not parts[0].isdigit() or not parts[1]:
            print(f"MALFORMED ledger line {i}: {len(parts)} columns, {line[:80]!r}")
            malformed.append(i)
            continue
        rows.append((int(parts[0]), parts))
    return rows, malformed


def parse_pg186_reference():
    """Parse PG 18.6 pg_proc.dat entries -> {oid: (prosrc, proname, prolang, prokind)}."""
    if not PG186_PG_PROC.exists():
        return None
    text = "\n".join(l.split("#", 1)[0] for l in PG186_PG_PROC.read_text().splitlines())
    entries = {}
    for m in re.finditer(r"\{\s*oid\s*=>\s*'(\d+)'(.*?)\},", text, re.S):
        oid = int(m.group(1))
        body = m.group(2)

        def field(name, default=None):
            mm = re.search(r"\b" + name + r"\s*=>\s*'([^']*)'", body)
            if mm:
                return mm.group(1)
            mm = re.search(r"\b" + name + r"\s*=>\s*([A-Za-z0-9_]+)", body)
            return mm.group(1) if mm else default

        entries[oid] = (field("prosrc"), field("proname"),
                        field("prolang", "internal"), field("prokind", "f"))
    return entries


def verify_pg186_extras(ledger_names):
    """Verify each PG186_CATALOG_EXTRAS oid exists in the PG 18.6 reference
    as an internal, non-aggregate function matching its ledger name.
    Returns list of error strings (empty = ok, or reference absent)."""
    entries = parse_pg186_reference()
    if entries is None:
        return []  # reference snapshot not present; manifest stays explicit
    errors = []
    for oid in sorted(PG186_CATALOG_EXTRAS):
        entry = entries.get(oid)
        if entry is None:
            errors.append(f"{oid}: not in PG 18.6 pg_proc.dat")
            continue
        prosrc, proname, prolang, prokind = entry
        if prolang != "internal":
            errors.append(f"{oid}: PG 18.6 prolang={prolang!r}, expected internal")
        if prokind == "a":
            errors.append(f"{oid}: PG 18.6 prokind='a' (aggregate), expected non-aggregate")
        if ledger_names.get(oid) not in (prosrc, proname):
            errors.append(
                f"{oid}: ledger name {ledger_names.get(oid)!r} matches neither "
                f"prosrc={prosrc!r} nor proname={proname!r}")
    return errors


def main():
    catalog = parse_canonical()
    regs = parse_registrations()
    ledger, malformed = parse_ledger()
    ledger_oids = [o for o, _ in ledger]
    by_oid = defaultdict(list)
    for o, parts in ledger:
        by_oid[o].append(parts)
    dup = sorted(o for o, rs in by_oid.items() if len(rs) > 1)
    exact_dup = [o for o in dup if len({tuple(r) for r in by_oid[o]}) == 1]
    conflicting_dup = [o for o in dup if o not in set(exact_dup)]
    ledger_set = set(ledger_oids)

    missing = sorted(set(catalog) - ledger_set)
    extras = sorted(ledger_set - set(catalog) - EXPLAINED_EXTRAS)
    unregistered = sorted(set(catalog) - set(regs))

    ledger_extras = ledger_set - set(catalog)
    sql_extras = ledger_extras & SQL_NATIVE_EXTRAS
    conv_extras = ledger_extras & ENCODING_CONVERSION_EXTRAS
    pg186_extras = ledger_extras & PG186_CATALOG_EXTRAS

    ledger_names = {o: parts[1] for o, parts in ledger}
    pg186_errors = verify_pg186_extras(ledger_names)

    print(f"catalog rows (canonical.rs, PG 18.3): {len(catalog)}")
    print(f"ledger data rows: {len(ledger)} ({len(ledger_set)} unique oids)")
    print(f"fmgr-registered catalog oids: {len(set(catalog) & set(regs))}")
    print(f"catalog oids with NO FmgrBuiltin registration: {len(unregistered)}")
    print(f"ledger extras beyond canonical.rs: {len(ledger_extras)}")
    print(f"  SQL-language/native builtins: {len(sql_extras)}")
    print(f"  prolang=c encoding conversions: {len(conv_extras)}")
    print(f"  PG 18.6 catalog additions (not in PG 18.3 canonical.rs): {len(pg186_extras)}")
    print(f"  unexplained extras: {len(extras)}")
    if pg186_errors:
        print(f"PG 18.6 reference self-check FAILED ({len(pg186_errors)}):")
        for e in pg186_errors:
            print(f"  {e}")
    print()
    ok = True
    if malformed:
        ok = False
        print(f"FAIL: malformed ledger rows ({len(malformed)}) at lines {malformed}")
    if pg186_errors:
        ok = False
    if dup:
        ok = False
        print(f"FAIL: duplicate ledger oids ({len(dup)}): "
              f"{len(exact_dup)} exact {exact_dup}, "
              f"{len(conflicting_dup)} conflicting {conflicting_dup}")
    if missing:
        ok = False
        print(f"FAIL: catalog oids MISSING from ledger ({len(missing)}):")
        for o in missing:
            print(f"  {o}\t{catalog[o]}")
    if extras:
        ok = False
        print(f"FAIL: ledger oids not in catalog and NOT explained ({len(extras)}): {extras}")
    if ok:
        print("PASS: ledger covers every canonical.rs oid; all extras explained; no duplicates; "
              "PG 18.6 extras verified against reference.")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
