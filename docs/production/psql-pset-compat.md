# psql `\pset` and output-format CLI compatibility

Status: W36 deliverable (2026-12-22), extended by W59 (2026-12-22), W61 (2026-12-22), W62 (2026-12-22), W65 (2026-12-22), W67 (2026-12-22), W75 (2026-12-22), W81 (2026-12-22), W88 (2026-12-22), W90 (2026-12-22), W183 (2026-12-23), and W187 (2026-12-24).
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
including defaults for parameters whose behavior is stored only (`pager`).
Option names are matched exactly like C `do_pset` (lowercase plus the C
aliases `t`/`tuples_only`, `x`/`expanded`/`vertical`, `C`/`title`,
`T`/`tableattr`); values use C's case-insensitive prefix/boolean parsing
(`ParseVariableBool`: `true/false`, `yes/no`, `on/off`, `1/0` and unique
prefixes; `o` is rejected for `on/off`, `of` is accepted for `off`).
Extra arguments after a successful command produce C's
`\<cmd>: extra argument "<arg>" ignored` warnings (implemented for `\pset`,
`\H`/`\html`, `\C`, `\T`, `\f`, `\t`, `\x`, and `\a`).

| Option | Behavior |
| --- | --- |
| `null STRING` | Stored and rendered in all formats (including CSV); no value leaves it unchanged. |
| `format aligned\|asciidoc\|csv\|html\|latex\|latex-longtable\|troff-ms\|unaligned\|wrapped` | Implemented for all C formats; C-style prefix matching including ambiguity errors (`a` matches `aligned`/`asciidoc`; `l` selects `latex`; `latex-l`/`latex-longtable` select the special longtable format; `T` selects `troff-ms`). `wrapped` shrinks columns using C's max/average-ratio algorithm and wraps at `columns`. `html`, `asciidoc`, `latex`, `latex-longtable`, and `troff-ms` render the C formats described below. |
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
| `tableattr` / `T [STRING]` | Stored/reported and applied to HTML output as raw attributes after `<table border="N"`; also supplies `p{<width>\textwidth}` column widths for left-aligned `latex-longtable` columns (no value unsets; `''` is an empty string distinct from unset and prints a trailing space in HTML like C). Ignored by other formats. Also set by `\T`. |
| `title` / `C [STRING]` | Stored/reported; sets the query-result title line (no value unsets), rendered per format: centered/raw in aligned/asciidoc/troff, escaped `<caption>` in HTML, LaTeX `\begin{center}`/longtable captions. Titles/footers are ignored by CSV like C. Also set by `\C`. |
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

### Asciidoc, LaTeX, longtable, and troff-ms formats (W65)

`\pset format asciidoc`, `latex`, `latex-longtable`, and `troff-ms` (or
`-P format=...`) render via ports of the corresponding `print.c` functions
for both horizontal and expanded (`\x`) tables:

- **asciidoc** (`print_asciidoc_text`/`print_asciidoc_vertical`): leading
  blank line, `.title` line (raw title), `[options="header",cols="..."]`
  table header with right columns `>l` and others `<l`, border 0/1/2 frame
  options (`frame="none",grid="none"` / `frame="none"` / `frame="all",grid="all"`;
  other border values omit the frame suffix like C), `|====` markers, `^l|`
  headers and `|` cells, escaping `|` as `\|`, whitespace-only cells leave
  C's protected spaces, default/explicit footers in a `....` literal block
  for horizontal output. Expanded output emits `2+^|Record N` (or `2+|` in
  tuples-only), `<l|header <l|` / `>l|` rows, explicit footers only, and
  ignores expanded-auto.
- **latex** (`print_latex_text`/`print_latex_vertical`): optional escaped
  `\begin{center}` title, `\begin{tabular}{...}` with alignments and border
  pipes, escaped `\textit{...}` headers, `\\` row endings, border 2 bottom
  `\hline` and border 3 per-row `\hline`, escaped default/explicit footers
  after `\end{tabular}\n\n\noindent `; escaping matches
  `latex_escaped_print` (`# $ % & < > \ ^ _ { | } ~` and newline -> `\\`).
  Expanded output uses two columns (`c|l` / `|c|l|` / `cl`) with
  `\textit{Record N}` header rows and explicit footers only.
- **latex-longtable** (`print_latex_longtable_text`, expanded delegates to
  latex vertical): `\begin{longtable}{...}`, `\small\textbf{\textit{...}}`
  first/secondary heads, `\toprule`/`\midrule`/`\bottomrule`,
  `\caption[...]` continued/final captions when a title is set, border 3
  per-row ` \hline`, `\raggedright{...}` cells with `\n&\n` separators and
  ` \tabularnewline`. `tableattr` tokens split on spaces/tabs/newlines become
  `p{<token>\textwidth}` for left-aligned columns (repeating the last
  token; right-aligned columns stay `r`). Longtable prints no footers.
