# Ledger repair notes — duplicate baseline and PG 18.3/18.6 drift

Date: 2026-12-22
Scope: `proofs/USER_FACING_FUNCTIONS.tsv`,
`proofs/check-ledger-completeness.py`, `proofs/README.md`,
`proofs/LEDGER-DUPLICATE-RECONCILIATION.tsv`.

## Baseline before repair

`python3 proofs/check-ledger-completeness.py` exited **1**:

```
catalog rows (canonical.rs): 3058
ledger data rows: 3400 (3189 unique oids)
fmgr-registered catalog oids: 217
catalog oids with NO FmgrBuiltin registration: 2841
ledger extras explained by audit doc: 87

FAIL: duplicate ledger oids (211): [...]
FAIL: ledger oids not in catalog and NOT explained (44): [...]
```

`python3 proofs/lint-suite-rows.py` exited **0**:

```
data rows: 3379 (+1 comment, 1 blank)
advisories: 0
violations: 0
```

Note: `proofs/LEDGER-AUDIT-2026-07-28.md` (referenced by the checker and
README) is not present in this checkout. The baseline was reconstructed
mechanically from `canonical.rs`, the ledger TSV, the in-tree PG 18.6
`pg_proc.dat` reference, and the ledger rows themselves.

## Duplicate-oid reconciliation (211 oids)

All 211 duplicate oids occurred exactly twice (3,400 original rows =
3,189 unique oids + 211 extra copies). The duplicates arrived in eight
contiguous duplicated blocks, consistent with two appended copies of an
update block rather than targeted edits. Both orderings occurred: in
some pairs the first copy was newer (for example `3218`
`width_bucket_array`, `3261` `json_strip_nulls`, `4324`–`4387` mbconv
rows), while in other pairs the second copy was newer (for example the
`3210`–`3217` jsonb rows, `3400`-block range/multirange rows, `6192`/
`6193` `hash_record*`). Therefore line order alone was not treated as
authority.

Classification of the 211 duplicate oids:

- **4 exact duplicates** (all six TSV columns byte-identical):
  `3943`, `3944`, `4350`, `4351`. One copy retained.
- **207 conflicting duplicates** (159 status-differing; 48 same-status
  metadata-differing). All 207 were mechanically resolved by content
  evidence; **no proof status was fabricated and no row was synthesized** —
  every retained row is an original row, byte-for-byte, and the dropped
  row is preserved in
  `proofs/LEDGER-DUPLICATE-RECONCILIATION.tsv`.

Resolution rules applied (first matching rule, in this order):

| rule | count | evidence / rationale |
|---|---:|---|
| `exact-duplicate` | 4 | all six columns identical |
| `explicit-marker-A` / `explicit-marker-B` | 12 / 15 | retained row carries `[retired: ...]`, `was: ...`, `prior verdict ... RESOLVED` explicitly naming the superseded status |
| `status-superset-B` | 13 | retained status is the dropped status plus an added `+ tested(...)` / evidence clause |
| `notes-superset-A` | 84 | retained notes are a strict superset of the dropped notes (adds later campaign/test evidence, e.g. mbconv `PLUS tested(exhaustive: ...)` and `p1-lanez 2026-07-31`) |
| `strong-over-weak-A` / `strong-over-weak-B` | 5 / 74 | retained `proved(...)`/`tested(...)` verdict supersedes dropped `excluded(...)`/`candidate`/`blocked(...)`/`wall(...)`; no case exists where a later row retires a tested/proved verdict back to a wall/exclusion |
| `excluded-specific-B` | 4 | `excluded(agg-state: ...)` is the later, more specific exclusion reason replacing generic `excluded(typcache)` (oids 4299, 4300, 4388, 4401) |

No conflict required a skip/exception manifest. The checker remains
strict: any duplicate oid (exact or conflicting) fails, and the
reconciliation manifest is reviewable row-by-row at
`proofs/LEDGER-DUPLICATE-RECONCILIATION.tsv` (oid, name, original line
numbers, rule, evidence, kept and dropped statuses).

Ledger effect: 3,400 data rows → **3,189 rows / 3,189 unique oids**.
The only edit to the ledger file is deletion of the 211 dropped rows at
their original line positions (0 insertions / 211 deletions; order and
all retained bytes preserved).

Status counts before → after:

| status prefix | before | after |
|---|---:|---:|
| `proved(...)` (startswith) | 1,397 | 1,336 |
| `tested(...)` (startswith) | 466 | 466 |
| `excluded(...)` | 1,352 | 1,249 |
| `wall(...)` | 68 | 32 |
| `candidate` (incl. `candidate -> tested`) | 62 | 55 |
| `blocked(...)` | 39 | 35 |
| `divergence(...)` | 3 | 3 |
| `authored` / `partial` / `parked` | 8 / 3 / 2 | 8 / 3 / 2 |

Of the 466 `tested(...)` rows, 429 start with `tested(differential` and
37 with `tested(exhaustive`; 63 additional `proved(...)` rows also carry
a `+ tested(...)` clause in status.

