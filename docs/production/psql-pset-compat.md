# psql `\pset` and output-format CLI compatibility

Status: W36 deliverable (2026-12-22), extended by W59 (2026-12-22).
This documents the `\pset` meta-command and the output-format CLI flags
implemented in the pgrust `psql` port
(`crates/bin/psql/src/{args.rs,commands.rs,print.rs,main.rs}`), what they
support versus reject, and the validation performed against official
PostgreSQL 18 `psql`.

## Motivation

Running `pg_regress` with the pgrust `psql` as the client failed on the
`boolean` test at:

```sql
\pset null '(null)'
```

because `\pset` was not implemented (`invalid command \pset`). Upstream
regression SQL uses `\pset` for `null`, `format`, `border`, `expanded`,
`tuples_only`, `csv_fieldsep`, `tableattr`, `columns`, `linestyle`,
`numericlocale`, `fieldsep`, `pager`, etc. `pg_regress` also invokes `psql`
with `-P`, `-F`, `-R`, `-z`, `-0`, and `--csv`, so those CLI options are
wired to the same `do_pset`/`PrintOptions` implementation as the meta-command.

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
| `null STRING` | Stored and rendered in all formats (including CSV); no value leaves it unchanged. |
| `format aligned\|unaligned\|csv` | Implemented; C-style prefix matching including ambiguity errors (`a` matches `aligned`/`asciidoc`). |
| `tuples_only` / `t [BOOL]` | Implemented; no value toggles. Suppresses headers, titles, footers and command tags (CSV vertical output keeps headers, matching C `print_csv_vertical`). |
| `expanded` / `x` / `vertical [on\|off\|auto]` | Implemented; no value toggles. `auto` switches aligned output to vertical when `columns` is smaller than the natural width (multi-column results); CSV treats only `on` as vertical. |
| `border N` | Implemented for aligned and expanded output: 0 (no borders, space separator), 1 (ASCII rules, default), 2 (full `+-|` box). Other values clamp to 2 like print.c. |
| `fieldsep STRING` | Implemented for unaligned output (and expanded unaligned). Clears `fieldsep_zero`. |
| `fieldsep_zero` | Implemented: NUL byte separator (C ignores any supplied value and clears the stored separator string, so `\pset` lists `fieldsep ''`). |
| `recordsep STRING` | Implemented for unaligned output; final record terminator follows C (newline unless zero mode). |
| `recordsep_zero` | Implemented: NUL byte record terminator, clearing the stored separator string like C. |
| `footer [BOOL]` | Implemented; controls the default `(N rows)` footer. |
| `columns N` | Stored/reported; used for `expanded auto` width decisions (wrapped format itself is unsupported). |
| `csv_fieldsep CHAR` | Stored/reported with C's one-byte and forbidden `"`/newline/CR validation, and used by the CSV renderer. |
| `linestyle ascii` | Accepted/stored. |
| `numericlocale [BOOL]` | Implemented: right-aligned numeric cells are grouped using `localeconv()` exactly like `print.c`'s `format_numeric_locale`/`setDecimalLocale`. Applied before rendering, including CSV, as C's `printQuery` does. |
| `pager [on\|off\|always]` | Stored/reported and toggled like C; this port has no pager, so the setting has no rendering effect (safe for scripts that say `\pset pager off`). |
| `pager_min_lines N` | Parsed with C `ParseVariableNum` base-0 rules and stored/reported. |
| `tableattr` / `T [STRING]` | Stored/reported (HTML-only; no effect on text output). |
| `title` / `C [STRING]` | Stored/reported; sets the query-result title line (no value unsets). Titles/footers are ignored by CSV like C. |
| `unicode_border_linestyle`, `unicode_column_linestyle`, `unicode_header_linestyle` | Accepted/stored/reported (`single`/`double`); only meaningful for the unsupported `unicode` line style. |
| `xheader_width full` | Accepted/stored/reported (the default full-width header line behavior). |

Information messages (`Border style is N.`, `Null display is "...".`,
`Output format is csv.`, etc.) and quiet-mode suppression match C psql; the
W36 live comparison was byte-identical for all supported options.

### CSV format (W59)