- **troff-ms** (`print_troff_ms_text`/`print_troff_ms_vertical`): `.LP`/`.TS`
  table preamble with `center;` or `center box;`, alignment specs joined by
  ` | `, `\fI`/`\fP` italic headers followed by `_`, tab-separated escaped
  cells (escaping `\` as `\(rs`), `.TE`/`.DS L` footer block, title in
  `.DS C ... .DE`; expanded output emits `c s.`/`.T&`/`c l.` or `c | l.`
  layout switches and `\fIRecord N\fP`, tuples-only adds `c l;` and prints
  explicit footers only.

Titles/footers/tableattr are output where C outputs them; `tuples_only`
suppresses headers/titles/default footers per format, `expanded auto` stays
horizontal for these non-aligned formats (C only checks `expanded == 1`), and
`null` replacement is applied before escaping/blank checks. Border values
follow C's `unsigned short` conversion and per-format clamping.

### Meta-commands `\H`/`\html`, `\C`, `\T`, `\f` (W65)

- `\H` / `\html` toggles HTML output: switches to `format html` unless
  already HTML, in which case switches to `aligned`; prints
  `Output format is html.` / `Output format is aligned.` unless quiet.
- `\C [STRING]` sets the query-result title (`\pset title`), or unsets it
  when no argument is given; prints `Title is "..."`/`Title is unset.` unless
  quiet. Its argument is scanned with C's trailing-unquoted-semicolon stripping
  (so `\C foo;` sets `foo`, while `\C 'foo;'` keeps the semicolon).
- `\T [STRING]` sets HTML/table attributes (`\pset tableattr`) or unsets
  them with no argument; prints `Table attributes are "..."` /
  `Table attributes unset.` unless quiet.
- `\f [STRING]` sets the unaligned field separator (`\pset fieldsep`,
  clearing `fieldsep_zero`); with no argument it reports the current separator
  (`Field separator is "|".` / `Field separator is zero byte.`) like C.
- Script meta-commands run after CLI flags, so later `\pset`/`\H`/`\C`/
  `\T`/`\f` override `-H`/`-P`/`-T`/`-F` and each other in input order.
  Invalid values and extra arguments follow C diagnostics.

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
| `-P, --pset=VAR[=ARG]` | Shared with `\pset` via `do_pset_impl`, including all output formats. Splits at the first `=` only; no `=` passes no value (toggles boolean options such as `-P expanded`, and is a no-op for options without values). Runs quietly (no info lines), like C's `do_pset(..., true)`. Supports `-P VAR=ARG`, `-PVAR=ARG`, `--pset=VAR=ARG`, and `--pset VAR=ARG`; multiple `-P` options apply in order. On error prints C-shaped `psql: error: ...` diagnostic(s) plus `psql: error: could not set printing parameter "<param>"` and exits 1 before connecting. |
| `-F, --field-separator=STRING` | Sets `fieldsep` and clears `fieldsep_zero` (C `-F`). |
| `-R, --record-separator=STRING` | Sets `recordsep` and clears `recordsep_zero` (C `-R`). |
| `-z, --field-separator-zero` | Sets zero-byte field separator; later `-F` restores an explicit separator. |
| `-0, --record-separator-zero` | Sets zero-byte record separator; later `-R` restores an explicit separator. |
| `--csv` | Sets `format csv`. |
| `-w, --no-password` | Sets `getPassword = TRI_NO`: never prompt for a DB password (server password requests fail with `fe_sendauth: no password supplied`); a later `-W` overrides it in argv order like C. |
| `-T, --table-attr=TEXT` | Implemented in argv order (`popt.tableattr = TEXT`), stored/reported by `\pset tableattr`, applied to HTML output and `latex-longtable` column widths; other formats ignore it. |
| `-H, --html` | Selects the HTML output format; like C it can be overridden by a later `-P format=...`, `-A`, or `--csv` (and overrides an earlier format option). Script `\H`/`\html` toggles after argv parsing. |
| `-W, --password` | Sets `getPassword = TRI_YES`: prompts `Password: ` (echo off on a tty, line from stdin otherwise) before connecting and uses that password for the connection; evaluated in argv order so a later `-w` overrides it like C. |

`--help`/`-?` text lists these output-format and connection options
(including `-T`, `-H` and `-W`) and the supported `\pset` formats
(`aligned|asciidoc|csv|html|latex|latex-longtable|troff-ms|unaligned|wrapped`),
line styles, and `xheader_width` values.

## Explicitly unsupported (clear errors, no silent wrong output)

- Pager options are parsed/stored only; this port has no pager (`pager`/`pager_min_lines` have no rendering effect).
- Unknown options return `\pset: unknown option: <param>`; invalid
  format/booleans/numbers/csv separators/xheader widths/line styles return
  the corresponding C-shaped error. `latex-longtable` is the intentional
  special case after `latex` so `l` resolves to `latex` and `latex-*` to
  `latex-longtable`, matching C.

### Query buffer `\g` family, `\if` conditionals, output and OS commands (W67)

`mainloop.c` query-buffer transfer (`previous_buf`, reset after `\g`),
`fe_utils/conditional.c` conditional stack + query-buffer snapshots, and the
selected `command.c` handlers are ported:

- **`\g` / `\gx`** (`cmd_g`, `exec_command_g`/`process_command_g_options`):
  executes the current query buffer, or the previous query when the buffer
  is empty (`copy_previous_query`). `\gx` forces `expanded=on` for that one
  query. Parenthesized pset options `(name[=value] ...)` are parsed in
  `OT_NORMAL` token order (including quoted values, multiple tokens, missing
  `)` error `\g: missing right parenthesis`), applied quietly, and restored
  after the query; an invalid option restores all settings, reports C's
  diagnostics, and leaves the query buffer intact for later execution.
  Optional `FILE` / `|pipe` output (with `OT_FILEPIPE` whole-line pipes, `~`
  expansion, and `\g: extra argument ... ignored` warnings) redirects result
  tuples for that query only. `\g`/`\gx` share the normal query result
  renderer, including command statuses and timing.
- **`\gset [PREFIX]`** (`exec_command_gset`, `StoreQueryTuple`): stores the
  single row of the last `TUPLES_OK` result into `PREFIX<column>` variables;
  NULL unsets the variable; special variables with hooks (the `startup.c`
  list: `AUTOCOMMIT`, `ON_ERROR_STOP`, `PROMPT1-3`, etc.) warn and are
  skipped; invalid variable names and `no rows`/`more than one row` errors
  match C's text.
- **`\gexec`** (`exec_command_gexec`, `ExecQueryTuples`): executes each
  non-NULL field of the last result as a SQL query (with `-a` echoing), keeps
  going after errors unless `ON_ERROR_STOP` is set, and honors
  `ON_ERROR_STOP` (abandons remaining fields, exit 3 at top level).
- **`\gdesc`** (`exec_command_gdesc`, `DescribeQuery`): sends extended-protocol
  `Parse("") + Sync` and `Describe('S', "") + Sync` (`proto.rs`
  `prepare_and_describe`), builds C's `SELECT name AS "Column", ... FROM
  (VALUES (...))` query using `PQescapeLiteral` quoting/backslash escaping,
  prints the result table through the normal renderer, or
  `The command has no result, or the result has no columns.` when the
  statement has no result columns. Parse/describe errors print like
  `PQerrorMessage`.
- **`\if EXPR` / `\elif` / `\else` / `\endif`** (`exec_command_if` family,
  `conditional_stack_*`): gathers all expression tokens joined by spaces and
  evaluates with `ParseVariableBool` (`\if expression` / `\elif expression`
  diagnostics); maintains the five C branch states, saves/restores query
  buffer + lexer quote/paren state at branch boundaries (inactive SQL/meta
  commands and `:var` expansion are suppressed), handles nesting, unmatched
  branch/block errors, `cannot occur after \else`, and EOF
  `reached EOF without finding closing \endif(s)`.
- **`\o [FILE]`** (`exec_command_out`, `setQFout`/`openQueryOutputFile`):
  redirects query results, command statuses, notifications, `COPY TO`
  output, and `\qecho` to a file or `|shell` pipe; no argument resets to
  stdout; open failures keep the previous stream and print
  `<file>: <strerror>`; closing a pipe updates `SHELL_ERROR` /
  `SHELL_EXIT_CODE`. `\o` filenames use `OT_FILEPIPE` (whole-line pipes,
  trailing unquoted semicolon/space stripping like C).
- **`\qecho` / `\warn` / `\echo`** (`exec_command_echo`): shared option
  scanner with quote tracking so only a first *unquoted* `-n` suppresses the
  newline; `\qecho` writes to the `\o` stream, `\warn` to stderr.
- **`\cd [DIR]`**, **`\getenv PSQLVAR ENVVAR`**, **`\setenv NAME [VALUE]`**:
  implement C's chdir/home lookup, environment read/write/unset, missing
  argument / `=` name diagnostics, extra-argument warnings, and variable name
  validation.
- **`\! [COMMAND]`**: runs `/bin/sh -c COMMAND` (or `$SHELL` with no
  command), inherits stdio, sets `SHELL_ERROR`/`SHELL_EXIT_CODE`, and reports
  `\!: failed` on spawn failure.
- **Lexer/parser support:** `ScanState` now tracks `previous_buf`,
  snapshots/restores query+lexer state for conditionals, and slash option
  scanning supports `OT_FILEPIPE` whole-line options and quote flags; `\o`
  joins `\C`/`\t`/`\x` in trailing-unquoted-semicolon stripping.

### Client-side `\copy`, bounded `\watch`, `\prompt`, `\h`, result variables, `-o` (W75)

W75 ports `copy.c`'s client-side COPY, `command.c`'s watch/prompt/help
handlers, 18.x result variables, and CLI `-o/--output`:

- **`\copy`** (`parse_slash_copy`/`do_copy` plus `CopyTok` strtokx-style
  tokenizer): supports `table [(columns)]` (including quoted/schema-qualified
  names), `(query)`, `BINARY` prefix, `FROM`/`TO`, local files (single-quoted,
  `~` expansion, lexical canonicalization), `STDIN`/`STDOUT` (current command
  source / `queryFout`, so inline `\.` data and `\o` interact like C),
  `PSTDIN`/`PSTDOUT` (process stdin/stdout), and `PROGRAM 'command'` (popen-like
  `/bin/sh -c`, shell variables set on close). Trailing SQL options are sent
  literally after `FROM STDIN` / `TO STDOUT`, and the generated `COPY  ...`
  query text reproduces C's spacing. COPY framing uses `CopyInResponse`/
  `CopyOutResponse` (text mode line/chunk streaming; file/program streams read
  raw chunks), suppresses COPY OUT status only when the data sink equals
  `queryFout` (so `\copy t to file`/`pstdout` under `\o` prints `COPY N` like
  C, while `\copy t to stdout` suppresses it), drains inline data if the
  server rejects the COPY before COPY_IN, and reports C's parse/open/directory/
  program errors (including `child process exited with exit code N`). Result
  variables for COPY follow C, including suppressed COPY OUT leaving
  `ROW_COUNT=0`.
- **`\watch`** (`exec_command_watch`/`do_watch`): accepts unlabeled seconds or
  `i=`/`interval=`, `c=`/`count=`, `m=`/`min_rows=` (case-sensitive prefixes
  like C), rejects duplicate/bad/negative/zero values with C's exact
  diagnostics, defaults to `WATCH_INTERVAL` (initialized to `2`, range-checked
  on `\set` and restored to `2` on `\unset`), recalls `previous_buf` when the
  query buffer is empty, resets the query buffer as though for `\r` on both
  success and error, prepends C's localtime `%c` timestamp title
  (`[user_title\t]<timebuf> (every %gs)\n` with C `%g` formatting), executes
  the query repeatedly with per-iteration output/errors/timing, stops on
  `c=` count, `m=` fewer rows (after printing that result), or query error,
  and prints do_watch's trailing newline to stdout. `\watch` queries do not
  update `ERROR`/`SQLSTATE`/`ROW_COUNT` (matching C's `is_watch` guard).
- **`\prompt`** (`exec_command_prompt`/`simple_prompt_extended`): parses
  `[TEXT] NAME` with C option semantics, errors `\prompt: missing required
  argument` / `could not read value for variable` / invalid variable names,
  warns on extra arguments, and implements both input modes: with
  `pset.inputfile` non-NULL (`-f file`, `-f -`, `\i`) the prompt text goes to
  stdout and the value is read from process stdin (through the InputStack's
  buffered stdin when shared); otherwise it tries `/dev/tty` and falls back to
  prompt-on-stderr + stdin (empty string on EOF), matching C's piped-stdin
  behavior.
- **`\h` / `\help`**: full SQL help corpus captured from PG 18 psql (185
  command entries in `src/sql_help.txt`, available-help listing in
  `src/help_topics.txt`). No-arg lists `Available help:`; topics use C's
  three-pass exact/prefix/first-two-words/first-word matching, multi-block
  output, exact-match stop, and `No help available for "..."` message;
  `OT_WHOLE_LINE` strips trailing whitespace/semicolons.
- **Result variables**: `SetResultVariables` is applied on query result
  outcomes in order (`ERROR`, `SQLSTATE`, `ROW_COUNT`, sticky
  `LAST_ERROR_SQLSTATE`/`LAST_ERROR_MESSAGE`), initialized at startup
  (`LAST_ERROR_*=00000/empty`); `PrintQueryStatus` updates `LASTOID` via
  `PQoidValue` (INSERT oid field), while `ROW_COUNT` uses `PQcmdTuples`
  (`INSERT oid count`, `SELECT/UPDATE/DELETE/MERGE/FETCH/MOVE/COPY count`).
  Suppressed COPY OUT results set `ROW_COUNT=0`; `\gdesc` updates variables on
  prepare/describe errors, no-column results, and its VALUES query; multi-result
  last-outcome-wins and sticky last-error behavior follows C.
- **CLI `-o/--output`**: opened during argv parsing before connecting (like
  `startup.c setQFout`), supports files, `|pipe`, empty argument = stdout,
  multiple `-o` order, and exact `psql: error: <path>: <strerror>` exit 1
  diagnostics; later script `\o` overrides it and closing a replaced pipe
  updates shell status. `--help` lists `-o, --output=FILENAME`.

### Extended-query and pipeline meta-commands (W81)

`command.c`'s extended-query / pipeline family is ported on top of a
pipeline-aware `proto.rs`:

- **`\bind [PARAM]...`** (`exec_command_bind`): clears prior extended state,
  stores every `OT_NORMAL` argument as a text bind parameter (no arguments =
  zero parameters; quoted empty string is an empty-string parameter; single
  quotes/escapes, kept double quotes, variable interpolation, and trailing
  unquoted-semicolon/whitespace scanning follow the same scanner as
  `\echo`/`\bind_named`), sets `send_mode = EXTENDED_QUERY_PARAMS`, and leaves
  the query buffer intact. Makes no wire traffic by itself.
- **`\bind_named STMT_NAME [PARAM]...`** (`exec_command_bind_named`): clears
  extended state first; missing `STMT_NAME` reports
  `\bind_named: missing required argument` and leaves no send mode;
  otherwise stores the statement name/parameters and selects
  `EXTENDED_QUERY_PREPARED`. Multiple `\bind`/`\bind_named` calls on a line
  follow C's last-one-wins rule; a following `\g` runs the latest state once.
- **`\parse STMT_NAME`** (`exec_command_parse`): clears extended state,
  requires a name (`\parse: missing required argument`), and sends
  `Parse(stmt, query, 0 types)` plus `Sync` outside pipeline mode or just
  `Parse` in pipeline mode (incrementing `piped_commands`). The query text is
  the current query buffer/previous-query fallback used by every
  `PSQL_CMD_SEND` command; extra arguments emit C's warning.
- **`\close_prepared STMT_NAME`** (`exec_command_close_prepared`): sends
  `Close('S', stmt)` plus `Sync` outside pipeline mode or just `Close` in
  pipeline mode. Missing names report `\close_prepared: missing required
  argument`; nonexistent statements surface the server's
  `prepared statement "..." does not exist` ErrorResponse.
- **Pipeline commands** (`\startpipeline`, `\sendpipeline`, `\syncpipeline`,
  `\endpipeline`, `\flush`, `\flushrequest`, `\getresults [NUM_RES]`):
  - `\startpipeline` (`PQenterPipelineMode`) sends nothing, enters pipeline
    mode idempotently, and sets `PIPELINE_*` variables.
  - `\sendpipeline` requires an active pipeline and a preceding `\bind` /
    `\bind_named` (`\sendpipeline not allowed outside of pipeline mode`,
    `\sendpipeline must be used after \bind or \bind_named`), then sends the
    extended query (`Parse` only for `\bind`, `Bind` only for
    `\bind_named`; both add `Describe('P', "")` + `Execute("", 0)`) without
    `Sync` and consumes/resets the query buffer.
  - `\syncpipeline` sends `Sync` without leaving pipeline mode and makes
    queued commands available to `\getresults` (`piped_syncs++`,
    `available_results += piped_commands`).
  - `\endpipeline` sends `Sync`, makes all remaining commands available,
    reads every result through the next sync point, prints results/errors,
    drains any remaining syncs, exits pipeline mode, and resets counters.
  - `\flush` calls the flush path (the transport writes directly; no
    protocol bytes are sent); `\flushrequest` sends protocol `Flush` (`'H'`)
    and makes queued command results available without a sync point.
  - `\getresults [NUM_RES]` caps requested results to known available
    command results plus syncs, reads exactly that many results (zero/absent
    means all; negative reports `\getresults: invalid number of requested
    results` and cleans extended state), prints
    `No pending results to get` when nothing is available, and honors
    `PIPELINE_COMMAND_COUNT` / `PIPELINE_SYNC_COUNT` /
    `PIPELINE_RESULT_COUNT` at every step. `\getresults` counts sync results
    as one result each.
- **Wire shapes** match `PQsendPrepare` / `PQsendClosePrepared` /
  `PQsendQueryParams` / `PQsendQueryPrepared` / `PQsendPipelineSync` /
  `PQsendFlushRequest`: Parse always declares zero parameter types when
  libpq passes `paramTypes = NULL`; Bind carries text parameters (length +
  bytes; empty strings are length 0), zero parameter-format codes, one
  text result-format code; Describe uses portal `'P'`/`""`; Execute uses
  portal `"", maxrows 0`; outside pipeline every request appends `Sync`,
  inside pipeline none do except `\syncpipeline`/`\endpipeline`; `\flushrequest`
  sends `Flush` even outside pipeline.
- **Pipeline result/state machine** (`proto.rs`): models libpq's
  `cmd_queue`/`asyncStatus` for pipeline results (per-command result, the
  NULL separator between commands, no NULL after a `PGRES_PIPELINE_SYNC`,
  `PGRES_PIPELINE_ABORTED` synthesis for commands queued after an error until
  the next `Sync`, sync restoring pipeline `On`, and error accumulation for
  synchronous calls in pipeline mode). `\gdesc` in pipeline mode reports
  `synchronous command execution functions are not allowed in pipeline mode`,
  repeating the accumulated `PQerrorMessage` lines while the command queue
  is non-empty (cleared when the queue drains), matching C's
  `PQprepare`/`PQdescribePrepared` guard. `\g`/`\gx` report
  `\g not allowed in pipeline mode` / `\gx not allowed in pipeline mode`,
  `\gset`/`\gexec`/`\watch` report their corresponding
  `not allowed in pipeline mode` messages, and each cleans extended state.
  `\watch` also resets the query buffer like its C error path.
- **Rendering/status**: `Parse`/`Close` completions produce
  `PGRES_COMMAND_OK` with an empty command tag; `PrintQueryStatus` still
  prints that status line when not quiet (including under `tuples_only`, so
  `
` per completion), and command tags print under `-t` for normal
  commands too, matching C. Result variables (`ERROR`, `SQLSTATE`,
  `ROW_COUNT`, sticky `LAST_ERROR_*`) update from the last result of a
  `\getresults`/`\endpipeline` batch, with `success` reset after each sync
  point and `Pipeline aborted, command did not run` printed for synthesized
  aborted results. Pipeline COPY responses follow C's
  `COPY in a pipeline is not supported, aborting connection` exit 2 policy.
- **Quirks preserved**: `ExecQueryAndProcessResults`'s `success = PQflush(...)`
  treats `PQflush`'s 0 (success) return as false, so `\flush` takes the error
  path, reports any accumulated connection error text, and marks the command
  failed (visible with `ON_ERROR_STOP`); `\flushrequest`/`\syncpipeline`/
  `\endpipeline` outside pipeline mode report `cannot send pipeline when not
  in pipeline mode`; extra arguments are warned for `\parse`,
  `\close_prepared`, `\gdesc`, `\startpipeline`, `\syncpipeline`,
  `\endpipeline`, `\flush`, `\flushrequest`, `\getresults` (beyond one) and
  `\sendpipeline`, while `\bind`/`\bind_named` consume all arguments as
  parameters. `PIPELINE_*` variables are initialized to `0` at startup.

### Small meta-commands and compatibility details (W88)

W88 ports the remaining small `command.c` meta-commands needed for upstream
`psql.sql` scripts, plus their supporting state:

- **`\r` / `\reset`** (`exec_command_reset`): clears the current query
  buffer and lexer quote/paren state (`psql_scan_reset`), preserves
  `previous_buf`, prints `Query buffer reset (cleared).` unless quiet, and
  warns on extra arguments. Inline `SELECT ... \r` discards the partial query
  like C.
- **`\p` / `\print`** (`exec_command_print`): prints the query buffer if
  non-empty, else the previous query if non-empty, else
  `Query buffer is empty.` unless quiet; follows the same `\g` buffer
  selection without consuming it and warns on extra arguments.
- **`\w` / `\write FILE|pipe`** (`exec_command_write`): writes the `\g`
  query text plus a newline to a canonicalized file (`~` expansion) or a
  `|shell` pipe (`OT_FILEPIPE` whole-line arguments; an empty buffer creates
  an empty file), reports `<file>: <strerror>` / pipe failure via
  `wait_result_to_str`, updates `SHELL_ERROR`/`SHELL_EXIT_CODE`, sets
  `last_error` on failure, and warns on extra arguments after success.
- **`\s [FILE]`** (`exec_command_s` / `printHistory`): noninteractive scripts
  match C's readline-disabled behavior (no-arg prints a newline, file form
  fails silently without creating a file, `ON_ERROR_STOP` exits 3); in
  interactive mode writes the line-editor history to stdout or a file with
  `Wrote history to file "...".` and C's file-open error text.
- **`\encoding [ENCODING]`** (`exec_command_encoding` /
  `PQsetClientEncoding`): no argument prints the synchronized client encoding
  (`ENCODING` variable initialized from the startup `client_encoding`
  ParameterStatus / `\c` reconnects); setting sends exactly
  `set client_encoding to '<enc>'` (no result rendering), updates
  `ENCODING` from the server ParameterStatus, leaves state unchanged with
  `<enc>: invalid encoding name or conversion procedure not found` on error,
  and warns on extra arguments.
- **`\errverbose`** (`exec_command_errverbose` /
  `PQresultVerboseErrorMessage`): saves the last error result fields
  (including schema/table/column/datatype/constraint/source location fields
  added to `ErrorFields`) across user/backdoor/describe/extended queries and
  prints the `PQERRORS_VERBOSE` + `PQSHOW_CONTEXT_ALWAYS` message (`ERROR:  `
  + SQLSTATE, LINE/caret, DETAIL/HINT/QUERY/CONTEXT, SCHEMA/TABLE/COLUMN/
  DATATYPE/CONSTRAINT NAME, LOCATION), or
  `There is no previous error.` when none was saved.
- **`\copyright`** (`exec_command_copyright` / `print_copyright`): emits the
  exact PG18 copyright banner (including the trailing blank line) and keeps
  printing under `-q`; extra arguments warn.
- **`\restrict RESTRICT_KEY` / `\unrestrict RESTRICT_KEY`**
  (`exec_command_restrict` / `exec_command_unrestrict`): enters restricted
  mode before option/variable scanning (only `\unrestrict` is permitted;
  everything else reports `backslash commands are restricted; only
  \unrestrict is allowed`), reports missing argument / not restricted /
  `\unrestrict: wrong key`, strips `\unrestrict`'s whole-line trailing
  whitespace/semicolons, and matches C's warning/error behavior in inactive
  `\if` branches.
- **`\ir` / `\include_relative`** (`exec_command_include` /
  `process_file(use_relative_path)`): resolves relative paths against the
  currently executing script's directory (including nested includes;
  `<stdin>`/plain stdin fall back to cwd), while `\i`/`\include` now also
  expand `~` and strip trailing unquoted semicolons; missing arguments use
  `\<cmd>: missing required argument` and extra arguments warn after success.
- **`\sf`, `\sf+`, `\sv`, `\sv+`** (`exec_command_sf_sv` plus
  `lookup_object_oid` / `get_create_object_cmd`): exact C lookup SQL
  (`SELECT '<desc>'::pg_catalog.regproc|regprocedure|regclass::pg_catalog.oid`
  with `appendStringLiteralConn` quote/backslash escaping), function
  definitions via `pg_get_functiondef(oid)`, view reconstruction via the PG>=9.4
  `pg_class`/`pg_namespace` query with `CREATE OR REPLACE VIEW`,
  `fmtId` identifier quoting (including the PG18 non-unreserved keyword list
  captured in `src/pg_keywords.txt`), `appendReloptionsArray` output
  (`WITH (...)`, keyword quoting like `'true'`), check-option suffix,
  semicolon stripping, `+` line numbering (`print_with_linenumbers` with
  function header suppression), minimal error messages, and `\o` redirection.
- **`\lx` / `\listx` / `\lx+` / `\listx+` / `\l+x` / `\list+x`**
  (`exec_command_list`): force expanded output for the call and restore the
  previous `expanded` setting afterwards.
- **Clear unsupported errors**: `\e`/`\edit`, `\ef`, `\ev` (external editor
  subsystem), `\password` (interactive password prompt), and the
  `describe.c` privilege family `\z`/`\zS`/`\zx` (plus existing
  `crosstabview`/`lo_*`) report
  `\<cmd>: not supported by this psql port yet` and set `last_error`
  instead of `invalid command`. (W90 implements `\z`/`\zS`/`\zx` and the
  describe command families below; the remaining W90 unsupported describe
  commands keep clear errors.)

### Describe command families, `\z`/`\dp`, and `ECHO_HIDDEN` (W90)

W90 ports the next `describe.c` command families with C-exact SQL text
(queries byte-compared against official PG18.7 psql), titles, headers,
alignments, footers, not-found diagnostics, quiet-mode behavior, extra-argument
warnings, and `ECHO_HIDDEN` output:

- **Implemented describe commands**: `\l`/`\l+` (version-gated locale/ACL
  columns, exact `listAllDbs` query), `\dn`/`\dn+`/`\dnS` (verbose ACL
  column, pattern-triggered `pg_publication_namespace` footers on PG>=15),
  `\dt`/`\dv`/`\dm`/`\ds`/`\di`/`\dE` and multi-kind suffixes with `+`
  (verbose `Persistence`/`Access method`/`Size`/`Description`),
  `S` (system schemas/TOAST/legacy `s`), `x` (per-command expanded output),
  and all `listTables` titles/not-found wording, `\dp`/`\z`/`\zS`/`\zx`/
  `\zSx`/`\zxS` (`permissionsList`, version-gated `Policies` column),
  `\ddp`, `\du`/`\dg` (`describeRoles`, attribute lines, connection counts,
  password-valid-until, `+` descriptions), `\dx`/`\dx+` (`listExtensions`
  and per-extension `pg_describe_object` listings), `\dy`/`\dy+`,
  `\dL`/`\dLS`/`\dL+`, `\dD`, `\dC`, `\dO`, `\dc`, `\dconfig`,
  `\dA`, `\db`, `\da`, `\dT`, `\dX`, `\dF`/`\dFp`/`\dFd`/`\dFt`
  (including verbose dictionaries/templates), `\dew`/`\des`/`\deu`/`\det`,
  `\dRp`/`\dRp+` (publication table/schema footers), `\dRs`,
  `\drds`, `\drg`, and `\dP`/`\dPt`/`\dPi`/`\dPn`/`\dP+`/`\dPx`.
  `\df` (function type options `a/n/p/t/w/S/x/+` and argument type
  patterns) and `\do` (operator patterns with `force_escape`, one/two
  argument patterns, `-` placeholder) match C's SQL generation and validation.
- **`\d` relation details** (`describeTableDetails`/`describeOneTableDetails`
  ported for the PG12+ PG18 catalog shape): exact general-info query, columns
  metadata query (collation/nullable/default/identity/generated/index key/def/
  FDW options/verbose storage/compression/stats target/description), sequence
  branch (`pg_sequence`, owned-by/identity footer, unlogged title), index
  branch and footer (unique/nulls-not-distinct/primary/predicate/clustered/
  invalid/deferrable/replica identity/tablespace), table footers (partition
  parent/key/constraint, TOAST owning table, indexes, check constraints,
  foreign keys including partition ancestors, referenced-by, RLS policies,
  extended statistics, rules, publications, not-null constraints, view
  definition/rules, triggers by category with inherited parent, inherits,
  child tables/partitions, typed tables, replica identity, OIDs, tablespaces,
  access method, relation options), and title variants (unlogged/partitioned/
  foreign/materialized/TOAST/composite/index/sequence).
- **Pattern processing**: `processSQLNamePattern`/`patternToSQLRegex` ported
  from `fe_utils/string_utils.c` including quote handling/doubled quotes,
  unquoted lowercasing, `*`/`?` wildcards, `$` and `[]` escaping,
  `quoted`/`force_escape` regex escaping, `^(.*)$` optimization, alt-name
  clauses, visibility rules, per-command `maxparts`, and C's
  `improper qualified name (too many dotted names)` /
  `cross-database references are not implemented` validation errors.
  Unterminated single/double quotes emit `unterminated quoted string` and drop
  the option like `psqlscanslash.l`.
- **`ECHO_HIDDEN` and output/stream fidelity**: `\set ECHO_HIDDEN on|off|noexec`
  (and CLI `-E`/`--echo-hidden`) prints `/******** QUERY *********/` blocks to
  stdout before catalog execution; `noexec` skips execution and marks the
  command failed (honoring `ON_ERROR_STOP`), and invalid values produce C's
  `unrecognized value ... Available values are: on, off, noexec.` error.
  Catalog results and `\d` detail tables now honor `\o` redirection and
  numeric locale; empty explicit footer lists no longer emit extra vertical/
  HTML blank footers (fixes expanded/HTML output for `\du`, `\d`, etc.).
  `psql_scan_slash_command_end`'s doubled-backslash end-of-command behavior
  now leaves trailing text to be scanned as SQL/meta input.

**Remaining describe gaps (clear unsupported errors)**: `\dAc`/`\dAf`/`\dAo`/
`\dAp` (operator classes/families/operators/functions), `\dd` (object
descriptions), `\dl` (large objects), verbose `\dF+`/`\dFp+` text-search
config/parser descriptions, and pre-PG12/pre-PG11 `describe.c` server-version
branches (the PG18 catalog path is the verified path). These report
`\<cmd>: not supported by this psql port yet` instead of guessing output.

## Tests

### W90 describe command families tests

Commands run in the worktree `/Users/nx3/ws_outrepo/pgrust-wt/w90-psql-describe`:

```bash
cargo test --locked --offline -p psql
cargo build --locked --offline -p psql
cargo xtask check test-registry
cargo fmt -p psql -- --check
python3 scripts/ci/security_ratchet.py --check
git diff --check
```

Result (W90): `115 passed` unit tests + `105 passed` integration tests, 0
failed; `cargo build --locked --offline -p psql` succeeds; `cargo xtask check
test-registry` passes; `cargo fmt -p psql -- --check` passes;
`security_ratchet.py --check` passes with no baseline refresh needed; `git
diff --check` passes.

W90 added:

- `describe.rs` unit tests: `pattern_to_sql_regex` (wildcards, quoting,
  doubled quotes, literal dbname, dotted splitting/counting, `force_escape`,
  `$`/`[]` escaping, quoted uppercase), `map_typename_pattern`, and
  `acl_column` exact SQL.
- `tests/describe_cmds.rs` (registered in `tests/psql_suite.rs`; fake wire
  server with exact catalog SQL/row fixtures): exact SQL/query bytes for
  `\dt`/`\dt+`/`\dm`/`\ds`/`\di`/`\dtS`/`\dti`, `\l`, `\dn+`/
  `\dn pub*` (publication footer), `\du+` attributes, `\dx+` multi-query
  extension contents, `\dconfig`, `\dy+`, `\z`/`\zx`/`\zS`/`\dp+` ACL
  and policy clauses, `\ddp`, `\df`/`\do` type patterns, `\d` table and
  sequence detail query sequences and byte-exact rendered output, pattern
  validation/cross-database errors, quote diagnostics, quiet/OES not-found
  behavior, extra-argument warnings, `ECHO_HIDDEN` on/off/noexec/invalid and
  `-E`, `\o` redirection of catalog output, and clear unsupported errors for
  `\dd`/`\dAc`/`\dl`/`\dF+`.
- `tests/small_meta.rs`: unsupported-command list updated now that `\z`/`\zx`
  are implemented (uses `\dd`, `\dAc`, `\dl`), while `\z` in an inactive
  `\if` branch remains suppressed.
- Side-by-side fake-wire comparison against official Homebrew PG18.7
  `/Users/nx3/hb/bin/psql`: **349 / 349 scripts byte-identical on stdout,
  stderr, exit code, and ordered simple-query bytes sent to the server**
  across: 113 command/format/list rendering cases; 149 pattern/validation/
  not-found/extra-arg/expanded/invalid/ECHO_HIDDEN cases; 51 relation-detail
  `\d`/`\d+` scenario cases (tables, views, matviews, sequences, indexes,
  partitioned/child/foreign/TOAST/composite relations, policies, rules,
  triggers, publications, statistics, not-null constraints, tablespaces,
  replica identity); 30 relation-detail output-format cases (`-x`, `-A`,
  `--csv`, HTML, quiet); 2 `\o` redirection/ECHO_HIDDEN cases; and 4 catalog
  query-error cases. Compared cases exclude the remaining deliberately
  unsupported describe commands listed above.

### W88 small meta-command tests

Commands run in the worktree `/Users/nx3/ws_outrepo/pgrust-wt/w88-psql-small`:

```bash
cargo test --locked --offline -p psql
cargo build --locked --offline -p psql
cargo xtask check test-registry
cargo fmt -p psql -- --check
git diff --check
```

Result (W88): `112 passed` unit tests + `96 passed` integration tests, 0
failed; `cargo build --locked --offline -p psql` succeeds; `cargo xtask check
test-registry` passes; `cargo fmt -p psql -- --check` passes; `git diff
--check` passes.

W88 added:

- `errmsg.rs` unit tests: `build_verbose_message` exact output with SQLSTATE,
  LINE/caret, DETAIL/HINT/CONTEXT, SCHEMA/TABLE/COLUMN/DATATYPE/CONSTRAINT
  NAME and LOCATION, plus position-without-query text and file:line-only
  location.
- `commands.rs` unit tests: `fmt_id` quoting for non-identifiers/reserved
  keywords, `append_sql_string_literal` plain/E''/leading-space rules,
  `reloptions_clause` formatting/parsing errors, `print_with_linenumbers`
  header/body alignment, copyright banner shape, and whole-line trailing
  stripping.
- `input.rs`: file source tracks its canonical path for `\ir` relative
  resolution and exposes interactive history; existing include path test
  kept.
- `tests/small_meta.rs` (registered in `tests/psql_suite.rs`; fake wire
  server implements client-encoding ParameterStatus updates, extended error
  diagnostics, `\sf`/`\sv` lookup/definition queries, `\l` catalog columns
  and query logging): 11 end-to-end tests covering `\p`/`\print`,
  `\r`/`\reset`, `\w`/`\write` file/pipe/error/OES, `\s`/copyright,
  `\encoding` show/set/errors, `\errverbose` none/error/sticky/extra,
  `\restrict`/`\unrestrict`, `\ir`/`\i` nested relative includes, `\sf`/`\sv`
  definitions/+ numbering/errors/reloptions/quoting/redirect,
  `\lx`/`\listx` expanded restoration and clear unsupported commands, and
  false-branch suppression of new commands including whole-line `\w`.
- `proto.rs` `ErrorFields`/`parse_diag` now retain `s/t/c/d/n/F/L/R`
  diagnostic fields for `\errverbose`; `describe::run` saves its last error
  for `\errverbose` too.

### W81 extended-query/pipeline tests

Commands run in the worktree `/Users/nx3/ws_outrepo/pgrust-wt/w81-psql-bind`:

```bash
cargo test --locked --offline -p psql
cargo build --locked --offline -p psql
cargo xtask check test-registry
cargo fmt -p psql -- --check
```

Result (W81): `105 passed` unit tests + `85 passed` integration tests, 0
failed; `cargo build --locked --offline -p psql` succeeds; `cargo xtask check
test-registry` passes; `cargo fmt -p psql -- --check` passes; `git diff
--check` passes.

W81 added:

- `proto.rs` unit tests: exact libpq wire encodings for `PQsendPrepare`,
  `PQsendQueryParams` (Parse declares 0 param types; Bind text/empty/NULL
  layout; Describe portal; Execute; Sync), `PQsendQueryPrepared`,
  `PQsendClosePrepared`, pipeline sends omitting Sync and queueing commands,
  `Sync`/`Flush` messages, pipeline result sequence (command result, NULL
  separator, `PIPELINE_SYNC` with no following NULL), aborted pipeline
  synthesis until `Sync` and recovery, Parse/Close `force_status`
  completions, and synchronous-call error accumulation/clearing.
- `commands.rs` unit tests: `\getresults` argument `atoi` parsing,
  zero/absent/positive values and negative rejection.
- `tests/extended_pipeline.rs` (registered in `tests/psql_suite.rs`; fake
  wire server buffers responses until `Sync`/`Flush` and records every
  client message): 20 end-to-end tests covering `\bind`/`\bind_named`/`\parse`/
  `\close_prepared` wire sequences and parameter encoding, last-bind wins,
  errors/cleanup, non-quiet/`-t` status lines, `\startpipeline`/
  `\sendpipeline`/`\syncpipeline`/`\endpipeline` flows and `PIPELINE_*`
  counters, `\flush`/`\flushrequest`/`\getresults` counts and no-pending
  paths, aborted-pipeline discard/recovery, runtime execute errors after
  sync, `\gdesc` error accumulation, disallowed pipeline commands, outside-
  pipeline errors and `ON_ERROR_STOP`, `\sendpipeline` preconditions,
  previous-query/semicolon termination, extra-argument warnings, negative
  `\getresults` state cleanup, inactive `\if` branches, and tuples-only
  command-status rendering.

Commands run in the worktree `/Users/nx3/ws_outrepo/pgrust-wt/w75-psql-copy-watch`:

```bash
cargo test --locked --offline -p psql
cargo build --locked --offline -p psql
cargo xtask check test-registry
cargo fmt -p psql -- --check
```

Result (W75): `97 passed` unit tests + `65 passed` integration tests, 0
failed; `cargo build --locked --offline -p psql` succeeds; `cargo xtask check
test-registry` passes; `cargo fmt -p psql -- --check` passes; `git diff
--check` passes.

W75 added:

- `commands.rs` unit tests: `\copy` parser tokenizer/`strip_quotes`/
  `parse_slash_copy` query-shaping (query/schema/column list/binary/program/
  trailing option whitespace), `\watch` number/title/`%g` format helpers and
  `WATCH_INTERVAL` range validation, `\h` trailing semicolon stripping.
- `main.rs` unit tests: `PQcmdTuples` (`cmd_tuples`) and `PQoidValue`
  (`oid_value`) tag parsing.
- `help.rs` unit tests: SQL help topic exact/prefix/fallback matching,
  multi-block output, `*`, no-match message, and no-arg listing.
- `tests/copy_watch.rs` fake-wire integration tests (registered in
  `tests/psql_suite.rs`, server implements COPY IN/OUT framing): `\copy`
  to stdout/file/pstdout/`-o` status suppression, from stdin/file/pstdin/
  program/program-failure and shell vars, server-error-before-COPY_IN
  cleanup, parse/open/directory errors, query text and copied bytes;
  bounded `\watch` count/interval/min_rows/title/previous-query/after-watch
  `\g`/errors/empty query/argument errors/result-variable isolation;
  `\prompt` piped stdin with `-f`, `-f -`, EOF, invalid name, extra args,
  missing arg; result variables across select/error/DML/empty/multi/COPY;
  `\h` listing/topics/errors; CLI `-o` file/pipe/multiple/empty/override/
  failure-before-connect.
- `args.rs`/`tests/argv.rs`: `-o`/`--output` option parsing and acceptance
  before connect.

Historical commands run in the worktree
`/Users/nx3/ws_outrepo/pgrust-wt/w67-psql-meta`:

```bash
cargo test --locked --offline -p psql
cargo build --locked --offline -p psql
cargo xtask check test-registry
cargo fmt -p psql -- --check
```

Result (W67): `90 passed` unit tests + `55 passed` integration tests, 0
failed; `cargo build --locked --offline -p psql` succeeds; `cargo xtask check
test-registry` passes; `cargo fmt -p psql -- --check` passes; `git diff
--check` passes.

W67 added:

- `commands.rs` unit tests: quote flag / `OT_FILEPIPE` / trailing-semicolon
  option scanning, variable-name validation (`valid_variable_name` /
  `set_variable_checked`), and the special-variable hook list.
- `lexer.rs` unit tests: `previous_buf` transfer and `\g` query selection,
  conditional snapshot/restore of query buffer and quote state.
- `proto.rs` unit tests: `prepare_and_describe` success and parse-error
  diagnostic handling.
- `tests/meta.rs` fake-wire integration tests (registered in
  `tests/psql_suite.rs`): `\g`/`\gx` options/restoration/previous query/errors,
  `\g` file output and extra args, `\gset` assignment/NULL unset/prefix/special
  variable/error cases, `\gexec` execution ordering/NULL skip/`ON_ERROR_STOP`,
  `\gdesc` extended protocol request, column table, no-columns message, parse
  error and extra args, nested `\if`/`\elif`/`\else`/`\endif` with variables,
  inactive-branch suppression, partial query text restore, mutation/error
  cases, `\o` file/pipe/qecho/semicolon stripping/errors, `\qecho`/`\warn`
  newline/quote rules, and `\getenv`/`\setenv`/`\cd`/`\!` behavior.

Historical commands run in the worktree
`/Users/nx3/ws_outrepo/pgrust-wt/w65-psql-formats2`:

```bash
cargo test --locked --offline -p psql
cargo build --locked --offline -p psql
cargo xtask check test-registry
cargo fmt -p psql -- --check
```

Result (W65): `84 passed` unit tests + `46 passed` integration tests, 0 failed;
`cargo build --locked --offline -p psql` succeeds; `cargo xtask check
test-registry` passes; `cargo fmt -p psql -- --check` passes; `git diff --check`
passes.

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

W65 added:

- `print.rs` unit tests: exact C output for `asciidoc` horizontal/vertical
  (escaping `|`, title, border frame options, tuples-only, blank/whitespace
  cells, multiline UTF-8 cells, empty results, explicit footers);
  `latex` text/vertical (borders 0/1/2/3, title, `latex_escaped_print`
  specials/newlines, expanded layout switches, explicit footers);
  `latex-longtable` (tableattr token splitting/repetition, border 0/1/2/3,
  caption/footer/head rules, empty results, expanded delegation);
  `troff-ms` text/vertical (borders 0/1/2, title escaping, `\(rs`, expanded
  `c s.`/`.T&`/`c l.` transitions, tuples-only, explicit footers, empty).
- `commands.rs` unit tests updated for all C format names/prefixes and
  ambiguity, `format_name`, and `scan_option` trailing-semicolon stripping
  (including quoted semicolons and empty quoted args).
- `tests/pset.rs` fake-wire integration tests for all four new formats
  horizontal/expanded/tuples-only/auto, format listing/prefixes, `\H`/
  `\html` toggles and CLI ordering, `\C` (set/quote/unset/semicolon
  stripping), `\T` (set/empty/unset), `\f` (set/CLI override/fieldsep_zero),
  verbose info messages, and extra-argument warnings.
- `tests/argv.rs` extended to accept `-P format=asciidoc|latex|
  latex-longtable|troff-ms` before connecting.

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

### 6. W65 side-by-side new formats and meta-commands vs official psql 18.7

Using the installed official Homebrew `psql` 18.7 (`/Users/nx3/hb/bin/psql`)
and the W65 built pgrust `psql` against the same disposable Python PG v3 fake
wire server (SSLRequest refusal, AuthenticationOk, ParameterStatus, simple
query `T`/`D`/`C`/`Z`; datasets covering NULLs, quotes/CSV-special/escaped
characters, multiline headers/cells, UTF-8 `日本`/`β`, whitespace/blank cells,
single-row, empty and multi-row tables), ran 313 scripts (`-X -q` or verbose
where testing info output, `PGCLIENTENCODING=UTF8`, `LC_ALL=C`):

- **313 / 313 cases byte-identical on stdout, stderr, and exit code.**
- Matrix covered `format asciidoc|latex|latex-longtable|troff-ms` across five
  datasets; border 0/1/2/3/4/-1; expanded on/auto and tuples-only; `footer
  off`; NULL display (including empty/blank); titles (empty, special-escaped,
  newline and variable-expanded); `tableattr` (empty, repeated widths, tabs/
  newlines); non-quiet `\pset` listing/info; `\H`/`\html` toggles and
  `\pset format` overrides; `\C` set/empty/unset/quoted & unquoted trailing
  semicolons; `\T` set/empty/unset; `\f` set/no-arg/`fieldsep_zero`/quoted
  separator; CLI `-H`/`-P format=...`/`-T`/`-F`/`-z` ordering; format prefix
  validation including `as`, `l`, `latex-l`, `t`, ambiguous `a`, and invalid
  `bogus`; and extra-argument warnings for `\pset`, `\C`, `\T`, `\f`, `\H`,
  and `\html`.
- This closes the 8 remaining formats/meta-command diffs noted in the W62
  comparison (W62's 153/161 and W61's 1,081/1,086 results remain historical;
  the format-policy diffs they recorded are now implemented and covered by the
  W65 matrix).

### 7. W67 side-by-side meta-commands vs official psql 18.7 on a fake PG wire server

Using official Homebrew `psql` 18.7 and the W67 built pgrust `psql` against
the disposable Python PG v3 fake wire server (SSLRequest-refusal disabled for
official via `PGSSLMODE=disable`, auth OK, ParameterStatus, simple queries and
Parse/Describe/Sync extended responses; datasets covering rows/NULLs, gset
single/two/none/error/special-column results, gexec cells including NULL and
error, gdesc columns incl. no-columns/parse-error/quoted+backslash names, and
file/pipe output), ran 107 scripts with `-X -q` (plus non-quiet/echo/ON_ERROR_STOP
variants), `PSQL_INTERACTIVE=0`, `PGCLIENTENCODING=UTF8`, `LC_ALL=C`:

- **107 / 107 cases byte-identical on stdout, stderr, exit code, output
  files, and the sequence of SQL/Parse/Describe messages sent to the server.**
- Matrix covered `\g`/`\gx` (plain, previous-query, options incl. format,
  tuples_only, null quoting, border, expanded toggling/restoration, empty
  parens, bad/unknown/missing-parenthesis options, extra args, file/pipe
  targets), `\gset` (prefix, NULL unset, no rows, >1 rows, query error,
  special variable skip, invalid variable name), `\gexec` (NULL skip, error
  continuation, `ON_ERROR_STOP`), `\gdesc` (normal, no columns, parse error,
  extra args, quoted/backslash column names), `\if`/`\elif`/`\else`/`\endif`
  (true/false/invalid/empty/quoted/case/variables, nesting, inactive branches,
  partial query text restore, unmatched/misordered/unclosed errors),
  `\o`/`\qecho`/`\warn` (file, reset, bad path, semicolon stripping, pipes,
  quoted `-n`, extra args), `\cd`/`\getenv`/`\setenv`/`\!` (env set/unset,
  missing args, `=` name error, home/cwd change, shell exit status vars).

### 8. W75 side-by-side commands vs official psql 18.7 on a fake PG wire server

Using official Homebrew `psql` 18.7 and the W75 built pgrust `psql` against
the disposable Python PG v3 fake wire server (auth OK, ParameterStatus, simple
queries, Parse/Describe/Sync, COPY IN/OUT framing; `LC_ALL=C`, `TZ=UTC`,
`PSQL_INTERACTIVE=0`), ran 91 scripts covering `\copy` (stdout/pstdout/file/
`-o`, stdin/file/pstdin/program, options/query shaping, parse/open/directory/
program/server-error cleanup, result vars, SQL COPY + `\g`), bounded `\watch`
(count/interval/min_rows/title/previous query/after-watch `\g`/error/empty/
argument matrix/`WATCH_INTERVAL` hooks/result-variable isolation), result
variables (select/error/DML/empty/multi/`\gset`/`\gdesc`/sticky last error),
`\prompt` (`-f`/`-f -`/stdin script/EOF/invalid/extra/missing), `\h`
(no-arg/topics/`*`/prefixes/unknown/`\help`), and CLI `-o`
(file/`--output`/pipe/multiple/empty/bad path/`\o` override/copy):

- **87 / 91 cases byte-identical on stdout, stderr, exit code, and output
  files.**
- The 4 remaining differences are all the pre-existing non-interactive
  `psql:<file>:<line>: error:/warning:` locus prefix when a `-f` script emits
  a diagnostic (`copy_missing_file_f`, `prompt_extra`, `prompt_invalid_name`,
  `prompt_eof_f`); the message text itself matches. All `-q`/stdin-script
  cases without that prefix matched byte-for-byte.
- Separately verified generated `COPY ...` SQL text for query/schema/quoted/
  column-list/options/binary forms matches official psql's query bytes sent
  to the server.

### 9. W81 side-by-side extended-query/pipeline commands vs official psql 18.7

Using official Homebrew `psql` 18.7 (`/Users/nx3/hb/bin/psql`) and the W81
pgrust `psql` against a disposable Python PG v3 fake wire server that
buffers extended-protocol responses until `Sync`/`Flush` like the real
backend, logs every client message (type + body bytes), and emulates
prepared statements/portals, parameter-count bind errors, `Parse` errors,
`Describe`, `Close`, `Execute`, `Sync`, `Flush`, and aborted-pipeline
discard-until-`Sync`, ran 85 scripts (`-X -q`, plus non-quiet/`-t`/
`ON_ERROR_STOP` variants, `PSQL_INTERACTIVE=0`, `LC_ALL=C`, `TZ=UTC`):

- **85 / 85 cases byte-identical on stdout, stderr, exit code, and the full
  sequence and bytes of client messages sent to the server.**
- Matrix covered `\bind`/`\bind_named` parameters (empty, spaces, doubled
  quotes, embedded semicolons, double-quoted text), last-`\bind` wins,
  multiple `\g`/bind calls per line, `\parse` with empty/current/previous
  queries, `\close_prepared` success/missing/error, missing required
  arguments, bind/parse/bind_named errors and extended-state cleanup,
  non-quiet and `-t` Parse/Close blank status lines, `\startpipeline`
  idempotence and variable initialization/updates, `\sendpipeline` with
  `\bind`/`\bind_named` and errors outside pipeline or without bind,
  `\syncpipeline`/`\endpipeline` sync counts, `\flush`/`\flushrequest` (including
  the `PQflush` quirk and `No pending results to get`), `\getresults`
  zero/partial/exact/all counts and negative argument followed by SQL,
  runtime execute and bind errors aborting queued commands, recovery after
  `\syncpipeline`, `\gdesc` error accumulation while queued/clearing when
  drained, disallowed `\g`/`\gx`/`\gset`/`\gexec`/`\watch` in pipeline mode,
  extra-argument warnings, extra-argument suppression, inactive `\if`
  branches, semicolon-terminated extended queries across lines, and
  `ON_ERROR_STOP` after `\flush`.

### 10. W88 side-by-side small meta-commands vs official psql 18.7

Using official Homebrew `psql` 18.7 (`/Users/nx3/hb/bin/psql`) and the W88
pgrust `psql` against the disposable Python PG v3 fake wire server recording
the full query text sent by each client, ran 102 scripts (`-X` non-quiet with
quiet variants where relevant, `PSQL_INTERACTIVE=0`, `LC_ALL=C`, `TZ=UTC`,
`PGSSLMODE=disable` for official):

- **102 / 102 cases byte-identical on stdout, stderr, exit code, output
  files, and the query bytes sent to the server.**
- Matrix covered `\p`/`\print` (empty quiet/nonquiet, buffered, multiline,
  previous query, after `\g`, extra args, inactive branch); `\r`/`\reset`
  (quiet/nonquiet, inline, previous-query preservation, extra args,
  `ON_ERROR_STOP`, `psql.sql` `\p`/`\r` sequence); `\w`/`\write`
  (file/alias/empty-buffer/previous/semicolon strip/extra args/pipe/pipe
  failure with shell variables/missing arg/missing directory/OES, comparing
  written file bytes); `\s` (no-arg newline, file, extra args, OES, nonquiet,
  false branch); `\copyright` (exact banner, quiet, extra args, false
  branch); `\encoding` (show, set, invalid, extra args, OES-invalid, set
  then error, false branch); `\errverbose` (none, full verbose error with
  all diagnostic fields, sticky error, extra args, plain error); `\restrict`/
  `\unrestrict` (flow, wrong key, not restricted, missing args, extra args,
  semicolon stripping, inactive branch, variable-expansion suppression, OES,
  repeated restrict); `\ir`/`\include_relative`/`\i` (stdin, `-f main.sql`
  nested relative includes, missing arg/file, extra args, semicolon, false
  branch); `\sf`/`\sf+`/`\sv`/`\sv+` (plain, `+` line numbering, empty name,
  semicolon, missing object/OES, keyword/quote/backslash SQL escaping,
  reloptions/check option, quoted identifiers, `notview` error, `\o`
  redirection); `\l`/`\lx`/`\l+`/`\lx+`/`\listx` (query logs excluded as
  describe.c territory; output compared); and the upstream `psql.sql`
  false-branch/whole-line suppression block.
- Deliberately excluded from the byte-identical count (policy cases, not
  implementable without excluded subsystems): `\e`/`\edit`, `\ef`, `\ev`
  (external editor), `\password` (interactive password prompt), and
  `\z`/`\zS`/`\zx` (describe.c privilege family); this port emits the clear
  `\<cmd>: not supported by this psql port yet` diagnostic. Interactive `\s`
  history output was smoke-tested separately (banner/prompt mode differs from
  official noninteractive runs).

## Client TLS / sslmode / conninfo compatibility (W183)

The bundled `psql` now connects to pgrust and native PostgreSQL 18 servers
with client TLS and the libpq `sslmode` ladder. The psql wire protocol,
query/extended/pipeline paths, COPY framing, error rendering, and `\c`
reconnect path are unchanged: TLS is a `Transport` (`crates/bin/psql/src/secure.rs`)
and authentication adds channel binding (`crates/bin/psql/src/auth.rs`).

Implementation (adapted from `crates/interfaces/pgclient/src/secure.rs` and
`crates/interfaces/pgclient/src/conninfo.rs`, without making psql depend on
the server-side pgclient crate):

- `crates/bin/psql/src/conninfo.rs`: libpq conninfo keyword=value and
  `postgresql://` / `postgres://` URI parser, service file
  (`PGSERVICE`/`PGSERVICEFILE`/`PGSYSCONFDIR`), defaults ladder
  (explicit > service > environment > compiled default), `PGREQUIRESSL`,
  dbname/user defaults, and libpq-order transport option validation.
  `-d`/positional `DBNAME` and `\c` accept conninfo/URI strings; conninfo
  fields override `-h/-p/-U`, while unset fields fall back to those CLI
  options and then the environment. `\c db user host port` keeps the
  previous resolved options (including TLS settings).
- `crates/bin/psql/src/secure.rs`: safe rust-openssl `SslStream` client
  with SSLRequest/`N`/`S` negotiation and `sslnegotiation=direct` ALPN
  (`postgresql`) check; TLSv1.2+ default and `ssl_min/max_protocol_version`;
  `sslmode=disable|allow|prefer|require|verify-ca|verify-full` (allow tries
  plaintext then TLS on a server auth rejection; prefer tries TLS then
  plaintext after `N` or a retryable failure; require/verify-* never fall
  back); root CA file or `sslrootcert=system`; `sslcrl`/`sslcrldir`;
  `sslcert`/`sslkey`/`sslcertmode=disable|allow|require`; 0600-style key
  permission checks; encrypted keys via `sslpassword` (conninfo or service
  file, never required on argv); SNI (disabled by `sslsni=0`); ALPN;
  `verify-full` SAN/CN matching with `host` vs `hostaddr` (and IP
  detection including `inet_aton` shorthand), wildcard names, and the
  peer certificate hash for `channel_binding`.
- `crates/bin/psql/src/auth.rs`: SCRAM-SHA-256-PLUS (`tls-server-end-point`)
  selection and proof over TLS, `channel_binding=require|prefer|disable`
  enforcement (require refuses non-SASL auth requests, cleartext transport,
  and non-PLUS server selections without sending a password), and
  `sslcertmode=require` server-certificate-request enforcement.
- `\conninfo` reports `SSL Connection | true` on TLS sessions; the concise
  row set is not yet expanded to libpq's TLS library/protocol/cipher/ALPN
  detail rows.

Supported connection options/env: `host`, `hostaddr`, `port`, `user`,
`password`, `dbname`, `application_name`, `fallback_application_name`,
`client_encoding`, `options`, `service` and the TLS options above
(`PGSSLMODE`, `PGREQUIRESSL`, `PGSSLROOTCERT`, `PGSSLCERT`, `PGSSLKEY`,
`PGSSLCERTMODE`, `PGSSLCRL`, `PGSSLCRLDIR`, `PGSSLSNI`, `PGSSLNEGOTIATION`,
`PGCHANNELBINDING`, `PGSSLCOMPRESSION`, `PGSSLMINPROTOCOLVERSION`,
`PGSSLMAXPROTOCOLVERSION`; `sslpassword` and `sslkeylogfile` via conninfo/
service file). The wasm build keeps no-TLS behavior and rejects
SSL-requiring modes/options cleanly. Unimplemented security/connection
options fail closed when explicitly requested (`require_auth`/`requirepeer`
implemented in W198 below; `load_balance_hosts=random` implemented in W218
below; `scram_client_key`/`scram_server_key`, `replication`, non-default
`load_balance_hosts`/`target_session_attrs`, multi-host comma lists, invalid
ports at W183).

Validation (W183): 4 new TLS integration tests in
`crates/bin/psql/tests/tls.rs` (sslmode matrix/negative paths,
CA/hostname/hostaddr verification, client certs + key permissions, full
SCRAM-SHA-256-PLUS exchange and channel binding) plus psql unit tests
(123 unit + 109 integration pass; `psql` clippy and security ratchet clean,
unsafe count decreased). Linux arm64 `fast-profile` bundled psql
(SHA-256 `2d157d841ce3693d1fb27bf99052d23fc7caef07447e4441c758cc166dfa7a3f`)
was validated inside disposable `postgres:18 --network none` containers
against both the W168 pgrust 0.4-beta arm64 TLS server (`f1f6ea6c2e`) and
official PostgreSQL 18.7: **45/45 checks pass for each server**, comparing
bundled vs official psql stdout/exit behavior and exercising verify-full/
verify-ca/require/allow/prefer/disable, direct negotiation, TLSv1.3 bounds,
CA/CRL/CRL-dir, cert auth/sslpassword service file/key permissions, SCRAM
PLUS/channel binding, plaintext reject/fail-closed paths, and a combined
COPY IN/OUT + error + pipeline + `\dt`/`\d` + `\conninfo` + `\c` reconnect
script. Evidence lives outside the repo under
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w183-psql-tls/`.

Remaining gaps (W183 historical; W187 below closes `.pgpass`/`passfile`
lookup, interactive `-W`/password and encrypted-key prompting, CRL revocation
live negative, `sslkeylogfile` output, multi-host/`connect_timeout`/keepalive/
`target_session_attrs`, and `\conninfo` TLS detail rows; W198 closes
`require_auth`/`requirepeer`; W218 closes `load_balance_hosts=random`):
GSSAPI/SSPI/OAuth/pass-through SCRAM keys remain unimplemented/fail-closed;
`sslcompression` runtime behavior beyond disabling compression remains
unverified.

## Client completeness: passfile, prompts, CRL, keylog, multi-host (W187)

W187 closes the remaining bundled-psql client gaps on top of W183:

- **`.pgpass` / `passfile` (new `crates/bin/psql/src/passfile.rs`)**:
  libpq `passwordFromFile` / `pwdfMatchesString` semantics. `passfile`
  (conninfo/URI/service), `PGPASSFILE`, and default `~/.pgpass` on Unix
  (`%APPDATA%\postgresql\pgpass.conf` on Windows when `home_dir` is
  available) are supported. Lines are
  `host:port:database:user:password`, `#` comments, CRLF stripping, `\:`
  and `\\` escapes, `*` wildcards on the first four fields, first match
  wins, and unescaped colons terminate the password field like libpq. Host
  lookup uses `host` when set else `hostaddr` else `localhost` (a Unix
  socket path equal to the psql default socket directory matches
  `localhost`, other socket paths match literally). Missing files are
  silently non-fatal; non-regular files emit
  `WARNING: password file "..." is not a plain file`; Unix group/world
  access emits libpq's
  `WARNING: password file "..." has group or world access; permissions should be u=rw (0600) or less`
  and ignores the file. Precedence matches libpq: explicit password
  (conninfo/URI/service) > `PGPASSWORD` > passfile; `sslpassword` is never
  read from passfile. Wrong passfile passwords append
  `password retrieved from file "<path>"` on 28P01 auth failures (path only;
  passwords are never printed/logged or put on argv). Lookup happens per
  host target on every `do_connect`, so `\c` reconnects and multi-host
  targets use passfile as well. Selected passwords feed the existing
  cleartext/MD5/SCRAM auth paths.
- **Interactive prompting (new `crates/bin/psql/src/prompt.rs`)**:
  `simple_prompt`/`simple_prompt_extended` port: prompt/read `/dev/tty` when
  available, else prompt on stderr and read stdin; disable terminal echo via
  termios while reading a password, restore echo and emit newline, strip
  CRLF, empty string on EOF. `-W/--password` (getPassword = TRI_YES) prompts
  `Password: ` before connecting; a server cleartext/MD5/SASL request with
  no supplied password prompts `Password for user <resolved-user>: ` once
  and retries the connection; `-w` (TRI_NO) never prompts and fails with
  `fe_sendauth: no password supplied`; later `-w`/`-W` wins in argv order.
  `-W` and server-triggered prompts work for startup and `\c`. A server
  request when a password was already supplied (including from passfile)
  fails directly without re-prompting, matching psql's `PQconnectionNeedsPassword`
  logic. Encrypted client keys with no `sslpassword` now prompt
  `Enter PEM pass phrase: ` on a controlling tty (echo off) and fail closed
  with a clear error (`key file is encrypted and no sslpassword was
  provided (and no terminal is available)`) when no tty exists; `.pgpass`
  is never consulted for the key passphrase. Prompted secrets are never
  echoed or logged.
- **`sslkeylogfile`**: callback now creates NSS keylog files with mode 0600
  on Unix (`O_APPEND|O_CREAT`) and emits libpq's
  `WARNING: could not open/write to SSL key logging file "...": ...` on
  errors while still establishing the connection; no env var is added
  (libpq exposes it only as a conninfo/service/URI option).
- **CRL revocation and `\conninfo`**: CRL check flags are enabled only when
  the CRL file/dir actually loaded (missing CRLs are silently ignored like
  libpq). Live negative tests revoke the server certificate in a CA database
  and confirm `sslcrl`/`sslcrldir` reject it (`certificate verify failed`,
  same stderr as official PG18.7) while empty CRL file/dir succeeds.
  `\conninfo` now emits libpq's extra TLS rows: `SSL Library` (OpenSSL),
  `SSL Protocol`, `SSL Key Bits`, `SSL Cipher`, `SSL Compression`, `ALPN`,
  plus `Host Address` when `hostaddr` differs from `host` (or is supplied
  with a socket).
- **Multi-host / timeout / keepalive / target_session_attrs
  (`main.rs`, `conninfo.rs`)**: `host`/`hostaddr`/`port` comma lists follow
  `connectOptions2` (mismatched arity errors `could not match N host names
  to M hostaddr values` / `could not match N port numbers to M hosts`; a
  single port applies to all hosts; per-target host/hostaddr/port and
  active-target `\conninfo`/`\c` display). Hosts are tried in order;
  failures accumulate libpq-shaped prefixes and the next host is attempted.
  `connect_timeout` parses with libpq `pqParseIntParam` rules and bounds TCP
  connect plus TLS/startup/target queries via socket timeouts (timed-out
  targets report `timeout expired` and advance). `keepalives`,
  `keepalives_idle`, `keepalives_interval`, `keepalives_count` and
  `tcp_user_timeout` are validated with libpq messages and applied via
  `setsockopt` on Unix TCP sockets (idle option uses `TCP_KEEPIDLE` on
  Linux and `TCP_KEEPALIVE` on macOS; unsupported platforms ignore).
  `target_session_attrs=any|read-write|read-only|primary|standby|prefer-standby`
  is enforced after startup via `SHOW transaction_read_only` and
  `SELECT pg_catalog.pg_is_in_recovery()`; mismatches terminate and advance
  to the next host with libpq's messages (`session is read-only`, `session
  is not read-only`, `server is in hot standby mode`, `server is not in hot
  standby mode`); `prefer-standby` does the libpq two-pass retry; invalid
  values fail before dialing. At W187 `load_balance_hosts=random` remained a
  clear unsupported fail-closed error (`bogus` gets libpq's
  `invalid load_balance_hosts value: "bogus"`; W218 below implements
  random). At W187 `require_auth`, `requirepeer`, SCRAM pass-through keys and
  `replication` still failed closed (W198 below implements
  `require_auth`/`requirepeer`).

Validation (W187): 4 new unit tests in `passfile.rs` and 5 new integration
tests in `crates/bin/psql/tests/client.rs` (passfile format/escapes/wildcards/
permissions/precedence/`\c`, password prompts via pipes and a pty with echo
off, multi-host failover/arity, target attrs, connect_timeout stall,
keepalives) plus 2 new TLS tests in `tests/tls.rs` (CRL revocation, keylog
file mode/content/warning, `\conninfo` TLS rows, encrypted-key sslpassword/
fail-closed) and updated `-W` argv expectations; total **127 unit + 116
integration** tests pass (`cargo test --offline --locked -p psql`). Linux
arm64 `fast-profile` bundled psql was validated in disposable
`postgres:18 --network none` containers as `postgres` against both the W168
pgrust 0.4-beta arm64 TLS server and official PostgreSQL 18.7:
**61/61 checks pass on each** (`validate_in_container.sh`), **4/4 pty prompt
checks pass** across bundled/official psql on both servers
(`validate_pty_in_container.sh` + host `host_pty_validate.py`), and the W183
**45/45 regression passes on each** server with the new binary. Evidence lives
under `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w187-psql-client/`
(`README.md`, `env.txt`, `validate_in_container.sh`,
`validate_pty_in_container.sh`, `host_pty_validate.py`, `pty_driver.c`,
`validate_w183_compat.sh`, `logs/`, `build/out/psql`, `build/out/pty_driver`).
`psql` clippy has no new warnings in added code beyond pre-existing ones;
security ratchet passes (unsafe count 20 at baseline, psql unwrap/panic
unchanged).

Remaining W187 gaps: `require_auth`/`requirepeer` (implemented in W198
below), GSSAPI/SSPI/OAuth and pass-through SCRAM keys remain fail-closed
unimplemented; `load_balance_hosts=random` was rejected at W187 (implemented
in W218 below); no real streaming-standby fixture
was started live (two-server live fixture is primary + read-only-session
server; `standby` positive is covered by the fake-server integration test and
`standby` rejection by live primary); `connect_timeout` applies to all
attempt stages via per-socket read/write timeouts rather than libpq's
async poll timer (DNS resolution itself is not bounded by it); multi-host
`\c` after reconnecting uses the active host rather than re-expanding the
original list; `sslpassword` prompt has one attempt without OpenSSL's retry
loop; Windows `pgpass.conf` path/keepalive setsockopt paths and wasm prompt
behavior are compiled but not live-tested; `-W` prompt happens after
conninfo resolution (so invalid conninfo fails before prompting); Linux
arm64 fast-profile psql only (no x86_64/release artifact or hosted CI);
`\conninfo` protocol version remains the psql port's existing constant and
`sslcompression=1` runtime behavior beyond NO_COMPRESSION is unverified.

## Remaining psql compatibility gaps

- W183/W187 client compatibility: W183 TLS/sslmode/conninfo/CRL/channel
  binding and W187 `.pgpass`/passfile, interactive password and
  encrypted-key prompting (`-W`/server request/`-w`), CRL revocation,
  `sslkeylogfile`, `\conninfo` TLS detail rows, multi-host lists,
  `connect_timeout`, keepalives and `target_session_attrs` are implemented
  and live-validated; remaining client gaps are listed in the W187 section
  above (GSSAPI/SSPI/OAuth/SCRAM pass-through keys fail closed — both
  `require_auth` and `requirepeer` are now implemented in W198 below and
  `load_balance_hosts=random` in W218 below — real live standby fixture not
  run, etc.). No pager is implemented (pager options are
  stored only); terminal `$COLUMNS`/ioctl width detection is not implemented
  (only `\pset columns` drives widths; `\h` no-arg listing uses the captured
  80-column layout).
- Still unimplemented/deliberately unsupported: `\e`/`\edit`, `\ef`, `\ev`
  and `\password` (editor/password prompt subsystems; now clear unsupported
  errors), `\d` families beyond the current `describe.c` subset plus
  `\z`/`\dp` privilege commands (describe.c families; `\z*` clear
  unsupported), `crosstabview`, large-object meta-commands (`\lo_*` clear
  unsupported), and `\getenv`/`\setenv` hook interactions beyond basic env
  access. W88 implemented `\r`/`\reset`, `\p`/`\print`, `\w`/`\write`,
  `\s`, `\encoding`, `\errverbose`, `\copyright`, `\restrict`/`\unrestrict`,
  `\ir`/`\include_relative`, `\sf`/`\sv`, and `\l*` expanded variants.
- W75 `\copy` caveats: inline `\copy BINARY ... FROM STDIN` reads the current
  command source line-by-line (text path) rather than raw binary chunks;
  raw chunk streaming is used for local files/`PROGRAM`/`pstdin`. Output-file
  `fclose` errors are not checked (flush errors are). Signal-terminated
  `PROGRAM` children report the signal number without C's `strsignal` name.
  `\copy` does not expand variables inside its `OT_WHOLE_LINE` argument
  (matching C's whole-line scanner).
- W75 `\watch` caveats: no SIGINT/timer cancellation or pager integration
  (`PSQL_WATCH_PAGER`), and timestamps use the process C locale rather than
  calling `setlocale(LC_ALL, "")`; with `LC_ALL=C` output matched official
  psql byte-for-byte. Other special-variable assign hooks remain beyond
  `WATCH_INTERVAL`.
- W75 `\prompt` caveat: when `pset.inputfile` is set, lines read from stdin
  strip CRLF through the port's line reader (C `gets_fromFile` strips only
  `\n`); ordinary LF scripts matched.
- `\gdesc` timing still measures only its `VALUES` query (not combined
  prepare/describe/exec timing of `DescribeQuery`); result variables are now
  populated for `\gdesc` outcomes. `\gset` special-variable detection uses the
  startup hook name list rather than actual variable hooks.
- W81 extended-query/pipeline caveats: the port writes protocol bytes
  immediately rather than libpq's thresholded output buffer, so `\flush` is a
  liveness check with no protocol bytes and wire ordering (not timing) matches
  official psql; `FETCH_COUNT`/chunked-result mode is not implemented in this
  port (pipeline scripts that set `FETCH_COUNT` still fetch complete results);
  pipeline status is not reflected in the interactive prompt (`%x`); COPY
  inside a pipeline follows C's abort-connection exit 2 policy rather than
  streaming; `\getresults` negative-argument cleanup matches observed official
  psql 18.7 (the 18.6 reference source leaves `send_mode` set until the next
  cleanup). Pipeline support is validated against the fake wire server only
  (no runnable pgrust server binary on macOS), not a live backend.
- W88 caveats: `\encoding auto` is sent literally rather than resolving the
  locale's encoding like `PQsetClientEncoding`; interactive `\s` history is
  the port's in-memory line-editor history (no readline history file
  load/save/`HISTFILE` hooks); `\errverbose` captures ErrorResponse results
  from SQL/extended/describe paths but libpq connection-level failures with no
  diagnostic fields do not create a saved result; including a directory path
  with `\i`/`\ir` still reads as EOF instead of C's `could not read from input
  file: Is a directory` (pre-existing `InputStack` read-error handling); `\sf`/
  `\sv` do not implement `ECHO_HIDDEN` (`-E`) logging of hidden queries.
- Non-interactive error/warning prefix/locus formatting (the
  `psql:file:line:` prefix some C diagnostics carry) and psqlrc handling are
  not fully aligned with C psql; existing behavior was preserved. Extra-
  argument warnings are implemented for `\pset`, `\H`/`\html`, `\C`, `\T`,
  `\f`, `\t`, `\x`, `\a`, `\g`/`\gx`, `\gset`, `\gexec`, `\gdesc`, `\o`,
  `\cd`, `\getenv`, `\setenv`, `\prompt`, `\parse`, `\close_prepared`,
  `\startpipeline`, `\syncpipeline`, `\endpipeline`, `\flush`,
  `\flushrequest`, `\getresults`, `\sendpipeline`, and (W88) `\r`/`\reset`,
  `\p`, `\w`/`\write`, `\s`, `\encoding`, `\errverbose`, `\copyright`,
  `\restrict`, `\i`/`\include`/`\ir`/`\include_relative`, and `\l*`; other
  commands still ignore trailing arguments without C's warning. `\if`
  diagnostics for invalid boolean expressions are reported but do not set
  `last_error` like C's `pg_log_error` path.
- Recommended next task: port the remaining `describe.c` command families
  (`\d*` family including `\dp`/`\z`, `\sf`/`\sv` are now done) and
  `crosstabview` so upstream `psql.sql` scripts run directly, then decide
  whether to implement external-editor (`\e`/`\ef`/`\ev`), large objects,
  pager integration, and the remaining client fail-closed options
  (GSSAPI/SSPI/OAuth and pass-through SCRAM keys).
  The extended-query/pipeline family is implemented and validated in W81;
  small meta-commands are implemented and validated in W88; client TLS and
  client completeness are implemented and live-validated in W183/W187.

## `require_auth` and `requirepeer` (W198)

`crates/bin/psql/src/auth.rs` `AuthPolicy` implements libpq
`connectOptions2` `require_auth` parsing/validation (methods `password`,
`md5`, `gss`, `sspi`, `scram-sha-256`, `oauth`, meta-option `none`;
comma-separated lists; all-negated `!method` lists; duplicate/mixed/invalid
errors before dial; explicit empty value accepted but arms checks with an
empty allowed set) and enforces `check_expected_areq` / SASL mechanism /
channel-binding checks at the server AuthRequest, failing before any
credential is sent with libpq's exact messages (`authentication method
requirement "<policy>" failed: server requested ...` / `server did not
complete authentication` / `server requested SCRAM-SHA-256 authentication`).
`main.rs` checks `requirepeer` on Unix-domain sockets only via the shared
safe helper `pgclient::check_requirepeer_fd` (`SO_PEERCRED`/`getpeereid` +
`getpwuid_r` implementation already in pgclient; zero new `unsafe`,
security ratchet unchanged), comparing the peer OS user name to the option (`requirepeer specifies "root", but actual peer user name
is "postgres"`); TCP connections ignore `requirepeer` exactly like libpq.
Both options work via conninfo/URI/env (`PGREQUIREAUTH`/`PGREQUIREPEER`).

Validation (W198): `cargo test --offline --locked -p psql` — **135 unit +
117 integration** pass (8 new unit tests in `auth.rs`, 1 new integration
test in `tests/client.rs` covering allowed/denied policies, no-password-sent
refusal, invalid/duplicate/mixed values pre-dial, empty value, URI/env,
TCP requirepeer ignored). Linux arm64 fast-profile bundled psql (SHA-256
`a6715bd46fb23928734d4f3dc770da11b624aa5f49850acc541af213796374e1`) in
disposable `postgres:18 --network none` compared against official PG18.7
psql with **37/37 cases identical (rc/stdout/stderr)** on both official
PG18.7 and W168 pgrust 0.4-beta servers (SCRAM/md5/trust allow+deny,
negated/list/none mixes, empty value, invalid tokens, duplicates, URI/env,
Unix-socket requirepeer match/mismatch/missing/empty, TCP ignored; md5 auth
live-verified on both servers). Evidence
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w198-psql-auth/`.
Still fail-closed unimplemented: GSSAPI/SSPI/OAuth exchanges and SCRAM
pass-through keys; x86_64/release artifact and hosted CI not run.

## `load_balance_hosts=random` (W218)

`crates/bin/psql/src/conninfo.rs` now accepts libpq `load_balance_hosts`
values `disable` (compiled default) and `random`; invalid values (including
wrong case and explicit empty `load_balance_hosts=`) fail before dialing with
`invalid load_balance_hosts value: "<v>"`. The option works via conninfo,
URI query (including comma-separated authority host:port lists), service file
and `PGLOADBALANCEHOSTS`.

`crates/bin/psql/src/main.rs` follows libpq `connectOptions2`: when effective
`load_balance_hosts=random`, a connection PRNG is seeded from
`pg_strong_random` (with libpq-style time/PID/address fallback) and the
`HostTarget` slots are permuted with libpq's inside-out Fisher-Yates shuffle,
swapping whole host/hostaddr/port tuples (reading libpq from
`crates/postgres-18.6-reference/src/interfaces/libpq/fe-connect.c`). The
shuffle happens once per connection attempt and that order is reused by the
`prefer-standby` second pass (`whichhost` resets to 0 without reshuffling) and
by password-prompt retries, matching libpq; `target_session_attrs` mismatches
still advance through the shuffled list. Resolved TCP address lists for a
host are also shuffled when `random` is active. Active host/port display,
error host labels and `\conninfo` continue to report the actual target
connected. No new external dependencies were added: existing workspace
`pg_prng` and `pg_strong_random` crates back the shuffle, with a
seedable/unit-tested `shuffle_hosts` helper and zero new `unsafe`.

Validation (W218): `cargo test --offline --locked -p psql` — **137 unit +
118 integration** pass. New unit coverage in `main.rs` exercises seeded
shuffle bijection/tuple pairing/determinism and `disable` identity/order plus
host/hostaddr/port pairing; `conninfo.rs` unit tests cover conninfo/URI
parsing, `PGLOADBALANCEHOSTS` default resolution, valid `random`/`disable`
and invalid/empty rejection. New integration test
`load_balance_hosts_random_permutes_hosts_and_forms` in `tests/client.rs`
covers `disable` first-host identity, explicit/env/URI `random`: 32 repeated
connections each reaching both healthy fake hosts, hostaddr+host pairing,
`prefer-standby` two-pass semantics with and without a standby under random,
unreachable-host failover, and invalid/empty conninfo/env/URI rejection
before dialing. fmt clean; clippy has no new warnings in added code;
security ratchet passes.

Live validation (W218): Linux arm64 `fast-profile` bundled psql (SHA-256
`4ba214976d71f0df502f06de9a45ae02323ae27ecb5ba46bbc3f748f20b619e3`)
built in `w168-arm64-builder:rust1.96` with external cargo-home/target and
run in disposable `postgres:18 --network none` against two real PG18.7
clusters on 127.0.0.1 (one read-write, one
`default_transaction_read_only=on`), comparing bundled and official psql:
**24/24 PASS** — `disable` conninfo/env always first port (5 attempts each),
`random` conninfo 60 / env 40 / URI 40 / hostaddr+host list 30 connections
each per binary all reaching both ports with zero psql errors and no stderr,
`target_session_attrs=read-only`/`read-write` with `random` (24 each per
binary) always selecting the matching port, unreachable-port failover 12
each, and invalid `bogus`/case/empty conninfo + single-host + URI/env errors
matching official PG18.7 rc/stdout/stderr. Evidence
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w218-psql-load-random/`
(`README.md`, `env.txt`, `validate_load_balance.sh`,
`logs/build-psql.log`, `logs/live-pg18.log`, `build/out/psql`); containers
removed, build caches deleted after evidencing.

Remaining client gaps after W218: GSSAPI/SSPI/OAuth exchanges and
pass-through SCRAM keys remain fail-closed; real streaming-standby live
fixture not run (`prefer-standby` covered by fake multi-host servers and
live read-only/read-write target attrs); DNS multi-address order shuffle is
exercised indirectly via hostaddr/host list tests but has no separate
multi-A DNS live fixture; x86_64/release artifact and hosted CI not run.