## 44 unexplained extras: PG 18.3 vs 18.6 catalog drift

All 44 extras were checked against the in-tree PostgreSQL 18.6 source
catalog reference
`crates/postgres-18.6-reference/src/include/catalog/pg_proc.dat`.

Finding: the 44 oids are **exactly** the set of PG 18.6
`prolang=internal`, `prokind!='a'` catalog functions that are absent
from the PG 18.3-generated `canonical.rs` snapshot:

- PG 18.6 internal non-aggregate catalog entries: **3,102**
- PG 18.3 `canonical.rs` entries: **3,058**
- Difference: **44**, matching the ledger's 44 unexplained extras
  one-for-one (each with matching `prosrc`/`proname`, default
  `prolang=internal`, `prokind='f'`).

None are typos or bad oids; all are legitimate PG 18.6 catalog
functions (checkpointer/stat views, FDW/column privilege helpers,
advisory-lock shared variants, binary-upgrade helpers, event-trigger/
replication/origin state functions, JSON unique-strict aggregates'
transition helpers, ordered-set final function). They are tracked
explicitly as `PG186_CATALOG_EXTRAS` in
`proofs/check-ledger-completeness.py`, with a runtime self-check of the
set against the PG 18.6 `pg_proc.dat` reference (presence, `internal`,
non-aggregate, name match). This is an explicit, reviewable exception
for catalog-version drift, not a silent pass: an oid outside the three
documented classes still fails loudly.

After repair the ledger covers all 3,102 PG 18.6 internal non-aggregate
catalog functions (3,058 canonical + 44 PG 18.6 extras), plus the 87
existing legitimate extras (3 SQL/native builtins + 84 encoding
conversions) = 3,189 unique rows.

## Checker and README changes

`proofs/check-ledger-completeness.py`:

- split explained extras into `SQL_NATIVE_EXTRAS` (3),
  `ENCODING_CONVERSION_EXTRAS` (range 4302–4387, 84 in ledger),
  `PG186_CATALOG_EXTRAS` (explicit 44-oid set);
- added 6-column ledger-row validation (`MALFORMED` on bad shape/oid);
- duplicate report now classifies exact vs conflicting duplicate oids;
- added deterministic PG 18.6 reference self-check for the 44 extras;
- prints categorized extra counts and exits nonzero on any malformed
  row, duplicate, missing catalog oid, unexplained extra, or failed
  reference self-check.

`proofs/README.md`:

- headline counts corrected to 3,189 rows / 3,189 unique oids, 1,336
  `proved(...)` functions, 466 `tested(...)` rows (429 differential +
  37 exhaustive) and the 63 proved rows with `+ tested(...)` clauses;
- removed the "checker fails" baseline wording, added links to the
  repair notes and reconciliation manifest, and recorded the PG 18.3
  catalog vs PG 18.6 target drift as an open item.

## Validation after repair

- `python3 proofs/check-ledger-completeness.py` → **exit 0**:
  3,058 catalog oids all covered; 3,189 ledger rows (3,189 unique);
  131 extras beyond canonical.rs = 3 SQL/native + 84 encoding
  conversions + 44 PG 18.6 additions; 0 unexplained; 0 duplicates;
  PG 18.6 reference self-check passes.
- `python3 proofs/lint-suite-rows.py` → **exit 0**:
  3,379 SUITE rows (+1 comment, 1 blank), 0 advisories, 0 violations.
- TSV integrity: `USER_FACING_FUNCTIONS.tsv` 3,190 nonblank lines
  (header + 3,189 rows), every line 6 tab-separated columns;
  `LEDGER-DUPLICATE-RECONCILIATION.tsv` header + 211 rows, every line
  8 tab-separated columns; all retained ledger rows are byte-identical
  to rows present before repair.

## Remaining drift / open questions

1. **Catalog version drift (open):** `canonical.rs` is generated from
   PG 18.3 while the repo carries a PG 18.6 reference and the ledger
   includes the 44 PG 18.6 additions. Decide whether to regenerate
   `canonical.rs` from 18.6 (and update its generator comment) or pin
   the proof target to 18.3 and remove 18.6-only rows from the ledger.
   Until then the 44 oids are explicitly tracked in the checker.
2. **Missing referenced audit docs:** `proofs/LEDGER-AUDIT-2026-07-28.md`,
   `PROVENANCE-AUDIT.md` and `TRIAGE.md` are referenced by README/script
   but absent from this checkout; they should be restored or the
   references updated in a docs pass.
3. **Checker does not yet verify `FmgrBuiltin` registrations for all
   extras or flag unregistered catalog oids as failures** (it reports
   2,841 catalog oids with no `FmgrBuiltin` registration, triaged
   separately in ledger rows); that is existing intentional behavior,
   not changed here.
4. **Exact duplicates vs conflicting policy:** the checker currently
   fails on both; if a future conflicting duplicate is intentionally
   kept, it should go through a tracked exception manifest rather than
   loosening this check.