`\pset format csv` and `--csv` render through new `print.rs` CSV functions
ported from `print_csv_text`/`print_csv_vertical`/`csv_print_field`:

- Header row is printed unless `tuples_only` is on; titles and `(N rows)`
  footers are never printed; lines end in `\n` regardless of `recordsep`.
- Fields are quoted only when needed: the field contains the separator, CR,
  LF, or `"`, is exactly `\.`, or the separator is `.` or `\`. Inner `"`
  characters are doubled; CR/LF are emitted verbatim inside quotes.
- NULLs render as the `null` setting (default empty, unquoted unless quoting
  rules require it). Empty trailing fields are not padded.
- `csv_fieldsep` selects the one-byte separator.
- `expanded on` (`-x`) emits one `header<sep>value` line per cell
  (`print_csv_vertical`); `expanded auto` stays horizontal, matching C.

## Supported CLI options (W59)

All of these are parsed in argv order like startup.c, so later options can
override earlier ones (for example `--csv -P format=unaligned` ends in
unaligned output).

| CLI option | Behavior |
| --- | --- |
| `-P, --pset=VAR[=ARG]` | Shared with `\pset` via `do_pset_impl`. Splits at the first `=` only; no `=` passes no value (toggles boolean options such as `-P expanded`, and is a no-op for options without values). Runs quietly (no info lines), like C's `do_pset(..., true)`. Supports `-P VAR=ARG`, `-PVAR=ARG`, `--pset=VAR=ARG`, and `--pset VAR=ARG`; multiple `-P` options apply in order. On error prints C-shaped `psql: error: ...` diagnostic(s) plus `psql: error: could not set printing parameter "<param>"` and exits 1 before connecting. |
| `-F, --field-separator=STRING` | Sets `fieldsep` and clears `fieldsep_zero` (C `-F`). |
| `-R, --record-separator=STRING` | Sets `recordsep` and clears `recordsep_zero` (C `-R`). |
| `-z, --field-separator-zero` | Sets zero-byte field separator; later `-F` restores an explicit separator. |
| `-0, --record-separator-zero` | Sets zero-byte record separator; later `-R` restores an explicit separator. |
| `--csv` | Sets `format csv`. |
| `-w, --no-password` | Accepted as a no-op: C sets `getPassword = TRI_NO`; this port never prompts for a password, so behavior is equivalent. |

`--help`/`-?` text now lists these output-format and connection options and
the supported `\pset` formats (`aligned|csv|unaligned`).

## Explicitly unsupported (clear errors, no silent wrong output)

- `format` values other than `aligned`/`unaligned`/`csv`: `asciidoc`, `html`,
  `latex`, `latex-longtable`, `troff-ms`, `wrapped` return
  `\pset: format "<name>" is not supported by this psql port (supported formats: aligned, csv, unaligned)`.
  Unknown values return C's allowed-formats error.
- `linestyle old-ascii|unicode` returns
  `\pset: line style "<value>" is not supported by this psql port (supported: ascii)`.
- `xheader_width` values other than `full` (`column`, `page`, numeric exact
  width) return a clear unsupported error.
- Unknown options return `\pset: unknown option: <param>`; invalid
  booleans/numbers/csv separators return the corresponding C-shaped error.

## Tests

Commands run in the worktree `/Users/nx3/ws_outrepo/pgrust-wt/w59-psql-compat2`:

```bash
cargo test --locked --offline -p psql
cargo build --locked --offline -p psql
cargo xtask check test-registry
```

Result: `68 passed` unit tests + `25 passed` integration tests, 0 failed;
`cargo build --locked --offline -p psql` succeeds; test-registry guard passes.

W36 added:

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

W59 added:

- `args.rs` unit tests for `-P`/`--pset` forms, `-F`/`-R`/`-z`/`-0`,
  `--csv`, and `-w`/`--no-password`.
- `commands.rs` unit tests for `format csv`, `fieldsep_zero`/`recordsep_zero`
  clearing values like C, and `-P` first-`=` splitting / no-value toggles.
