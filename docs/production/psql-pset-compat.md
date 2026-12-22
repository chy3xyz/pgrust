# psql `\pset` and output-format CLI compatibility

Status: W36 deliverable (2026-12-22), extended by W59 (2026-12-22), W61 (2026-12-22), and W62 (2026-12-22).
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
| `format aligned\|unaligned\|csv\|html\|wrapped` | Implemented; C-style prefix matching including ambiguity errors (`a` matches `aligned`/`asciidoc`; `h` selects `html`). `wrapped` shrinks columns using C's max/average-ratio algorithm and wraps at `columns`. `html` renders HTML tables (`print_html_text`/`print_html_vertical`). |
| `tuples_only` / `t [BOOL]` | Implemented; no value toggles. Suppresses headers, titles, footers and command tags (CSV vertical output keeps headers, matching C `print_csv_vertical`). |
| `expanded` / `x` / `vertical [on\|off\|auto]` | Implemented; no value toggles. `auto` switches aligned output to vertical when `columns` is smaller than the natural width (multi-column results); CSV treats only `on` as vertical. |
| `border N` | Implemented for aligned and expanded output: 0 (no borders, space separator), 1 (ASCII rules, default), 2 (full `+-|` box). Other values clamp to 2 like print.c. |
| `fieldsep STRING` | Implemented for unaligned output (and expanded unaligned). Clears `fieldsep_zero`. |
| `fieldsep_zero` | Implemented: NUL byte separator (C ignores any supplied value and clears the stored separator string, so `\pset` lists `fieldsep ''`). |
| `recordsep STRING` | Implemented for unaligned output; final record terminator follows C (newline unless zero mode). |
| `recordsep_zero` | Implemented: NUL byte record terminator, clearing the stored separator string like C. |
| `footer [BOOL]` | Implemented; controls the default `(N rows)` footer. |
| `columns N` | Stored/reported; target width for `format wrapped`, `expanded auto`, `xheader_width page`, and wrapped expanded output. (C's terminal `$COLUMNS`/ioctl path only applies to a tty/pager, which this port does not have.) |
| `csv_fieldsep CHAR` | Stored/reported with C's one-byte and forbidden `"`/newline/CR validation, and used by the CSV renderer. |
| `linestyle ascii\|old-ascii\|unicode` | Implemented for aligned and expanded output, including multiline-header/cell markers, wrap markers, and border 0/1/2 (`old-ascii` uses `+`/space header markers and `;`/`:` cell markers; `unicode` uses box-drawing characters, `↵` newline marks, and `…` wrap marks). |
| `numericlocale [BOOL]` | Implemented: right-aligned numeric cells are grouped using `localeconv()` exactly like `print.c`'s `format_numeric_locale`/`setDecimalLocale`. Applied before rendering, including CSV, as C's `printQuery` does. |
| `pager [on\|off\|always]` | Stored/reported and toggled like C; this port has no pager, so the setting has no rendering effect (safe for scripts that say `\pset pager off`). |
| `pager_min_lines N` | Parsed with C `ParseVariableNum` base-0 rules and stored/reported. |
| `tableattr` / `T [STRING]` | Stored/reported and applied to HTML output as raw attributes after `<table border="N"` (no value unsets; `''` prints a trailing space like C). No effect on non-HTML formats. |
| `title` / `C [STRING]` | Stored/reported; sets the query-result title line (no value unsets), rendered as an escaped `<caption>` in HTML. Titles/footers are ignored by CSV like C. |
| `unicode_border_linestyle`, `unicode_column_linestyle`, `unicode_header_linestyle` | Implemented (`single`/`double`), selecting the box-drawing joins used by `linestyle unicode` (all 8 combinations match C). |
| `xheader_width full\|column\|page\|N` | Implemented: `full` (default), `column` (record header stops above the first column), `page` (truncates record header to `columns`), or a positive/negative exact width (stored/reported as the decimal number, like C; `0`/non-numeric is rejected with C's error). |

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

### Wrapped format and expanded wrapping (W61)

`\pset format wrapped` and `-P format=wrapped` are rendered by the aligned
printer with C `print_aligned_text`/`print_aligned_vertical` wrapping logic:

- In horizontal mode, when `columns` is set and at least the header total
  width fits, overflowing width is removed one column at a time from the
  column with the largest `max_width/average_width + 0.01*max_width` ratio,
  never shrinking a column below its header width. Wrapped lines use the
  style's markers (`.` for ascii, `;` for old-ascii cell separators, `…` for
  unicode, `+`/`↵` for newline continuation) on both ends of the wrapped
  segment, matching C's `PRINT_LINE_WRAP_WRAP`/`NEWLINE` state machine.
- With `expanded on/auto`, the data column is fitted to `columns` (keeping a
  minimum width of 3 data columns or the record-header width), and wrapped
  records repeat the record header per row. `xheader_width` controls how the
  `[ RECORD N ]` header line is terminated/truncated.
- Multiline headers and cells, wide UTF-8 characters, NULL replacement,
  border 0/1/2, tuples-only, empty results, and titles follow C byte-for-byte
  in the checked matrix below. `columns 0` means no target width (no wrap).
- Titles are centered over the shrunk total width like C.

### HTML format (W62)

`\pset format html`, `-P format=html`, and `-H`/`--html` render through
`print_html_text`/`print_html_vertical` ported from `fe_utils/print.c`:

- Horizontal output opens with `<table border="N"` plus ` <tableattr>` when
  set (border is C's unsigned-short value, e.g. `3` stays `3`, `-1` becomes
  `65535`, not clamped to 2). Non-tuples-only output emits an escaped
  `<caption>` for a title, centered `<th align="center">` headers, and a
  `<p>footer<br />` block with the default `(N rows)` footer or explicit
  footers. `footer off`/tuples-only suppress the footer; tuples-only also
  suppresses caption and headers while keeping `<tr valign="top">` data rows.
- Vertical (`expanded on`) output emits `Record N` divider rows (or
  `&nbsp;` dividers in tuples-only), per-field `<th>`/`<td>` rows, no caption
  or headers when tuples-only, and only explicit footers (never the default
  `(N rows)` footer), matching C. `expanded auto` stays horizontal for HTML.
- Escaping matches `html_escaped_print` byte-for-byte: `&`, `<`, `>`, `"` and
  newline (`<br />\n`) are escaped, leading spaces become `&nbsp;` (EXPLAIN
  indentation), and all other bytes including UTF-8 and control bytes pass
  through raw. Cells whose value is empty or only spaces/tabs render as
  `&nbsp; ` (including NULL when the `null` string is empty or blank);
  headers/title/footers are escaped without that blank-cell substitution.
- `-H`/`--html`, `-P format=html`, `-A`, `--csv`, and later `-P format=...`
  follow C argv ordering; `-T`/`--table-attr`/`\pset tableattr` apply to HTML
  and are ignored by other formats.

### Line styles (W61)

The three C `printTextFormat` styles are ported as data tables:

- `ascii`: `-`/`+`/`|` borders, `+` newline marks, `.` wrap marks.
- `old-ascii`: same rules, `:` continuation divider, `;` wrap divider, blank
  divider for exhausted columns, `+` header newline left mark, and no cell
  newline/wrap marks except in expanded mode where the old-ascii spacer rules
  apply.
- `unicode`: light/double box-drawing characters selected by
  `unicode_border_linestyle`/`unicode_column_linestyle`/
  `unicode_header_linestyle`, `↵` (U+21B5) newline marks and `…` (U+2026)
  wrap marks. Both aligned and expanded rendering (including top/middle/bottom
  joins for multiple records) use the configured style.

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
| `-T, --table-attr=TEXT` | Implemented in argv order (`popt.tableattr = TEXT`), stored/reported by `\pset tableattr`, and applied to HTML output; text/CSV output is unchanged. |
| `-H, --html` | Selects the HTML output format; like C it can be overridden by a later `-P format=...`, `-A`, or `--csv` (and overrides an earlier format option). |
| `-W, --password` | Parsed and evaluated after all options so a later `-w` overrides it like C; if still active it exits 1 with `psql: error: -W/--password prompting is not supported by this psql port (set PGPASSWORD instead)`. |

`--help`/`-?` text lists these output-format and connection options
(including `-T`, `-H` and `-W`) and the supported `\pset` formats
(`aligned|csv|html|unaligned|wrapped`), line styles, and `xheader_width`
values.

## Explicitly unsupported (clear errors, no silent wrong output)

- `format` values other than `aligned`/`unaligned`/`csv`/`html`/`wrapped`:
  `asciidoc`, `latex`, `latex-longtable`, `troff-ms` return
  `\pset: format "<name>" is not supported by this psql port (supported formats: aligned, csv, html, unaligned, wrapped)`.
  Unknown values return C's allowed-formats error.
- `-W/--password` without a later `-w` returns the clear prompting-unsupported
  error above (exit 1 before connecting).
- Pager options are parsed/stored only; this port has no pager (`pager`/`pager_min_lines` have no rendering effect).
- Unknown options return `\pset: unknown option: <param>`; invalid
  booleans/numbers/csv separators/xheader widths/line styles return the
  corresponding C-shaped error.

## Tests

Commands run in the worktree `/Users/nx3/ws_outrepo/pgrust-wt/w62-psql-html`:

```bash
cargo test --locked --offline -p psql
cargo build --locked --offline -p psql
cargo xtask check test-registry
cargo fmt -p psql -- --check
```

Result: `78 passed` unit tests + `40 passed` integration tests, 0 failed;
`cargo build --locked --offline -p psql` succeeds; test-registry guard passes;
`cargo fmt -p psql -- --check` passes.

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

W61 added:

- `print.rs` unit tests: old-ascii/unicode/double-border aligned rendering,
  wrapped horizontal with `.`/`;`/`…` markers and multiline headers, wrapped
  expanded vertical with old-ascii/unicode, and `xheader_width
  column`/`page`/exact-width against outputs captured from official PG18 psql
  (UTF-8 wide chars, NULLs, right alignment, multiline headers).
- `commands.rs` unit tests for `format wrapped`, `linestyle old-ascii`/
  `unicode` (prefixes), `xheader_width column/page/N`, their `\pset` value
  strings, and validation errors for invalid line style / xheader width.
- `tests/pset.rs` fake-wire integration tests for wrapped horizontal,
  old-ascii aligned, unicode double borders, expanded wrapped old-ascii,
  unicode expanded `xheader_width column`, `\pset` listing/info of the new
  options, invalid-value errors, CLI `-P` wrapped/old-ascii, and `-T`/
  `--table-attr`/`-P tableattr` acceptance/no-effect on text output.
- `tests/argv.rs` and `args.rs` tests for `-T/--table-attr`, `-H/--html`, and
  `-W/--password` parsing, exact unsupported errors, and later-option
  overrides (`-H -P format=aligned`, `-H --csv`, `-H -A`, `-W -w`).

W62 added:

- `print.rs` unit tests: `html_escaped_print` escaping/leading spaces/tab/
  control/UTF-8 bytes; HTML horizontal tables with title/caption, `tableattr`,
  border values (including 3 and -1 unsigned-short behavior), NULL display,
  right/left alignment, escaped headers/cells/newlines/whitespace-only cells,
  UTF-8, tuples-only, `footer off`, explicit footers, empty results; HTML
  vertical records/tuples-only/explicit-footers/default-footer suppression/
  empty results and `expanded auto` staying horizontal.
- `commands.rs` unit tests updated for `format html` acceptance, `h` prefix,
  `\pset format` listing, and unsupported-format error text.
- `tests/pset.rs` fake-wire integration tests for `\pset format html` listing
  and rendering, HTML escaping of headers/cells/whitespace/newlines, title
  caption, `tableattr`, `border 0`, NULL display, tuples-only, `footer off`,
  expanded vertical and auto, CLI `-H`/`--html`/`-P format=html`, `-T`/
  `--table-attr`, format override ordering (`-H --csv`, `--csv -H`,
  `-H -P format=aligned`), and unsupported format errors.
- `tests/argv.rs` updated: `-H`/`--html`/`-P format=html` accepted before
  connecting and override ordering preserved; `-W`/`--password` still reports
  its clear unsupported error.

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

### 4. W61 side-by-side output vs official psql 18.7 on a fake PG wire server

Using the installed official Homebrew `psql` 18.7 (`/Users/nx3/hb/bin/psql`)
and the W61 built pgrust `psql` against the same disposable Python PG v3 fake
wire server (authentication OK, ParameterStatus, simple-query `T`/`D`/`C`/`Z`,
datasets covering numeric/NULL/basic rows, UTF-8 `β`/`gä`/`日本語` wide chars,
multiline headers and cells, 10-row wrapping workload, single-column, empty
result, and a compact mixed dataset), ran 1,086 scripts (`-X -q`,
`PSQL_INTERACTIVE=0`, `PGCLIENTENCODING=UTF8`, `LC_ALL=C`):

- **1,081 / 1,086 cases byte-identical on stdout, stderr, and exit code.**
- Matrix covered `format aligned|wrapped`, `linestyle ascii|old-ascii|unicode`
  (all 8 unicode border/column/header single/double combinations), border
  0/1/2, `columns` 0/10/20/40 etc., `expanded off|on|auto`, tuples-only,
  titles, NULL display, `xheader_width full|column|page|5|20|-3`, non-quiet
  `\pset` info/listing messages, and CLI `-P`/`-T`/`--table-attr`/`--csv`
  orderings.
- The 5 remaining differences are deliberate unsupported-feature policy
  cases, not rendering differences: `-P format=html`/`-H`/`--html` (official
  emits HTML; this port exits 1 with an HTML-unsupported error) and
  `-W`/`--password` (official prompts and connects; this port exits 1 with a
  prompting-unsupported error). Override cases `-H -P format=aligned`,
  `-H --csv`, `-H -A`, and `-W -w` were byte-identical.

### 5. W62 side-by-side HTML output vs official psql 18.7 on a fake PG wire server

Using the installed official Homebrew `psql` 18.7 (`/Users/nx3/hb/bin/psql`)
and the W62 built pgrust `psql` against the same disposable Python PG v3 fake
wire server (SSLRequest refusal, authentication OK, ParameterStatus, simple
query `T`/`D`/`C`/`Z`, datasets covering default rows, NULLs, multiline
headers/cells, UTF-8 `日本`/`β`, quotes/`&`/`<`/`>`, whitespace-only and
leading-space cells, tabs/control bytes, empty results and single-row
results), ran 161 scripts (`-X -q`, `PGCLIENTENCODING=UTF8`, `LC_ALL=C`):

- **153 / 161 cases byte-identical on stdout, stderr, and exit code.**
- Matrix covered `format html`/`format h`/`format HT` listing+rendering,
  border 0/1/2/3/4/-1, NULL display (including empty/blank/leading-space
  strings), tuples-only, `footer off`, titles (including empty/escaped),
  `tableattr` set/unset/empty/raw, expanded on/auto, vertical/horizontal,
  empty/single/multi-row datasets, all escaping/UTF-8/control cases, non-quiet
  `\pset` info/listing messages, CLI `-H`/`--html`/`-P format=html`/`-T`/
  `--table-attr`/`-P tableattr`, and format override orderings
  (`-H --csv`, `--csv -H`, `-H -A`, `-A -H`, `-H -P format=aligned`,
  `-P format=aligned -H`, wrapped ordering, `-H -x`, `-H -t`).
- The 8 remaining differences are deliberate unsupported-format policy cases,
  not HTML rendering differences: `asciidoc`, `latex`, `latex-longtable`, and
  `troff-ms` via both `\pset format` and `-P format=...` (official renders
  them; this port rejects with the clear supported-formats error). HTML
  validation/abbreviation cases (`format h`, `format a` ambiguity, `format
  bogus`) were byte-identical.

## Remaining psql compatibility gaps

- Output formats `asciidoc`, `latex`, `latex-longtable`, `troff-ms` are not
  rendered (`format html`/`wrapped` and all line styles are now implemented).
  `psql.sql` still needs those remaining output formats, plus `\g
  (format=...)` options, extended-query meta commands, etc.
- `-W/--password` is parsed with a clear unsupported error (interactive
  password prompting is not implemented). The `\H`/`\html`, `\T`, `\C`,
  and `\f` meta-commands are not implemented (the equivalent `\pset`
  options and `-H`/`-T` CLI flags are). No pager is implemented (pager options
  are stored only); terminal `$COLUMNS`/ioctl width detection is not
  implemented (only `\pset columns` drives widths).
- Other meta-commands remain unimplemented or deliberately unsupported:
  `\f`, `\C`, `\T`, `\H`, `\g`/`\gx` options, `\gset`, `\gexec`, `\gdesc`,
  `\copy`, `\watch`, `\if`/`\elif`/`\else`/`\endif`, `\bind` family, `\o`,
  `\qecho`, `\warn`, `\cd`, `\getenv`, `\setenv`, `\prompt`, `\!`, `\h`.
- Non-interactive error prefix/locus formatting, extra-argument warnings for
  `\pset`, and psqlrc handling are not fully aligned with C psql; existing
  behavior was preserved.
- Recommended next task: implement the remaining output formats (`asciidoc`,
  `latex`, `latex-longtable`, `troff-ms`) and wire the small `\H`/`\T`/
  `\C`/`\f` meta-commands to finish the `psql.sql` output-format section;
  after that, `\g` options and `\gset`/`\gexec`/`\copy`/`\watch`/`\if`
  family are the other large psql regression gap.
