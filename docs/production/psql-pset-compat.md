# psql `\pset` compatibility

Status: W36 deliverable (2026-12-22). This documents the `\pset` meta-command
implemented in the pgrust `psql` port (`crates/bin/psql/src/{commands.rs,print.rs,main.rs}`),
what it supports versus rejects, and the live validation performed against
official PostgreSQL 18 `psql` and a disposable pgrust server.

## Motivation

Running `pg_regress` with the pgrust `psql` as the client failed on the
`boolean` test at:

```sql
\pset null '(null)'
```

because `\pset` was not implemented (`invalid command \pset`). Upstream
regression SQL uses `\pset` for `null`, `format`, `border`, `expanded`,
`tuples_only`, `csv_fieldsep`, `tableattr`, `columns`, `linestyle`,
`numericlocale`, `fieldsep`, `pager`, etc.

## Supported `\pset` options

No-argument `\pset` prints the full C psql parameter list in the same order
and `%-24s %s` format as `pset_value_string` (`psql.out` lines 444-466),
including defaults for parameters whose output format is not implemented
(`unicode_*_linestyle`, `xheader_width`, `pager`). Option names are matched
exactly like C `do_pset` (lowercase plus the C aliases `t`/`tuples_only`,
`x`/`expanded`/`vertical`, `C`/`title`, `T`/`tableattr`); values use C's
case-insensitive prefix/boolean parsing (`ParseVariableBool`: `true/false`,
`yes/no`, `on/off`, `1/0` and unique prefixes; `o` is rejected for `on/off`,
`of` is accepted for `off`).

| Option | Behavior |
| --- | --- |
| `null STRING` | Stored and rendered in all formats; no value leaves it unchanged. |
| `format aligned\|unaligned` | Implemented; C-style prefix matching including ambiguity errors (`a` matches `aligned`/`asciidoc`). |
| `tuples_only` / `t [BOOL]` | Implemented; no value toggles. Suppresses headers, titles, footers and command tags. |
| `expanded` / `x` / `vertical [on\|off\|auto]` | Implemented; no value toggles. `auto` switches aligned output to vertical when `columns` is smaller than the natural width (multi-column results). |
| `border N` | Implemented for aligned and expanded output: 0 (no borders, space separator), 1 (ASCII rules, default), 2 (full `+-|` box). Other values clamp to 2 like print.c. |
| `fieldsep STRING` | Implemented for unaligned output (and expanded unaligned). Clears `fieldsep_zero`. |
| `fieldsep_zero` | Implemented: NUL byte separator (C ignores any supplied value). |
| `recordsep STRING` | Implemented for unaligned output; final record terminator follows C (newline unless zero mode). |
| `recordsep_zero` | Implemented: NUL byte record terminator. |
| `footer [BOOL]` | Implemented; controls the default `(N rows)` footer. |
| `columns N` | Stored/reported; used for `expanded auto` width decisions (wrapped format itself is unsupported). |
| `csv_fieldsep CHAR` | Stored/reported with C's one-byte and forbidden `"`/newline/CR validation. No CSV format renderer yet. |
| `linestyle ascii` | Accepted/stored. |
| `numericlocale [BOOL]` | Implemented: right-aligned numeric cells are grouped using `localeconv()` exactly like `print.c`'s `format_numeric_locale`/`setDecimalLocale`. |
| `pager [on\|off\|always]` | Stored/reported and toggled like C; this port has no pager, so the setting has no rendering effect (safe for scripts that say `\pset pager off`). |
| `pager_min_lines N` | Parsed with C `ParseVariableNum` base-0 rules and stored/reported. |
| `tableattr` / `T [STRING]` | Stored/reported (HTML-only; no effect on text output). |
| `title` / `C [STRING]` | Stored/reported; sets the query-result title line (no value unsets). |
| `unicode_border_linestyle`, `unicode_column_linestyle`, `unicode_header_linestyle` | Accepted/stored/reported (`single`/`double`); only meaningful for the unsupported `unicode` line style. |
| `xheader_width full` | Accepted/stored/reported (the default full-width header line behavior). |

Information messages (`Border style is N.`, `Null display is "...".`, etc.)
and quiet-mode suppression match C psql; the live comparison below was
byte-identical for all supported options.

## Explicitly unsupported (clear errors, no silent wrong output)

- `format` values other than `aligned`/`unaligned`: `asciidoc`, `csv`, `html`,
  `latex`, `latex-longtable`, `troff-ms`, `wrapped` return
  `\pset: format "<name>" is not supported by this psql port (supported formats: aligned, unaligned)`.
  Unknown values return C's allowed-formats error.
- `linestyle old-ascii|unicode` returns
  `\pset: line style "<value>" is not supported by this psql port (supported: ascii)`.
- `xheader_width` values other than `full` (`column`, `page`, numeric exact
  width) return a clear unsupported error.
- Unknown options return `\pset: unknown option: <param>`; invalid
  booleans/numbers/csv separators return the corresponding C-shaped error.

## Tests