- `print.rs` unit tests for CSV header/tuples/nulls, quoting rules
  (separator/CR/LF/quote/`\.`/`.`/`\`), title/footer suppression, vertical
  CSV, and empty results.
- `tests/pset.rs` fake-wire integration tests for CLI `-P` forms/multiple
  options/toggle, `--csv` (headers, tuples-only, null, expanded, fieldsep,
  quoting of special values), `-F`/`-R`/`-z`/`-0` including override order and
  raw NUL bytes, `-w`/`--no-password`, and `\pset format csv` listing/output.
- `tests/argv.rs` tests for exact C-shaped `-P/--pset` CLI error diagnostics
  and exit code 1 (before connecting), plus acceptance of all new flags up to
  the connect-failure path.

## Live validation

### 1. W36 live `\pset` output and messages vs official PG18 psql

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
option's information message plus `\x`, `\t`, `\a`.

### 2. W36 psql fidelity gate and `pg_regress` `boolean`

Ran `crates/bin/psql/gate/run-gate.sh` against the disposable server
comparing official psql vs pgrust psql on `gate/corpus.sql`:

```text
GATE w36: IDENTICAL (stdout, stderr, exit code)
```

`pg_regress` `boolean` with pgrust psql passed (`ok 1 - boolean`,
`run-sql-regression.sh: PASS: 1 passed, 0 failed, 0 skipped`), with no diffs.

### 3. W59 side-by-side output vs official psql 18.7 on a fake PG wire server

macOS has no runnable pgrust server binary (the available Linux ELF artifact
cannot run here), so W59 validated the built pgrust `psql` against the
installed official Homebrew `psql` 18.7 using a disposable Python PG v3 fake
wire server (authentication OK, parameter status, simple-query `T`/`D`/`C`/`Z`
responses, including special fields with comma/quote/newline/NULL). Ran 21
cases: `--csv` basic/special/tuples/null/expanded/fieldsep, `\pset format csv`
listing+output, multiple `-P` forms and `-P expanded` toggle, `-F`/`-R`/`-z`/
`-0` orderings, `\pset fieldsep_zero`/`recordsep_zero` listing, `-w` and
`--no-password`, and `--csv` vs `-P format=` ordering. Result: **stdout,
stderr, and exit code byte-identical for all 21 cases.** A separate `\pset t
maybe` case differed only in the pre-existing non-interactive meta-command
error-locus prefix (`psql:file:line: error:` vs bare message), an existing
gap unrelated to W59.

Also compared CLI parsing failures locally with no server for `-P bogus`,
`--pset=format=bogus`, `-P expanded=maybe`, `-P tuples_only=maybe`,
`-P csv_fieldsep=xy`, and `-P format=a`: **stdout, stderr, and exit code 1
byte-identical** to official psql 18.7.

## Remaining psql compatibility gaps

- Output formats `asciidoc`, `html`, `latex`, `latex-longtable`, `troff-ms`,
  `wrapped` and line styles `old-ascii`, `unicode` are not rendered.
  `psql.sql` regression still needs these (plus `\g (format=...)` options,
  extended-query meta commands, etc.).
- CLI flags `-H/--html`, `-T/--table-attr`, and `-W/--password` remain
  unwired (`-H` depends on HTML output; the port never prompts so `-W` would
  need a clear policy). `-T` is trivial once `PrintOptions.tableattr` is
  wired in main.
- `xheader_width` other than `full` is not implemented; no pager is
  implemented (pager options are stored only).
- Other meta-commands remain unimplemented or deliberately unsupported:
  `\f`, `\C`, `\T`, `\H`, `\g`/`\gx` options, `\gset`, `\gexec`, `\gdesc`,
  `\copy`, `\watch`, `\if`/`\elif`/`\else`/`\endif`, `\bind` family, `\o`,
  `\qecho`, `\warn`, `\cd`, `\getenv`, `\setenv`, `\prompt`, `\!`, `\h`.
- Non-interactive error prefix/locus formatting and psqlrc handling are not
  fully aligned with C psql; existing behavior was preserved.
- Recommended next task: implement the `wrapped` format and `old-ascii`/
  `unicode` line styles (and multi-line header/wrap markers) to move the
  upstream `psql.sql` regression test forward; also wire `-T/--table-attr`
  and add HTML/`-H` if HTML output is taken on.