Commands run in the worktree `/Users/nx3/ws_outrepo/pgrust-wt/w36-psql-pset`:

```bash
cargo test --locked --offline -p psql
cargo build --locked --offline -p psql
```

Added tests:

- `crates/bin/psql/src/commands.rs` unit tests: C boolean prefix parsing,
  `do_pset` core options/aliases/toggles, rejection of unsupported/invalid
  values, and `pset_value_string` defaults matching C's `\pset` listing.
- `crates/bin/psql/src/print.rs` unit tests: NULL display, tuples-only,
  footer off, aligned border 0/2, expanded border 0/2, unaligned
  fieldsep/recordsep and zero variants, unaligned expanded title/footers,
  numeric-locale grouping.
- `crates/bin/psql/tests/pset.rs` (registered in `tests/psql_suite.rs`):
  fake-wire-server end-to-end tests for no-arg `\pset` listing, `\pset null`,
  `tuples_only` + `format unaligned`, `expanded`, `fieldsep`/`recordsep`, and
  clear errors for unsupported/unknown options.

Result: `62 passed` unit tests + `15 passed` integration tests, 0 failed.
`cargo build --locked --offline -p psql` succeeds. `cargo xtask check
test-registry` was run after registering the new suite module.

## Live validation

### 1. `\pset` output and messages vs official PG18 psql

Started a disposable pgrust cluster with the read-only W32 debug binaries
(`/Users/nx3/ws_outrepo/pgrust-wt/w32-fix-regression-diffs/target/debug`,
fresh temp data dir, dynamic port, `/tmp` socket) and ran scripts with both
official `/Users/nx3/hb/bin/psql` and the newly built pgrust `psql` (`-X -q
-f`), covering: `\pset` listing, `null`, `format unaligned/aligned`,
`fieldsep`, `recordsep`, `tuples_only`, `expanded on/off/auto`, `border
0/1/2`, `footer off/on`, `title`, `columns`, `numericlocale on/off`,
`linestyle ascii`, unaligned expanded output, NULLs, multi-line cells/headers,
and numeric values. Result: **stdout and stderr byte-identical** for both the
quiet rendering script and a non-quiet script exercising every supported
option's information message plus `\x`, `\t`, `\a`. All servers/temp dirs were
stopped and removed.

### 2. psql fidelity gate corpus

Ran `crates/bin/psql/gate/run-gate.sh` against the same disposable server
comparing official psql vs pgrust psql on `gate/corpus.sql`:

```text
GATE w36: IDENTICAL (stdout, stderr, exit code)
```

### 3. `pg_regress` `boolean` test with pgrust psql

Created a temp `--pg-bin` directory symlinking official PG18 `pg_config` and
the built pgrust `psql`, then ran (without editing the script):

```bash
scripts/regress/run-sql-regression.sh \
  --bin-dir /Users/nx3/ws_outrepo/pgrust-wt/w32-fix-regression-diffs/target/debug \
  --pg-bin "$TMPBIN" --tests boolean --timeout 120 --work-dir "$WORK" --keep
```

Result:

```text
ok 1         - boolean                                   191 ms
1..1
# All 1 tests passed.
run-sql-regression.sh: PASS: 1 passed, 0 failed, 0 skipped (pg_regress rc=0)
```

No remaining diffs for `boolean`; the `\pset null '(null)'` compatibility
failure is fixed. Temp work/socket directories were removed after inspection.

## Remaining psql compatibility gaps

- Output formats `asciidoc`, `csv`, `html`, `latex`, `latex-longtable`,
  `troff-ms`, `wrapped` and line styles `old-ascii`, `unicode` are not
  rendered. `psql.sql` regression still needs these (plus `\g (format=...)`
  options, extended-query meta commands, etc.).
- `xheader_width` other than `full` is not implemented; no pager is
  implemented (pager options are stored only).
- `\pset` CLI options (`-P/--pset`, `-F/--field-separator`,
  `-R/--record-separator`, `--field-separator-zero`,
  `--record-separator-zero`, `--csv`, `-H/--html`, `-T/--table-attr`) are
  listed/known in `args.rs` but not wired in `main.rs`; only `-A/-t/-x` map
  onto `PrintOptions` today.
- Other meta-commands remain unimplemented or deliberately unsupported:
  `\f`, `\C`, `\T`, `\H`, `\g`/`\gx` options, `\gset`, `\gexec`, `\gdesc`,
  `\copy`, `\watch`, `\if`/`\elif`/`\else`/`\endif`, `\bind` family, `\o`,
  `\qecho`, `\warn`, `\cd`, `\getenv`, `\setenv`, `\prompt`, `\!`, `\h`.
- Non-interactive error prefix/locus formatting and psqlrc handling are not
  fully aligned with C psql; existing behavior was preserved.
- Recommended next task: implement the `wrapped` format and `old-ascii`/
  `unicode` line styles (and multi-line header/wrap markers) to move the
  upstream `psql.sql` regression test forward, then wire the remaining
  `-P/--pset` and field/record separator CLI flags.
