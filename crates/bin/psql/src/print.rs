//! Result rendering in psql's formats (print.c): aligned/wrapped (border
//! 0/1/2, line styles ascii/old-ascii/unicode, newline/wrap markers),
//! unaligned, csv, html, and the expanded (\x) variants. Widths are display
//! widths (PQdsplen semantics) computed via the ported wchar crate.

use std::io::Write;

pub const FORMAT_ALIGNED: u8 = 0;
pub const FORMAT_UNALIGNED: u8 = 1;
pub const FORMAT_CSV: u8 = 2;
pub const FORMAT_WRAPPED: u8 = 3;
/// HTML output format (-H/--html, \pset format html).
pub const FORMAT_HTML: u8 = 4;
pub const FORMAT_ASCIIDOC: u8 = 5;
pub const FORMAT_LATEX: u8 = 6;
pub const FORMAT_LATEX_LONGTABLE: u8 = 7;
pub const FORMAT_TROFF_MS: u8 = 8;

#[derive(Clone)]
pub struct PrintOptions {
    pub format: u8,
    /// 0 = off, 1 = on, 2 = auto (C's `topt.expanded`).
    pub expanded: u8,
    pub tuples_only: bool,
    pub null_string: String,
    pub fieldsep: String,
    pub fieldsep_zero: bool,
    pub recordsep: String,
    pub recordsep_zero: bool,
    /// psql stores an int; print.c clamps anything other than 0/1 to 2.
    pub border: i32,
    pub default_footer: bool,
    /// Single-byte separator for the CSV format (default ',').
    pub csv_fieldsep: String,
    /// Target width for wrapped/auto-expanded output.
    pub columns: i32,
    /// "ascii", "old-ascii", or "unicode".
    pub linestyle: String,
    /// HTML table tag attributes (printed raw after `<table border="N"`).
    pub tableattr: Option<String>,
    pub numericlocale: bool,
    /// 0 = off, 1 = on (long output), 2 = always. No pager is implemented.
    pub pager: u8,
    pub pager_min_lines: i32,
    pub title: Option<String>,
    pub unicode_border_linestyle: String,
    pub unicode_column_linestyle: String,
    pub unicode_header_linestyle: String,
    /// "full", "column", "page", or a decimal exact width (C's
    /// expanded_header_width_type + expanded_header_exact_width).
    pub xheader_width: String,
}

impl Default for PrintOptions {
    fn default() -> Self {
        PrintOptions {
            format: FORMAT_ALIGNED,
            expanded: 0,
            tuples_only: false,
            null_string: String::new(),
            fieldsep: "|".into(),
            fieldsep_zero: false,
            recordsep: "\n".into(),
            recordsep_zero: false,
            border: 1,
            default_footer: true,
            csv_fieldsep: ",".into(),
            columns: 0,
            linestyle: "ascii".into(),
            tableattr: None,
            numericlocale: false,
            pager: 1,
            pager_min_lines: 0,
            title: None,
            unicode_border_linestyle: "single".into(),
            unicode_column_linestyle: "single".into(),
            unicode_header_linestyle: "single".into(),
            xheader_width: "full".into(),
        }
    }
}

impl PrintOptions {
    pub fn field_sep(&self) -> &str {
        if self.fieldsep_zero {
            "\0"
        } else {
            &self.fieldsep
        }
    }

    pub fn record_sep(&self) -> &str {
        if self.recordsep_zero {
            "\0"
        } else {
            &self.recordsep
        }
    }
}

pub struct Table {
    pub title: Option<String>,
    pub headers: Vec<String>,
    /// 'l' or 'r' per column.
    pub aligns: Vec<char>,
    /// None = NULL.
    pub cells: Vec<Vec<Option<String>>>,
    /// Extra footer lines (e.g. \d index lists). When None and not
    /// tuples-only, the default "(N rows)" footer is printed.
    pub footers: Option<Vec<String>>,
}

/// Display width of one string (single line, no newlines), PQdsplen-style.
pub fn dsplen(s: &str) -> usize {
    let b = s.as_bytes();
    let mut i = 0;
    let mut w = 0usize;
    while i < b.len() {
        let ml = wchar::pg_encoding_mblen(wchar::PG_UTF8, &b[i..]) as usize;
        let ml = ml.min(b.len() - i).max(1);
        let d = wchar::pg_encoding_dsplen(wchar::PG_UTF8, &b[i..]);
        w += if d < 0 { 1 } else { d as usize };
        i += ml;
    }
    w
}

/// Neutralize control characters in a server-controlled string exactly as
/// upstream psql's `pg_wcsformat` (fe_utils/mbprint.c) does, so that
/// server-controlled bytes cannot inject terminal escape sequences. This is
/// the single shared control-char neutralization applied to every string that
/// upstream feeds through `pg_wcsformat` — the headers and cells of the
/// aligned and expanded (vertical) render paths, including wrapped/multi-line
/// cells (title and footers are emitted raw here, matching upstream, which
/// does not run them through `pg_wcsformat`).
///
/// Newlines are preserved as real line breaks (the render paths split on
/// '\n'); every other control byte is rendered as inert text:
///   - '\r'                    -> "\r"
///   - tab                     -> spaces to the next multiple of 8
///   - single-byte control/DEL -> "\xNN" (uppercase hex)
///   - non-ASCII (UTF-8) control char -> "\uXXXX"
///     All other characters are copied verbatim.
fn wcsformat(s: &str) -> String {
    let b = s.as_bytes();
    let mut out = String::with_capacity(b.len());
    let mut linewidth = 0usize;
    let mut i = 0;
    while i < b.len() {
        let chlen = (wchar::pg_encoding_mblen(wchar::PG_UTF8, &b[i..]) as usize)
            .min(b.len() - i)
            .max(1);
        let w = wchar::pg_encoding_dsplen(wchar::PG_UTF8, &b[i..]);
        if chlen == 1 {
            let c = b[i];
            if c == b'\n' {
                // Newline: real line break, reset the running line width.
                out.push('\n');
                linewidth = 0;
            } else if c == b'\r' {
                out.push_str("\\r");
                linewidth += 2;
            } else if c == b'\t' {
                // Expand to the next 8-column tab stop.
                loop {
                    out.push(' ');
                    linewidth += 1;
                    if linewidth.is_multiple_of(8) {
                        break;
                    }
                }
            } else if w < 0 {
                // Other single-byte control char (incl. DEL): \xNN.
                out.push_str(&format!("\\x{c:02X}"));
                linewidth += 4;
            } else {
                out.push(c as char);
                linewidth += w as usize;
            }
        } else if w < 0 {
            // Non-ASCII control char (UTF-8): \uXXXX.
            out.push_str(&format!("\\u{:04X}", wchar::utf8_to_unicode(&b[i..])));
            linewidth += 6;
        } else {
            // All other (multibyte) chars: copy verbatim.
            out.push_str(std::str::from_utf8(&b[i..i + chlen]).unwrap_or(""));
            linewidth += w as usize;
        }
        i += chlen;
    }
    out
}

/// Apply LC_NUMERIC-style grouping to right-aligned numeric cells when
/// `\pset numericlocale on` is active (print.c format_numeric_locale).
/// Upstream psql never calls setlocale(), so in practice this is the C locale
/// (thousands_sep "," with 3-digit groups, decimal_point "."); using
/// localeconv() mirrors print.c's setDecimalLocale().
pub fn apply_numeric_locale(t: &mut Table, opt: &PrintOptions) {
    if !opt.numericlocale {
        return;
    }
    let (decimal_point, thousands_sep, groupdigits) = decimal_locale();
    for row in &mut t.cells {
        for (j, cell) in row.iter_mut().enumerate() {
            if t.aligns.get(j) != Some(&'r') {
                continue;
            }
            if let Some(v) = cell.as_mut() {
                *v = format_numeric_locale(v, &decimal_point, &thousands_sep, groupdigits);
            }
        }
    }
}

#[cfg(unix)]
fn c_string(p: *const libc::c_char) -> String {
    if p.is_null() {
        return String::new();
    }
    // SAFETY: localeconv returns NUL-terminated strings owned by libc.
    unsafe { std::ffi::CStr::from_ptr(p) }
        .to_string_lossy()
        .into_owned()
}

#[cfg(unix)]
fn decimal_locale() -> (String, String, usize) {
    // SAFETY: localeconv() returns a pointer to static lconv storage.
    unsafe {
        let lc = libc::localeconv();
        if lc.is_null() {
            return (".".into(), ",".into(), 3);
        }
        let dec = {
            let s = c_string((*lc).decimal_point);
            if s.is_empty() {
                ".".to_string()
            } else {
                s
            }
        };
        let g = if (*lc).grouping.is_null() {
            0
        } else {
            *(*lc).grouping as i32
        };
        let groupdigits = if (1..=6).contains(&g) { g as usize } else { 3 };
        let ts = {
            let s = c_string((*lc).thousands_sep);
            if !s.is_empty() {
                s
            } else if dec != "," {
                ",".to_string()
            } else {
                ".".to_string()
            }
        };
        (dec, ts, groupdigits)
    }
}

#[cfg(not(unix))]
fn decimal_locale() -> (String, String, usize) {
    (".".into(), ",".into(), 3)
}

fn format_numeric_locale(
    s: &str,
    decimal_point: &str,
    thousands_sep: &str,
    groupdigits: usize,
) -> String {
    if !s.bytes().all(|b| b"0123456789+-.eE".contains(&b)) {
        return s.to_string();
    }
    let b = s.as_bytes();
    let sign_len = usize::from(b.first().is_some_and(|c| *c == b'-' || *c == b'+'));
    let int_len = b[sign_len..]
        .iter()
        .take_while(|c| c.is_ascii_digit())
        .count();
    let mut out = String::new();
    if sign_len == 1 {
        out.push(b[0] as char);
    }
    let mut leading = int_len % groupdigits;
    if leading == 0 {
        leading = groupdigits;
    }
    for i in 0..int_len {
        if i > 0 {
            leading -= 1;
            if leading == 0 {
                out.push_str(thousands_sep);
                leading = groupdigits;
            }
        }
        out.push(b[sign_len + i] as char);
    }
    let mut i = sign_len + int_len;
    if i < b.len() && b[i] == b'.' {
        out.push_str(decimal_point);
        i += 1;
    }
    if let Ok(rest) = std::str::from_utf8(&b[i..]) {
        out.push_str(rest);
    }
    out
}

pub fn print_table(t: &Table, opt: &PrintOptions, out: &mut dyn Write) -> std::io::Result<()> {
    if opt.format == FORMAT_UNALIGNED {
        if opt.expanded == 1 {
            print_unaligned_vertical(t, opt, out)
        } else {
            print_unaligned_text(t, opt, out)
        }
    } else if opt.format == FORMAT_CSV {
        if opt.expanded == 1 {
            print_csv_vertical(t, opt, out)
        } else {
            print_csv_text(t, opt, out)
        }
    } else if opt.format == FORMAT_HTML {
        if opt.expanded == 1 {
            print_html_vertical(t, opt, out)
        } else {
            print_html_text(t, opt, out)
        }
    } else if opt.format == FORMAT_ASCIIDOC {
        if opt.expanded == 1 {
            print_asciidoc_vertical(t, opt, out)
        } else {
            print_asciidoc_text(t, opt, out)
        }
    } else if opt.format == FORMAT_LATEX {
        if opt.expanded == 1 {
            print_latex_vertical(t, opt, out)
        } else {
            print_latex_text(t, opt, out)
        }
    } else if opt.format == FORMAT_LATEX_LONGTABLE {
        if opt.expanded == 1 {
            print_latex_vertical(t, opt, out)
        } else {
            print_latex_longtable_text(t, opt, out)
        }
    } else if opt.format == FORMAT_TROFF_MS {
        if opt.expanded == 1 {
            print_troff_ms_vertical(t, opt, out)
        } else {
            print_troff_ms_text(t, opt, out)
        }
    } else if opt.expanded == 1 {
        print_aligned_vertical(t, opt, out)
    } else {
        // FORMAT_ALIGNED and FORMAT_WRAPPED both use the aligned renderer;
        // expanded == 2 (auto) is resolved inside print_aligned_text once the
        // target width is known.
        print_aligned_text(t, opt, out)
    }
}

/// _align2string (command.c): canonical name of a print format.
pub fn format_name(format: u8) -> &'static str {
    match format {
        FORMAT_UNALIGNED => "unaligned",
        FORMAT_CSV => "csv",
        FORMAT_WRAPPED => "wrapped",
        FORMAT_HTML => "html",
        FORMAT_ASCIIDOC => "asciidoc",
        FORMAT_LATEX => "latex",
        FORMAT_LATEX_LONGTABLE => "latex-longtable",
        FORMAT_TROFF_MS => "troff-ms",
        _ => "aligned",
    }
}

fn default_footer(nrows: usize) -> String {
    if nrows == 1 {
        "(1 row)".to_string()
    } else {
        format!("({nrows} rows)")
    }
}

fn footers_with_default(t: &Table, opt: &PrintOptions) -> Option<Vec<String>> {
    if let Some(fs) = &t.footers {
        if fs.is_empty() {
            None
        } else {
            Some(fs.clone())
        }
    } else if opt.default_footer {
        Some(vec![default_footer(t.cells.len())])
    } else {
        None
    }
}

fn clamp_border(b: i32) -> usize {
    match b {
        0 => 0,
        1 => 1,
        _ => 2,
    }
}

#[derive(Clone, Copy)]
struct LineRule {
    hrule: &'static str,
    leftvrule: &'static str,
    midvrule: &'static str,
    rightvrule: &'static str,
}

#[derive(Clone, Copy)]
enum Rule {
    Top = 0,
    Middle = 1,
    Bottom = 2,
    Data = 3,
}

/// printTextFormat (fe_utils/print.h + print.c): complete line-drawing style.
#[derive(Clone)]
struct TextFormat {
    name: &'static str,
    rules: [LineRule; 4],
    midvrule_nl: &'static str,
    midvrule_wrap: &'static str,
    midvrule_blank: &'static str,
    header_nl_left: &'static str,
    header_nl_right: &'static str,
    nl_left: &'static str,
    nl_right: &'static str,
    wrap_left: &'static str,
    wrap_right: &'static str,
    wrap_right_border: bool,
}

impl TextFormat {
    fn rule(&self, r: Rule) -> LineRule {
        self.rules[r as usize]
    }

    fn is_old_ascii(&self) -> bool {
        self.name == "old-ascii"
    }
}

fn ascii_format() -> TextFormat {
    let ascii_rule = LineRule {
        hrule: "-",
        leftvrule: "+",
        midvrule: "+",
        rightvrule: "+",
    };
    let data_rule = LineRule {
        hrule: "",
        leftvrule: "|",
        midvrule: "|",
        rightvrule: "|",
    };
    TextFormat {
        name: "ascii",
        rules: [ascii_rule, ascii_rule, ascii_rule, data_rule],
        midvrule_nl: "|",
        midvrule_wrap: "|",
        midvrule_blank: "|",
        header_nl_left: " ",
        header_nl_right: "+",
        nl_left: " ",
        nl_right: "+",
        wrap_left: ".",
        wrap_right: ".",
        wrap_right_border: true,
    }
}

fn old_ascii_format() -> TextFormat {
    let ascii_rule = LineRule {
        hrule: "-",
        leftvrule: "+",
        midvrule: "+",
        rightvrule: "+",
    };
    let data_rule = LineRule {
        hrule: "",
        leftvrule: "|",
        midvrule: "|",
        rightvrule: "|",
    };
    TextFormat {
        name: "old-ascii",
        rules: [ascii_rule, ascii_rule, ascii_rule, data_rule],
        midvrule_nl: ":",
        midvrule_wrap: ";",
        midvrule_blank: " ",
        header_nl_left: "+",
        header_nl_right: " ",
        nl_left: " ",
        nl_right: " ",
        wrap_left: " ",
        wrap_right: " ",
        wrap_right_border: false,
    }
}

/// refresh_utf8format (print.c): build the unicode style from the three
/// unicode_*_linestyle settings (single=0, double=1).
fn unicode_format(opt: &PrintOptions) -> TextFormat {
    let b = usize::from(opt.unicode_border_linestyle == "double");
    let c = usize::from(opt.unicode_column_linestyle == "double");
    let h = usize::from(opt.unicode_header_linestyle == "double");

    const ROW_HORIZONTAL: [&str; 2] = ["\u{2500}", "\u{2550}"];
    const ROW_VERTICAL_AND_RIGHT: [[&str; 2]; 2] =
        [["\u{251c}", "\u{255f}"], ["\u{255e}", "\u{2560}"]];
    const ROW_VERTICAL_AND_LEFT: [[&str; 2]; 2] =
        [["\u{2524}", "\u{2562}"], ["\u{2561}", "\u{2563}"]];
    const COLUMN_VERTICAL: [&str; 2] = ["\u{2502}", "\u{2551}"];
    const COLUMN_VERTICAL_AND_HORIZONTAL: [[&str; 2]; 2] =
        [["\u{253c}", "\u{256a}"], ["\u{256b}", "\u{256c}"]];
    const COLUMN_UP_AND_HORIZONTAL: [[&str; 2]; 2] =
        [["\u{2534}", "\u{2567}"], ["\u{2568}", "\u{2569}"]];
    const COLUMN_DOWN_AND_HORIZONTAL: [[&str; 2]; 2] =
        [["\u{252c}", "\u{2564}"], ["\u{2565}", "\u{2566}"]];
    const BORDER_UP_AND_RIGHT: [&str; 2] = ["\u{2514}", "\u{255a}"];
    const BORDER_VERTICAL: [&str; 2] = ["\u{2502}", "\u{2551}"];
    const BORDER_DOWN_AND_RIGHT: [&str; 2] = ["\u{250c}", "\u{2554}"];
    const BORDER_HORIZONTAL: [&str; 2] = ["\u{2500}", "\u{2550}"];
    const BORDER_DOWN_AND_LEFT: [&str; 2] = ["\u{2510}", "\u{2557}"];
    const BORDER_LEFT_AND_RIGHT: [&str; 2] = ["\u{2518}", "\u{255d}"];

    let top = LineRule {
        hrule: BORDER_HORIZONTAL[b],
        leftvrule: BORDER_DOWN_AND_RIGHT[b],
        midvrule: COLUMN_DOWN_AND_HORIZONTAL[c][b],
        rightvrule: BORDER_DOWN_AND_LEFT[b],
    };
    let middle = LineRule {
        hrule: ROW_HORIZONTAL[h],
        leftvrule: ROW_VERTICAL_AND_RIGHT[h][b],
        midvrule: COLUMN_VERTICAL_AND_HORIZONTAL[c][h],
        rightvrule: ROW_VERTICAL_AND_LEFT[h][b],
    };
    let bottom = LineRule {
        hrule: BORDER_HORIZONTAL[b],
        leftvrule: BORDER_UP_AND_RIGHT[b],
        midvrule: COLUMN_UP_AND_HORIZONTAL[c][b],
        rightvrule: BORDER_LEFT_AND_RIGHT[b],
    };
    let data = LineRule {
        hrule: "",
        leftvrule: BORDER_VERTICAL[b],
        midvrule: COLUMN_VERTICAL[c],
        rightvrule: BORDER_VERTICAL[b],
    };
    TextFormat {
        name: "unicode",
        rules: [top, middle, bottom, data],
        midvrule_nl: COLUMN_VERTICAL[c],
        midvrule_wrap: COLUMN_VERTICAL[c],
        midvrule_blank: COLUMN_VERTICAL[c],
        header_nl_left: " ",
        header_nl_right: "\u{21b5}",
        nl_left: " ",
        nl_right: "\u{21b5}",
        wrap_left: "\u{2026}",
        wrap_right: "\u{2026}",
        wrap_right_border: true,
    }
}

fn get_line_style(opt: &PrintOptions) -> TextFormat {
    match opt.linestyle.as_str() {
        "old-ascii" => old_ascii_format(),
        "unicode" => unicode_format(opt),
        _ => ascii_format(),
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum XheaderWidth {
    Full,
    Column,
    Page,
    Exact(i32),
}

fn xheader_width(opt: &PrintOptions) -> XheaderWidth {
    match opt.xheader_width.as_str() {
        "column" => XheaderWidth::Column,
        "page" => XheaderWidth::Page,
        "full" => XheaderWidth::Full,
        s => match s.parse::<i32>() {
            Ok(n) => XheaderWidth::Exact(n),
            Err(_) => XheaderWidth::Full,
        },
    }
}

#[derive(Clone)]
struct FmtLine {
    text: String,
    width: usize,
}

/// pg_wcsformat: split a string into display lines (newlines) and neutralize
/// control chars per line.
fn fmt_cell(s: &str) -> Vec<FmtLine> {
    let formatted = wcsformat(s);
    formatted
        .split('\n')
        .map(|line| FmtLine {
            text: line.to_string(),
            width: dsplen(line),
        })
        .collect()
}

fn max_line_width(s: &str) -> usize {
    let formatted = wcsformat(s);
    formatted.split('\n').map(dsplen).max().unwrap_or(0)
}

/// strlen_max_width (print.c): byte distance up to target_width display
/// columns, and the display width actually consumed. A first character wider
/// than target_width is still consumed whole.
fn strlen_max_width(s: &str, target_width: usize) -> (usize, usize) {
    let b = s.as_bytes();
    let mut i = 0usize;
    let mut curr = 0usize;
    while i < b.len() {
        let ml = (wchar::pg_encoding_mblen(wchar::PG_UTF8, &b[i..]) as usize)
            .min(b.len() - i)
            .max(1);
        let d = wchar::pg_encoding_dsplen(wchar::PG_UTF8, &b[i..]);
        let cw = if d < 0 { 1usize } else { d as usize };
        if target_width < curr + cw && curr != 0 {
            break;
        }
        curr += cw;
        i += ml;
    }
    (i, curr)
}

/// print.c's _print_horizontal_line.
fn horizontal_line(
    rule: LineRule,
    widths: &[usize],
    border: usize,
    out: &mut dyn Write,
) -> std::io::Result<()> {
    if border == 1 {
        out.write_all(rule.hrule.as_bytes())?;
    } else if border == 2 {
        out.write_all(rule.leftvrule.as_bytes())?;
        out.write_all(rule.hrule.as_bytes())?;
    }
    let ncolumns = widths.len();
    for (i, w) in widths.iter().enumerate() {
        for _ in 0..*w {
            out.write_all(rule.hrule.as_bytes())?;
        }
        if i + 1 < ncolumns {
            if border == 0 {
                out.write_all(b" ")?;
            } else {
                out.write_all(rule.hrule.as_bytes())?;
                out.write_all(rule.midvrule.as_bytes())?;
                out.write_all(rule.hrule.as_bytes())?;
            }
        }
    }
    if border == 2 {
        out.write_all(rule.hrule.as_bytes())?;
        out.write_all(rule.rightvrule.as_bytes())?;
    } else if border == 1 {
        out.write_all(rule.hrule.as_bytes())?;
    }
    out.write_all(b"\n")
}

fn border_base_width(ncols: usize, border: usize) -> usize {
    match border {
        0 => ncols,
        1 => ncols * 3 - usize::from(ncols > 0),
        _ => ncols * 3 + 1,
    }
}

fn print_aligned_text(t: &Table, opt: &PrintOptions, out: &mut dyn Write) -> std::io::Result<()> {
    let ncols = t.headers.len();
    let border = clamp_border(opt.border);
    let format = get_line_style(opt);
    let dformat = format.rule(Rule::Data);
    let tuples_only = opt.tuples_only;

    // Neutralize control chars in server-controlled headers and cells exactly
    // as upstream pg_wcsformat does, before computing widths.
    let header_lines: Vec<Vec<FmtLine>> = t.headers.iter().map(|h| fmt_cell(h)).collect();
    let resolved: Vec<Vec<String>> = t
        .cells
        .iter()
        .map(|row| {
            (0..ncols)
                .map(|j| {
                    wcsformat(
                        row.get(j)
                            .and_then(|c| c.as_deref())
                            .unwrap_or(&opt.null_string),
                    )
                })
                .collect()
        })
        .collect();
    let row_lines: Vec<Vec<Vec<FmtLine>>> = resolved
        .iter()
        .map(|row| row.iter().map(|c| fmt_cell(c)).collect())
        .collect();

    let mut width_header: Vec<usize> = vec![0; ncols];
    let mut max_width: Vec<usize> = vec![0; ncols];
    let mut width_average: Vec<usize> = vec![0; ncols];
    for j in 0..ncols {
        let hw = header_lines[j].iter().map(|l| l.width).max().unwrap_or(0);
        width_header[j] = hw;
        max_width[j] = hw;
    }
    for row in &row_lines {
        for (j, cell) in row.iter().enumerate() {
            let w = cell.iter().map(|l| l.width).max().unwrap_or(0);
            max_width[j] = max_width[j].max(w);
            width_average[j] += w;
        }
    }
    let nrows = row_lines.len();
    if nrows != 0 {
        for v in &mut width_average {
            *v /= nrows;
        }
    }

    let base = border_base_width(ncols, border);
    let mut width_total = base + max_width.iter().sum::<usize>();
    let total_header_width = base + width_header.iter().sum::<usize>();

    // Default word wrap to the full width, i.e. no word wrap.
    let mut width_wrap = max_width.clone();

    // Target output width: \pset columns (env COLUMNS/ioctl only apply to a
    // terminal; the port has no pager and tests are non-tty).
    let output_columns: usize = if opt.columns > 0 {
        opt.columns as usize
    } else {
        0
    };

    if opt.format == FORMAT_WRAPPED {
        if output_columns > 0 && output_columns >= total_header_width {
            while width_total > output_columns {
                let mut max_ratio = 0.0f64;
                let mut worst_col: Option<usize> = None;
                for i in 0..ncols {
                    if width_average[i] != 0 && width_wrap[i] > width_header[i] {
                        let ratio = width_wrap[i] as f64 / width_average[i] as f64
                            + max_width[i] as f64 * 0.01;
                        if ratio > max_ratio {
                            max_ratio = ratio;
                            worst_col = Some(i);
                        }
                    }
                }
                let Some(worst) = worst_col else {
                    break;
                };
                width_wrap[worst] -= 1;
                width_total -= 1;
            }
        }
    }

    // expanded == 2 (auto): escape to vertical mode if the natural width
    // exceeds \pset columns (print.c print_aligned_text).
    if opt.expanded == 2
        && output_columns > 0
        && ncols > 1
        && (output_columns < total_header_width || output_columns < width_total)
    {
        return print_aligned_vertical(t, opt, out);
    }

    // Title.
    if let Some(title) = &t.title {
        if !tuples_only {
            let tw = max_line_width(title);
            if tw >= width_total {
                writeln!(out, "{title}")?;
            } else {
                let lpad = (width_total - tw) / 2;
                writeln!(out, "{}{}", " ".repeat(lpad), title)?;
            }
        }
    }

    if !tuples_only {
        if border == 2 {
            horizontal_line(format.rule(Rule::Top), &width_wrap, border, out)?;
        }

        let mut more_col_wrapping = ncols;
        let mut curr_nl_line = 0usize;
        let mut header_done = vec![false; ncols];
        while more_col_wrapping > 0 {
            if border == 2 {
                out.write_all(dformat.leftvrule.as_bytes())?;
            }
            for i in 0..ncols {
                if border != 0 || (!format.wrap_right_border && i > 0) {
                    out.write_all(if curr_nl_line != 0 {
                        format.header_nl_left.as_bytes()
                    } else {
                        b" "
                    })?;
                }
                if !header_done[i] {
                    let this_line = &header_lines[i][curr_nl_line];
                    let nbspace = width_wrap[i].saturating_sub(this_line.width);
                    out.write_all(" ".repeat(nbspace / 2).as_bytes())?;
                    out.write_all(this_line.text.as_bytes())?;
                    out.write_all(" ".repeat((nbspace + 1) / 2).as_bytes())?;
                    if curr_nl_line + 1 >= header_lines[i].len() {
                        more_col_wrapping -= 1;
                        header_done[i] = true;
                    }
                } else {
                    out.write_all(" ".repeat(width_wrap[i]).as_bytes())?;
                }
                if border != 0 || format.wrap_right_border {
                    out.write_all(if !header_done[i] {
                        format.header_nl_right.as_bytes()
                    } else {
                        b" "
                    })?;
                }
                if border != 0 && i + 1 < ncols {
                    out.write_all(dformat.midvrule.as_bytes())?;
                }
            }
            curr_nl_line += 1;
            if border == 2 {
                out.write_all(dformat.rightvrule.as_bytes())?;
            }
            out.write_all(b"\n")?;
        }

        horizontal_line(format.rule(Rule::Middle), &width_wrap, border, out)?;
    }

    // Data rows.
    for row in &row_lines {
        let mut curr_nl_line: Vec<usize> = vec![0; ncols];
        let mut bytes_output: Vec<usize> = vec![0; ncols];
        let mut wrap: Vec<Option<Wrap>> = vec![None; ncols];
        loop {
            let mut more_lines = false;
            if border == 2 {
                out.write_all(dformat.leftvrule.as_bytes())?;
            }
            for j in 0..ncols {
                let right = t.aligns.get(j) == Some(&'r');
                let finalspaces = border == 2 || (ncols > 0 && j + 1 < ncols);
                let mut chars_to_output = width_wrap[j];

                if border != 0 {
                    match wrap[j] {
                        Some(Wrap::Wrap) => out.write_all(format.wrap_left.as_bytes())?,
                        Some(Wrap::Newline) => out.write_all(format.nl_left.as_bytes())?,
                        None => out.write_all(b" ")?,
                    }
                }

                let lines = &row[j];
                if curr_nl_line[j] >= lines.len() {
                    if finalspaces {
                        out.write_all(" ".repeat(chars_to_output).as_bytes())?;
                    }
                } else {
                    let line = &lines[curr_nl_line[j]];
                    let offset = bytes_output[j];
                    let remainder = &line.text[offset..];
                    let (bytes_to_output, consumed) = strlen_max_width(remainder, chars_to_output);
                    chars_to_output = if consumed > width_wrap[j] {
                        width_wrap[j]
                    } else {
                        consumed
                    };
                    if right {
                        out.write_all(
                            " ".repeat(width_wrap[j].saturating_sub(chars_to_output))
                                .as_bytes(),
                        )?;
                        out.write_all(&remainder.as_bytes()[..bytes_to_output])?;
                    } else {
                        out.write_all(&remainder.as_bytes()[..bytes_to_output])?;
                    }
                    bytes_output[j] += bytes_to_output;
                    if bytes_output[j] < line.text.len() {
                        more_lines = true;
                    } else {
                        curr_nl_line[j] += 1;
                        if curr_nl_line[j] < lines.len() {
                            more_lines = true;
                        }
                        bytes_output[j] = 0;
                    }
                }

                // Determine next line's wrap status for this column.
                wrap[j] = None;
                if curr_nl_line[j] < lines.len() {
                    if bytes_output[j] != 0 {
                        wrap[j] = Some(Wrap::Wrap);
                    } else if curr_nl_line[j] != 0 {
                        wrap[j] = Some(Wrap::Newline);
                    }
                }

                if !right && (finalspaces || wrap[j].is_some()) {
                    out.write_all(
                        " ".repeat(width_wrap[j].saturating_sub(chars_to_output))
                            .as_bytes(),
                    )?;
                }

                match wrap[j] {
                    Some(Wrap::Wrap) => out.write_all(format.wrap_right.as_bytes())?,
                    Some(Wrap::Newline) => out.write_all(format.nl_right.as_bytes())?,
                    None => {
                        if border == 2 || (ncols > 0 && j + 1 < ncols) {
                            out.write_all(b" ")?;
                        }
                    }
                }

                if border != 0 && ncols > 0 && j + 1 < ncols {
                    let next_wrap = wrap[j + 1];
                    if next_wrap == Some(Wrap::Wrap) {
                        out.write_all(format.midvrule_wrap.as_bytes())?;
                    } else if next_wrap == Some(Wrap::Newline) {
                        out.write_all(format.midvrule_nl.as_bytes())?;
                    } else if curr_nl_line[j + 1] >= row_lines_first_len(row, j + 1) {
                        out.write_all(format.midvrule_blank.as_bytes())?;
                    } else {
                        out.write_all(dformat.midvrule.as_bytes())?;
                    }
                }
            }
            if border == 2 {
                out.write_all(dformat.rightvrule.as_bytes())?;
            }
            out.write_all(b"\n")?;
            if !more_lines {
                break;
            }
        }
    }

    if border == 2 {
        horizontal_line(format.rule(Rule::Bottom), &width_wrap, border, out)?;
    }
    if !tuples_only {
        if let Some(fs) = footers_with_default(t, opt) {
            for f in fs {
                writeln!(out, "{f}")?;
            }
        }
    }
    writeln!(out)?;
    Ok(())
}

// Helper used by the divider blank check: whether the next column still has
// a line at this index (the current row's formatted lines).
fn row_lines_first_len(row: &[Vec<FmtLine>], j: usize) -> usize {
    row.get(j).map(|l| l.len()).unwrap_or(0)
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Wrap {
    Wrap,
    Newline,
}

/// print_aligned_vertical_line.
#[allow(clippy::too_many_arguments)]
fn aligned_vertical_record_line(
    rule: LineRule,
    border: usize,
    xwidth: XheaderWidth,
    output_columns: usize,
    record: Option<usize>,
    hwidth: usize,
    dwidth_in: usize,
    out: &mut dyn Write,
) -> std::io::Result<()> {
    let mut line = String::new();
    let mut reclen: i64;
    let mut dwidth = dwidth_in;
    if border == 2 {
        line.push_str(rule.leftvrule);
        line.push_str(rule.hrule);
    } else if border == 1 {
        line.push_str(rule.hrule);
    }
    match record {
        Some(n) if border == 0 => {
            let text = format!("* Record {n}");
            reclen = text.len() as i64;
            line.push_str(&text);
        }
        Some(n) => {
            let text = format!("[ RECORD {n} ]");
            reclen = text.len() as i64;
            line.push_str(&text);
        }
        None => reclen = 0,
    }
    if border != 2 {
        reclen += 1;
    }
    if reclen < 0 {
        reclen = 0;
    }
    let mut i = reclen;
    while i < hwidth as i64 {
        line.push_str(if border > 0 { rule.hrule } else { " " });
        i += 1;
    }
    reclen -= hwidth as i64;

    if border > 0 {
        if reclen <= 0 {
            line.push_str(rule.hrule);
        }
        reclen -= 1;
        if reclen <= 0 {
            if xwidth == XheaderWidth::Column {
                line.push_str(rule.rightvrule);
            } else {
                line.push_str(rule.midvrule);
            }
        }
        reclen -= 1;
        if reclen <= 0 && xwidth != XheaderWidth::Column {
            line.push_str(rule.hrule);
        }
        reclen -= 1;
    } else if reclen <= 0 {
        line.push(' ');
        reclen -= 1;
    } else {
        reclen -= 1;
    }

    if xwidth != XheaderWidth::Column {
        if matches!(xwidth, XheaderWidth::Page | XheaderWidth::Exact(_)) {
            let output_columns = match xwidth {
                XheaderWidth::Exact(w) => w.max(0) as usize,
                _ => output_columns,
            };
            if output_columns > 0 {
                let avail = match border {
                    0 => (output_columns as i64 - hwidth as i64).max(0),
                    1 => (output_columns as i64 - hwidth as i64 - 3).max(0),
                    _ => (output_columns as i64 - hwidth as i64 - 7).max(0),
                };
                dwidth = dwidth.min(avail as usize);
            }
        }
        if reclen < 0 {
            reclen = 0;
        }
        if (dwidth as i64) < reclen {
            dwidth = reclen as usize;
        }
        let mut i = reclen;
        while i < dwidth as i64 {
            line.push_str(if border > 0 { rule.hrule } else { " " });
            i += 1;
        }
        if border == 2 {
            line.push_str(rule.hrule);
            line.push_str(rule.rightvrule);
        }
    }
    writeln!(out, "{line}")
}

fn print_aligned_vertical(
    t: &Table,
    opt: &PrintOptions,
    out: &mut dyn Write,
) -> std::io::Result<()> {
    let ncols = t.headers.len();
    let border = clamp_border(opt.border);
    let format = get_line_style(opt);
    let dformat = format.rule(Rule::Data);
    let tuples_only = opt.tuples_only;
    let xwidth = xheader_width(opt);

    let header_lines: Vec<Vec<FmtLine>> = t.headers.iter().map(|h| fmt_cell(h)).collect();
    let resolved: Vec<Vec<String>> = t
        .cells
        .iter()
        .map(|row| {
            (0..ncols)
                .map(|j| {
                    wcsformat(
                        row.get(j)
                            .and_then(|c| c.as_deref())
                            .unwrap_or(&opt.null_string),
                    )
                })
                .collect()
        })
        .collect();
    let row_lines: Vec<Vec<Vec<FmtLine>>> = resolved
        .iter()
        .map(|row| row.iter().map(|c| fmt_cell(c)).collect())
        .collect();

    let hmultiline = header_lines.iter().any(|l| l.len() > 1);
    let mut dmultiline = row_lines.iter().flat_map(|r| r.iter()).any(|l| l.len() > 1);

    if t.cells.is_empty() {
        if !tuples_only {
            if let Some(fs) = footers_with_default(t, opt) {
                for f in fs {
                    writeln!(out, "{f}")?;
                }
            }
        }
        writeln!(out)?;
        return Ok(());
    }

    let hwidth = header_lines
        .iter()
        .flat_map(|l| l.iter())
        .map(|l| l.width)
        .max()
        .unwrap_or(0);
    let mut dwidth = row_lines
        .iter()
        .flat_map(|r| r.iter())
        .flat_map(|l| l.iter())
        .map(|l| l.width)
        .max()
        .unwrap_or(0);

    if !tuples_only {
        if let Some(title) = &t.title {
            writeln!(out, "{title}")?;
        }
    }

    let output_columns: usize = if opt.columns > 0 {
        opt.columns as usize
    } else {
        0
    };

    if opt.format == FORMAT_WRAPPED || opt.format == FORMAT_ALIGNED {
        let mut swidth: usize;
        let mut rwidth: usize = 0;
        if border == 0 {
            swidth = 1;
            if hmultiline {
                swidth += 1;
            }
        } else if border == 1 {
            swidth = 3;
            if hmultiline && format.is_old_ascii() {
                swidth += 1;
            }
        } else {
            swidth = 7;
        }
        if dmultiline && border < 2 && !format.is_old_ascii() {
            swidth += 1;
        }
        if !tuples_only {
            if !resolved.is_empty() {
                rwidth = resolved.len().to_string().len();
            }
            rwidth += match border {
                0 => 9,
                1 => 12,
                _ => 15,
            };
        }
        loop {
            let mut width = hwidth + swidth + dwidth;
            if width < rwidth {
                width = rwidth;
            }
            let newdwidth: usize;
            if opt.format == FORMAT_WRAPPED && output_columns > 0 {
                let mut min_width = hwidth + swidth + 3;
                if min_width < rwidth {
                    min_width = rwidth;
                }
                if output_columns >= width {
                    newdwidth = width - hwidth - swidth;
                } else if output_columns < min_width {
                    newdwidth = min_width - hwidth - swidth;
                } else {
                    newdwidth = output_columns - hwidth - swidth;
                }
            } else {
                newdwidth = width - hwidth - swidth;
            }
            if newdwidth < dwidth && !dmultiline && border < 2 && !format.is_old_ascii() {
                dmultiline = true;
                swidth += 1;
            } else {
                dwidth = newdwidth;
                break;
            }
        }
    }

    for (ri, row_lines_row) in row_lines.iter().enumerate() {
        let pos = if ri == 0 { Rule::Top } else { Rule::Middle };
        let rule = format.rule(pos);
        let lhwidth = if border < 2 && hmultiline && format.is_old_ascii() {
            hwidth + 1
        } else {
            hwidth
        };
        if !tuples_only {
            aligned_vertical_record_line(
                rule,
                border,
                xwidth,
                output_columns,
                Some(ri + 1),
                lhwidth,
                dwidth,
                out,
            )?;
        } else if ri != 0 || border == 2 {
            aligned_vertical_record_line(
                rule,
                border,
                xwidth,
                output_columns,
                None,
                lhwidth,
                dwidth,
                out,
            )?;
        }
        for j in 0..ncols {
            let hlines = &header_lines[j];
            let dlines = &row_lines_row[j];
            let mut hline = 0usize;
            let mut dline = 0usize;
            let mut hcomplete = false;
            let mut dcomplete = false;
            let mut offset = 0usize;
            let mut chars_to_output: i64 = if dlines.is_empty() {
                0
            } else {
                dlines[0].width as i64
            };
            while !dcomplete || !hcomplete {
                if border == 2 {
                    out.write_all(dformat.leftvrule.as_bytes())?;
                }
                // Header (never wrapped, only newlines).
                if !hcomplete {
                    let mut target_width = hwidth;
                    if border == 2 || (hmultiline && format.is_old_ascii()) {
                        out.write_all(if hline != 0 {
                            format.header_nl_left.as_bytes()
                        } else {
                            b" "
                        })?;
                    }
                    let htext = &hlines[hline].text;
                    let (_hb, consumed) = strlen_max_width(htext, target_width);
                    target_width = consumed;
                    out.write_all(htext.as_bytes())?;
                    let spacer = hwidth.saturating_sub(target_width);
                    if spacer > 0 {
                        out.write_all(" ".repeat(spacer).as_bytes())?;
                    }
                    if hline + 1 < hlines.len() {
                        if border > 0 || (hmultiline && !format.is_old_ascii()) {
                            out.write_all(format.header_nl_right.as_bytes())?;
                        }
                        hline += 1;
                    } else {
                        if border > 0 || (hmultiline && !format.is_old_ascii()) {
                            out.write_all(b" ")?;
                        }
                        hcomplete = true;
                    }
                } else {
                    let mut swidth = hwidth + border;
                    if border < 2 && hmultiline && format.is_old_ascii() {
                        swidth += 1;
                    }
                    if border == 0 && !format.is_old_ascii() && hmultiline {
                        swidth += 1;
                    }
                    out.write_all(" ".repeat(swidth).as_bytes())?;
                }

                // Separator.
                if border > 0 {
                    if offset != 0 {
                        out.write_all(format.midvrule_wrap.as_bytes())?;
                    } else if dline == 0 {
                        out.write_all(dformat.midvrule.as_bytes())?;
                    } else {
                        out.write_all(format.midvrule_nl.as_bytes())?;
                    }
                }

                // Data.
                if !dcomplete {
                    let mut target_width = dwidth;
                    let mut swidth: i64 = dwidth as i64;
                    out.write_all(if offset == 0 {
                        b" "
                    } else {
                        format.wrap_left.as_bytes()
                    })?;
                    let line = &dlines[dline];
                    let remainder = &line.text[offset..];
                    let (bytes_to_output, consumed) = strlen_max_width(remainder, target_width);
                    target_width = consumed;
                    out.write_all(&remainder.as_bytes()[..bytes_to_output])?;
                    chars_to_output -= target_width as i64;
                    offset += bytes_to_output;
                    swidth -= target_width as i64;

                    if chars_to_output != 0 {
                        if border > 1 || (dmultiline && !format.is_old_ascii()) {
                            if swidth > 0 {
                                out.write_all(" ".repeat(swidth as usize).as_bytes())?;
                            }
                            out.write_all(format.wrap_right.as_bytes())?;
                        }
                    } else if dline + 1 < dlines.len() {
                        if border > 1 || (dmultiline && !format.is_old_ascii()) {
                            if swidth > 0 {
                                out.write_all(" ".repeat(swidth as usize).as_bytes())?;
                            }
                            out.write_all(format.nl_right.as_bytes())?;
                        }
                        dline += 1;
                        offset = 0;
                        chars_to_output = dlines[dline].width as i64;
                    } else {
                        if border > 1 {
                            if swidth > 0 {
                                out.write_all(" ".repeat(swidth as usize).as_bytes())?;
                            }
                            out.write_all(b" ")?;
                        }
                        dcomplete = true;
                    }

                    if border == 2 {
                        out.write_all(dformat.rightvrule.as_bytes())?;
                    }
                    out.write_all(b"\n")?;
                } else if border < 2 {
                    out.write_all(b"\n")?;
                } else {
                    out.write_all(" ".repeat(dwidth).as_bytes())?;
                    out.write_all(b"  ")?;
                    out.write_all(dformat.rightvrule.as_bytes())?;
                    out.write_all(b"\n")?;
                }
            }
        }
    }

    if border == 2 {
        aligned_vertical_record_line(
            format.rule(Rule::Bottom),
            border,
            xwidth,
            output_columns,
            None,
            hwidth,
            dwidth,
            out,
        )?;
    }
    if !tuples_only {
        if let Some(fs) = &t.footers {
            if !fs.is_empty() {
                if border < 2 {
                    writeln!(out)?;
                }
                for f in fs {
                    writeln!(out, "{f}")?;
                }
            }
        }
    }
    writeln!(out)?;
    Ok(())
}

fn print_unaligned_text(t: &Table, opt: &PrintOptions, out: &mut dyn Write) -> std::io::Result<()> {
    let recordsep = opt.record_sep();
    let fieldsep = opt.field_sep();
    let mut need_recordsep = false;
    if !opt.tuples_only {
        if let Some(title) = &t.title {
            write!(out, "{title}{recordsep}")?;
        }
        for (j, h) in t.headers.iter().enumerate() {
            if j > 0 {
                write!(out, "{fieldsep}")?;
            }
            write!(out, "{h}")?;
        }
        need_recordsep = true;
    }
    for row in &t.cells {
        if need_recordsep {
            write!(out, "{recordsep}")?;
        }
        for (j, c) in row.iter().enumerate() {
            if j > 0 {
                write!(out, "{fieldsep}")?;
            }
            let v = c.as_deref().unwrap_or(&opt.null_string);
            write!(out, "{v}")?;
        }
        need_recordsep = true;
    }
    if !opt.tuples_only {
        if let Some(fs) = footers_with_default(t, opt) {
            for f in fs {
                if need_recordsep {
                    write!(out, "{recordsep}")?;
                }
                write!(out, "{f}")?;
                need_recordsep = true;
            }
        }
    }
    if need_recordsep {
        if opt.recordsep_zero {
            out.write_all(b"\0")?;
        } else {
            out.write_all(b"\n")?;
        }
    }
    Ok(())
}

fn print_unaligned_vertical(
    t: &Table,
    opt: &PrintOptions,
    out: &mut dyn Write,
) -> std::io::Result<()> {
    let recordsep = opt.record_sep();
    let fieldsep = opt.field_sep();
    let ncols = t.headers.len();
    let mut need_recordsep = false;
    if !opt.tuples_only {
        if let Some(title) = &t.title {
            write!(out, "{title}")?;
            need_recordsep = true;
        }
    }
    for row in &t.cells {
        for (j, c) in row.iter().enumerate() {
            if need_recordsep {
                write!(out, "{recordsep}{recordsep}")?;
                need_recordsep = false;
            }
            let h = t.headers.get(j).map(|s| s.as_str()).unwrap_or("");
            let v = c.as_deref().unwrap_or(&opt.null_string);
            write!(out, "{h}{fieldsep}{v}")?;
            if j + 1 < ncols {
                write!(out, "{recordsep}")?;
            } else {
                need_recordsep = true;
            }
        }
    }
    if !opt.tuples_only {
        if let Some(fs) = &t.footers {
            if !fs.is_empty() {
                write!(out, "{recordsep}")?;
                for f in fs {
                    write!(out, "{recordsep}{f}")?;
                }
            }
        }
    }
    if need_recordsep {
        if opt.recordsep_zero {
            out.write_all(b"\0")?;
        } else {
            out.write_all(b"\n")?;
        }
    }
    Ok(())
}

fn csv_sep(opt: &PrintOptions) -> u8 {
    opt.csv_fieldsep.as_bytes().first().copied().unwrap_or(b',')
}

/// csv_escaped_print (print.c): wrap in double quotes and double any inner
/// double quote. CR/LF are emitted verbatim inside the quotes.
fn csv_escaped_print(s: &str, out: &mut dyn Write) -> std::io::Result<()> {
    out.write_all(b"\"")?;
    for b in s.as_bytes() {
        if *b == b'"' {
            out.write_all(b"\"\"")?;
        } else {
            out.write_all(&[*b])?;
        }
    }
    out.write_all(b"\"")
}

/// csv_print_field (print.c): quote only when needed for CSV/COPY safety.
fn csv_print_field(s: &str, sep: u8, out: &mut dyn Write) -> std::io::Result<()> {
    let needs_quote = s.as_bytes().contains(&sep)
        || s.bytes().any(|b| b == b'\r' || b == b'\n' || b == b'"')
        || s == "\\."
        || sep == b'\\'
        || sep == b'.';
    if needs_quote {
        csv_escaped_print(s, out)
    } else {
        out.write_all(s.as_bytes())
    }
}

/// print_csv_text (print.c): title/footer are never printed, header prints
/// unless tuples-only, and lines end in '\n' regardless of recordsep.
fn print_csv_text(t: &Table, opt: &PrintOptions, out: &mut dyn Write) -> std::io::Result<()> {
    let sep = csv_sep(opt);
    if !opt.tuples_only {
        for (j, h) in t.headers.iter().enumerate() {
            if j > 0 {
                out.write_all(&[sep])?;
            }
            csv_print_field(h, sep, out)?;
        }
        out.write_all(b"\n")?;
    }
    let ncols = t.headers.len();
    for row in &t.cells {
        for j in 0..ncols {
            if j > 0 {
                out.write_all(&[sep])?;
            }
            let v = row
                .get(j)
                .and_then(|c| c.as_deref())
                .unwrap_or(&opt.null_string);
            csv_print_field(v, sep, out)?;
        }
        if ncols > 0 {
            out.write_all(b"\n")?;
        }
    }
    Ok(())
}

/// print_csv_vertical (print.c): one "header<sep>value\n" line per cell;
/// tuples-only and expanded-auto do not change it.
fn print_csv_vertical(t: &Table, opt: &PrintOptions, out: &mut dyn Write) -> std::io::Result<()> {
    let sep = csv_sep(opt);
    let ncols = t.headers.len();
    if ncols == 0 {
        return Ok(());
    }
    for row in &t.cells {
        for j in 0..ncols {
            let h = t.headers.get(j).map(|s| s.as_str()).unwrap_or("");
            csv_print_field(h, sep, out)?;
            out.write_all(&[sep])?;
            let v = row
                .get(j)
                .and_then(|c| c.as_deref())
                .unwrap_or(&opt.null_string);
            csv_print_field(v, sep, out)?;
            out.write_all(b"\n")?;
        }
    }
    Ok(())
}

/// html_escaped_print (fe_utils/print.c): escape HTML metacharacters,
/// render newlines as `<br />\n`, and protect leading spaces (for EXPLAIN
/// indentation) as `&nbsp;`. All other bytes, including UTF-8 and control
/// bytes, are copied verbatim like C's `fputc` default branch.
fn html_escaped_print(s: &str, out: &mut dyn Write) -> std::io::Result<()> {
    let mut leading_space = true;
    for &b in s.as_bytes() {
        match b {
            b'&' => out.write_all(b"&amp;")?,
            b'<' => out.write_all(b"&lt;")?,
            b'>' => out.write_all(b"&gt;")?,
            b'\n' => out.write_all(b"<br />\n")?,
            b'"' => out.write_all(b"&quot;")?,
            b' ' => {
                // Protect leading space, for EXPLAIN output.
                if leading_space {
                    out.write_all(b"&nbsp;")?;
                } else {
                    out.write_all(b" ")?;
                }
            }
            _ => out.write_all(&[b])?,
        }
        if b != b' ' {
            leading_space = false;
        }
    }
    Ok(())
}

/// C print_html_*'s "is string only whitespace?" test: strspn(s, " \t") ==
/// strlen(s), i.e. the string is empty or consists only of ASCII spaces/tabs.
fn is_blank_ascii_ws(s: &str) -> bool {
    s.bytes().all(|b| b == b' ' || b == b'\t')
}

fn html_print_cell(s: &str, out: &mut dyn Write) -> std::io::Result<()> {
    if is_blank_ascii_ws(s) {
        out.write_all(b"&nbsp; ")
    } else {
        html_escaped_print(s, out)
    }
}

fn html_start_table(opt: &PrintOptions, out: &mut dyn Write) -> std::io::Result<()> {
    // C stores border in an unsigned short and prints it with %d.
    let border = opt.border as u16;
    match &opt.tableattr {
        Some(attr) => writeln!(out, "<table border=\"{border}\" {attr}>"),
        None => writeln!(out, "<table border=\"{border}\">"),
    }
}

fn html_title_and_caption(
    t: &Table,
    opt: &PrintOptions,
    out: &mut dyn Write,
) -> std::io::Result<()> {
    if !opt.tuples_only {
        if let Some(title) = &t.title {
            out.write_all(b"  <caption>")?;
            html_escaped_print(title, out)?;
            out.write_all(b"</caption>\n")?;
        }
    }
    Ok(())
}

fn html_footer_block(footers: &[String], out: &mut dyn Write) -> std::io::Result<()> {
    out.write_all(b"<p>")?;
    for f in footers {
        html_escaped_print(f, out)?;
        out.write_all(b"<br />\n")?;
    }
    out.write_all(b"</p>")
}

/// print_html_text (fe_utils/print.c).
fn print_html_text(t: &Table, opt: &PrintOptions, out: &mut dyn Write) -> std::io::Result<()> {
    let ncols = t.headers.len();
    html_start_table(opt, out)?;
    html_title_and_caption(t, opt, out)?;
    if !opt.tuples_only {
        out.write_all(b"  <tr>\n")?;
        for h in &t.headers {
            out.write_all(b"    <th align=\"center\">")?;
            html_escaped_print(h, out)?;
            out.write_all(b"</th>\n")?;
        }
        out.write_all(b"  </tr>\n")?;
    }
    for row in &t.cells {
        out.write_all(b"  <tr valign=\"top\">\n")?;
        for j in 0..ncols {
            let align = if t.aligns.get(j) == Some(&'r') {
                "right"
            } else {
                "left"
            };
            write!(out, "    <td align=\"{align}\">")?;
            let v = row
                .get(j)
                .and_then(|c| c.as_deref())
                .unwrap_or(&opt.null_string);
            html_print_cell(v, out)?;
            out.write_all(b"</td>\n")?;
        }
        out.write_all(b"  </tr>\n")?;
    }
    out.write_all(b"</table>\n")?;
    if !opt.tuples_only {
        if let Some(fs) = footers_with_default(t, opt) {
            html_footer_block(&fs, out)?;
        }
    }
    out.write_all(b"\n")
}

/// print_html_vertical (fe_utils/print.c). Note that unlike the horizontal
/// HTML renderer it prints only explicitly-supplied footers (never the
/// default "(N rows)" footer), matching C.
fn print_html_vertical(t: &Table, opt: &PrintOptions, out: &mut dyn Write) -> std::io::Result<()> {
    let ncols = t.headers.len();
    html_start_table(opt, out)?;
    html_title_and_caption(t, opt, out)?;
    for (ri, row) in t.cells.iter().enumerate() {
        if !opt.tuples_only {
            write!(
                out,
                "\n  <tr><td colspan=\"2\" align=\"center\">Record {}</td></tr>\n",
                ri + 1
            )?;
        } else {
            out.write_all(b"\n  <tr><td colspan=\"2\">&nbsp;</td></tr>\n")?;
        }
        for j in 0..ncols {
            out.write_all(b"  <tr valign=\"top\">\n    <th>")?;
            let h = t.headers.get(j).map(String::as_str).unwrap_or("");
            html_escaped_print(h, out)?;
            out.write_all(b"</th>\n")?;
            let align = if t.aligns.get(j) == Some(&'r') {
                "right"
            } else {
                "left"
            };
            write!(out, "    <td align=\"{align}\">")?;
            let v = row
                .get(j)
                .and_then(|c| c.as_deref())
                .unwrap_or(&opt.null_string);
            html_print_cell(v, out)?;
            out.write_all(b"</td>\n  </tr>\n")?;
        }
    }
    out.write_all(b"</table>\n")?;
    if !opt.tuples_only {
        if let Some(fs) = &t.footers {
            if !fs.is_empty() {
                html_footer_block(fs, out)?;
            }
        }
    }
    out.write_all(b"\n")
}

fn cell_text<'a>(row: &'a [Option<String>], j: usize, opt: &'a PrintOptions) -> &'a str {
    row.get(j)
        .and_then(|c| c.as_deref())
        .unwrap_or(&opt.null_string)
}

/*************************/
/* ASCIIDOC              */
/*************************/

/// asciidoc_escaped_print (fe_utils/print.c).
fn asciidoc_escaped_print(s: &str, out: &mut dyn Write) -> std::io::Result<()> {
    for &b in s.as_bytes() {
        if b == b'|' {
            out.write_all(b"\\|")?;
        } else {
            out.write_all(&[b])?;
        }
    }
    Ok(())
}

fn asciidoc_footer_block(footers: &[String], out: &mut dyn Write) -> std::io::Result<()> {
    out.write_all(b"\n....\n")?;
    for f in footers {
        out.write_all(f.as_bytes())?;
        out.write_all(b"\n")?;
    }
    out.write_all(b"....\n")
}

/// print_asciidoc_text (fe_utils/print.c).
fn print_asciidoc_text(t: &Table, opt: &PrintOptions, out: &mut dyn Write) -> std::io::Result<()> {
    let ncols = t.headers.len();
    let tuples_only = opt.tuples_only;
    let border = opt.border as u16;

    // Enforce a preliminary new line so the table becomes a new paragraph.
    out.write_all(b"\n")?;
    if !tuples_only {
        if let Some(title) = &t.title {
            out.write_all(b".")?;
            out.write_all(title.as_bytes())?;
            out.write_all(b"\n")?;
        }
    }

    if tuples_only {
        out.write_all(b"[cols=\"")?;
    } else {
        out.write_all(b"[options=\"header\",cols=\"")?;
    }
    for i in 0..ncols {
        if i != 0 {
            out.write_all(b",")?;
        }
        let align = t.aligns.get(i).copied().unwrap_or('l');
        out.write_all(if align == 'r' { b">l" } else { b"<l" })?;
    }
    out.write_all(b"\"")?;
    match border {
        0 => out.write_all(b",frame=\"none\",grid=\"none\"")?,
        1 => out.write_all(b",frame=\"none\"")?,
        2 => out.write_all(b",frame=\"all\",grid=\"all\"")?,
        _ => {}
    }
    out.write_all(b"]\n|====\n")?;

    if !tuples_only {
        for (i, h) in t.headers.iter().enumerate() {
            if i != 0 {
                out.write_all(b" ")?;
            }
            out.write_all(b"^l|")?;
            asciidoc_escaped_print(h, out)?;
        }
        out.write_all(b"\n")?;
    }

    for row in &t.cells {
        for j in 0..ncols {
            if j != 0 {
                out.write_all(b" ")?;
            }
            out.write_all(b"|")?;
            let v = cell_text(row, j, opt);
            if is_blank_ascii_ws(v) {
                if j + 1 < ncols {
                    out.write_all(b" ")?;
                }
            } else {
                asciidoc_escaped_print(v, out)?;
            }
            if j + 1 == ncols {
                out.write_all(b"\n")?;
            }
        }
    }

    out.write_all(b"|====\n")?;
    if !tuples_only {
        if let Some(fs) = footers_with_default(t, opt) {
            asciidoc_footer_block(&fs, out)?;
        }
    }
    Ok(())
}

/// print_asciidoc_vertical (fe_utils/print.c).
fn print_asciidoc_vertical(
    t: &Table,
    opt: &PrintOptions,
    out: &mut dyn Write,
) -> std::io::Result<()> {
    let ncols = t.headers.len();
    let tuples_only = opt.tuples_only;
    let border = opt.border as u16;

    out.write_all(b"\n")?;
    if !tuples_only {
        if let Some(title) = &t.title {
            out.write_all(b".")?;
            out.write_all(title.as_bytes())?;
            out.write_all(b"\n")?;
        }
    }

    out.write_all(b"[cols=\"h,l\"")?;
    match border {
        0 => out.write_all(b",frame=\"none\",grid=\"none\"")?,
        1 => out.write_all(b",frame=\"none\"")?,
        2 => out.write_all(b",frame=\"all\",grid=\"all\"")?,
        _ => {}
    }
    out.write_all(b"]\n|====\n")?;

    for (ri, row) in t.cells.iter().enumerate() {
        let record = ri + 1;
        if !tuples_only {
            write!(out, "2+^|Record {record}\n")?;
        } else {
            out.write_all(b"2+|\n")?;
        }
        for j in 0..ncols {
            out.write_all(b"<l|")?;
            let h = t.headers.get(j).map(String::as_str).unwrap_or("");
            asciidoc_escaped_print(h, out)?;
            let align = t.aligns.get(j).copied().unwrap_or('l');
            out.write_all(if align == 'r' { b" >l|" } else { b" <l|" })?;
            let v = cell_text(row, j, opt);
            if is_blank_ascii_ws(v) {
                out.write_all(b" ")?;
            } else {
                asciidoc_escaped_print(v, out)?;
            }
            out.write_all(b"\n")?;
        }
    }

    out.write_all(b"|====\n")?;
    if !tuples_only {
        if let Some(fs) = &t.footers {
            if !fs.is_empty() {
                asciidoc_footer_block(fs, out)?;
            }
        }
    }
    Ok(())
}

/*************************/
/* LaTeX                 */
/*************************/

/// latex_escaped_print (fe_utils/print.c).
fn latex_escaped_print(s: &str, out: &mut dyn Write) -> std::io::Result<()> {
    for &b in s.as_bytes() {
        match b {
            b'#' => out.write_all(b"\\#")?,
            b'$' => out.write_all(b"\\$")?,
            b'%' => out.write_all(b"\\%")?,
            b'&' => out.write_all(b"\\&")?,
            b'<' => out.write_all(b"\\textless{}")?,
            b'>' => out.write_all(b"\\textgreater{}")?,
            b'\\' => out.write_all(b"\\textbackslash{}")?,
            b'^' => out.write_all(b"\\^{}")?,
            b'_' => out.write_all(b"\\_")?,
            b'{' => out.write_all(b"\\{")?,
            b'|' => out.write_all(b"\\textbar{}")?,
            b'}' => out.write_all(b"\\}")?,
            b'~' => out.write_all(b"\\~{}")?,
            b'\n' => out.write_all(b"\\\\")?,
            _ => out.write_all(&[b])?,
        }
    }
    Ok(())
}

fn latex_title_lines(t: &Table, opt: &PrintOptions, out: &mut dyn Write) -> std::io::Result<()> {
    if !opt.tuples_only {
        if let Some(title) = &t.title {
            out.write_all(b"\\begin{center}\n")?;
            latex_escaped_print(title, out)?;
            out.write_all(b"\n\\end{center}\n\n")?;
        }
    }
    Ok(())
}

/// print_latex_text (fe_utils/print.c).
fn print_latex_text(t: &Table, opt: &PrintOptions, out: &mut dyn Write) -> std::io::Result<()> {
    let ncols = t.headers.len();
    let tuples_only = opt.tuples_only;
    let mut border = opt.border as u16;
    if border > 3 {
        border = 3;
    }

    latex_title_lines(t, opt, out)?;

    out.write_all(b"\\begin{tabular}{")?;
    if border >= 2 {
        out.write_all(b"| ")?;
    }
    for i in 0..ncols {
        let align = t.aligns.get(i).copied().unwrap_or('l');
        write!(out, "{align}")?;
        if border != 0 && i + 1 < ncols {
            out.write_all(b" | ")?;
        }
    }
    if border >= 2 {
        out.write_all(b" |")?;
    }
    out.write_all(b"}\n")?;

    if !tuples_only {
        if border >= 2 {
            out.write_all(b"\\hline\n")?;
        }
        for i in 0..ncols {
            if i != 0 {
                out.write_all(b" & ")?;
            }
            out.write_all(b"\\textit{")?;
            let h = t.headers.get(i).map(String::as_str).unwrap_or("");
            latex_escaped_print(h, out)?;
            out.write_all(b"}")?;
        }
        out.write_all(b" \\\\\n")?;
        out.write_all(b"\\hline\n")?;
    }

    for row in &t.cells {
        for j in 0..ncols {
            latex_escaped_print(cell_text(row, j, opt), out)?;
            if j + 1 == ncols {
                out.write_all(b" \\\\\n")?;
                if border == 3 {
                    out.write_all(b"\\hline\n")?;
                }
            } else {
                out.write_all(b" & ")?;
            }
        }
    }

    if border == 2 {
        out.write_all(b"\\hline\n")?;
    }
    out.write_all(b"\\end{tabular}\n\n\\noindent ")?;
    if !tuples_only {
        if let Some(fs) = footers_with_default(t, opt) {
            for f in fs {
                latex_escaped_print(&f, out)?;
                out.write_all(b" \\\\\n")?;
            }
        }
    }
    out.write_all(b"\n")
}

/// print_latex_longtable_text (fe_utils/print.c).
fn print_latex_longtable_text(
    t: &Table,
    opt: &PrintOptions,
    out: &mut dyn Write,
) -> std::io::Result<()> {
    let ncols = t.headers.len();
    let tuples_only = opt.tuples_only;
    let mut border = opt.border as u16;
    if border > 3 {
        border = 3;
    }

    out.write_all(b"\\begin{longtable}{")?;
    if border >= 2 {
        out.write_all(b"| ")?;
    }

    let attr = opt.tableattr.as_deref();
    let attr_bytes = attr.map(str::as_bytes).unwrap_or(&[]);
    let mut pos = 0usize;
    let mut last: Option<(usize, usize)> = None;
    for i in 0..ncols {
        let align = t.aligns.get(i).copied().unwrap_or('l');
        if align == 'l' && attr.is_some() {
            // LONGTABLE_WHITESPACE = " \t\n"
            while pos < attr_bytes.len() && matches!(attr_bytes[pos], b' ' | b'\t' | b'\n') {
                pos += 1;
            }
            if pos < attr_bytes.len() {
                let start = pos;
                while pos < attr_bytes.len() && !matches!(attr_bytes[pos], b' ' | b'\t' | b'\n') {
                    pos += 1;
                }
                last = Some((start, pos));
                out.write_all(b"p{")?;
                out.write_all(&attr_bytes[start..pos])?;
                out.write_all(b"\\textwidth}")?;
            } else if let Some((s, e)) = last {
                out.write_all(b"p{")?;
                out.write_all(&attr_bytes[s..e])?;
                out.write_all(b"\\textwidth}")?;
            } else {
                out.write_all(b"l")?;
            }
        } else {
            write!(out, "{align}")?;
        }
        if border != 0 && i + 1 < ncols {
            out.write_all(b" | ")?;
        }
    }
    if border >= 2 {
        out.write_all(b" |")?;
    }
    out.write_all(b"}\n")?;

    if !tuples_only {
        if border >= 2 {
            out.write_all(b"\\toprule\n")?;
        }
        for i in 0..ncols {
            if i != 0 {
                out.write_all(b" & ")?;
            }
            out.write_all(b"\\small\\textbf{\\textit{")?;
            let h = t.headers.get(i).map(String::as_str).unwrap_or("");
            latex_escaped_print(h, out)?;
            out.write_all(b"}}")?;
        }
        out.write_all(b" \\\\\n")?;
        out.write_all(b"\\midrule\n\\endfirsthead\n")?;

        if border >= 2 {
            out.write_all(b"\\toprule\n")?;
        }
        for i in 0..ncols {
            if i != 0 {
                out.write_all(b" & ")?;
            }
            out.write_all(b"\\small\\textbf{\\textit{")?;
            let h = t.headers.get(i).map(String::as_str).unwrap_or("");
            latex_escaped_print(h, out)?;
            out.write_all(b"}}")?;
        }
        out.write_all(b" \\\\\n")?;
        if border != 3 {
            out.write_all(b"\\midrule\n")?;
        }
        out.write_all(b"\\endhead\n")?;

        if let Some(title) = &t.title {
            if border == 2 {
                out.write_all(b"\\bottomrule\n")?;
            }
            out.write_all(b"\\caption[")?;
            latex_escaped_print(title, out)?;
            out.write_all(b" (Continued)]{")?;
            latex_escaped_print(title, out)?;
            out.write_all(b"}\n\\endfoot\n")?;
            if border == 2 {
                out.write_all(b"\\bottomrule\n")?;
            }
            out.write_all(b"\\caption[")?;
            latex_escaped_print(title, out)?;
            out.write_all(b"]{")?;
            latex_escaped_print(title, out)?;
            out.write_all(b"}\n\\endlastfoot\n")?;
        } else if border >= 2 {
            out.write_all(b"\\bottomrule\n\\endfoot\n")?;
            out.write_all(b"\\bottomrule\n\\endlastfoot\n")?;
        }
    }

    for (ri, row) in t.cells.iter().enumerate() {
        for j in 0..ncols {
            let i = ri * ncols + j;
            if i != 0 && j != 0 {
                out.write_all(b"\n&\n")?;
            }
            out.write_all(b"\\raggedright{")?;
            latex_escaped_print(cell_text(row, j, opt), out)?;
            out.write_all(b"}")?;
            if j + 1 == ncols {
                out.write_all(b" \\tabularnewline\n")?;
                if border == 3 {
                    out.write_all(b" \\hline\n")?;
                }
            }
        }
    }

    out.write_all(b"\\end{longtable}\n")
}

/// print_latex_vertical (fe_utils/print.c).
fn print_latex_vertical(t: &Table, opt: &PrintOptions, out: &mut dyn Write) -> std::io::Result<()> {
    let ncols = t.headers.len();
    let tuples_only = opt.tuples_only;
    let mut border = opt.border as u16;
    if border > 2 {
        border = 2;
    }

    latex_title_lines(t, opt, out)?;

    out.write_all(b"\\begin{tabular}{")?;
    match border {
        0 => out.write_all(b"cl")?,
        1 => out.write_all(b"c|l")?,
        _ => out.write_all(b"|c|l|")?,
    }
    out.write_all(b"}\n")?;

    for (ri, row) in t.cells.iter().enumerate() {
        let record = ri + 1;
        if !tuples_only {
            if border == 2 {
                out.write_all(b"\\hline\n")?;
                write!(
                    out,
                    "\\multicolumn{{2}}{{|c|}}{{\\textit{{Record {record}}}}} \\\\\n"
                )?;
            } else {
                write!(
                    out,
                    "\\multicolumn{{2}}{{c}}{{\\textit{{Record {record}}}}} \\\\\n"
                )?;
            }
        }
        if border >= 1 {
            out.write_all(b"\\hline\n")?;
        }
        for j in 0..ncols {
            let h = t.headers.get(j).map(String::as_str).unwrap_or("");
            latex_escaped_print(h, out)?;
            out.write_all(b" & ")?;
            latex_escaped_print(cell_text(row, j, opt), out)?;
            out.write_all(b" \\\\\n")?;
        }
    }

    if border == 2 {
        out.write_all(b"\\hline\n")?;
    }
    out.write_all(b"\\end{tabular}\n\n\\noindent ")?;
    if !tuples_only {
        if let Some(fs) = &t.footers {
            if !fs.is_empty() {
                for f in fs {
                    latex_escaped_print(f, out)?;
                    out.write_all(b" \\\\\n")?;
                }
            }
        }
    }
    out.write_all(b"\n")
}

/*************************/
/* Troff -ms             */
/*************************/

/// troff_ms_escaped_print (fe_utils/print.c).
fn troff_ms_escaped_print(s: &str, out: &mut dyn Write) -> std::io::Result<()> {
    for &b in s.as_bytes() {
        if b == b'\\' {
            out.write_all(b"\\(rs")?;
        } else {
            out.write_all(&[b])?;
        }
    }
    Ok(())
}

fn troff_title_lines(t: &Table, opt: &PrintOptions, out: &mut dyn Write) -> std::io::Result<()> {
    if !opt.tuples_only {
        if let Some(title) = &t.title {
            out.write_all(b".LP\n.DS C\n")?;
            troff_ms_escaped_print(title, out)?;
            out.write_all(b"\n.DE\n")?;
        }
    }
    Ok(())
}

/// print_troff_ms_text (fe_utils/print.c).
fn print_troff_ms_text(t: &Table, opt: &PrintOptions, out: &mut dyn Write) -> std::io::Result<()> {
    let ncols = t.headers.len();
    let tuples_only = opt.tuples_only;
    let mut border = opt.border as u16;
    if border > 2 {
        border = 2;
    }

    troff_title_lines(t, opt, out)?;
    out.write_all(b".LP\n.TS\n")?;
    if border == 2 {
        out.write_all(b"center box;\n")?;
    } else {
        out.write_all(b"center;\n")?;
    }
    for i in 0..ncols {
        let align = t.aligns.get(i).copied().unwrap_or('l');
        write!(out, "{align}")?;
        if border > 0 && i + 1 < ncols {
            out.write_all(b" | ")?;
        }
    }
    out.write_all(b".\n")?;

    if !tuples_only {
        for (i, h) in t.headers.iter().enumerate() {
            if i != 0 {
                out.write_all(b"\t")?;
            }
            out.write_all(b"\\fI")?;
            troff_ms_escaped_print(h, out)?;
            out.write_all(b"\\fP")?;
        }
        out.write_all(b"\n_\n")?;
    }

    for row in &t.cells {
        for j in 0..ncols {
            troff_ms_escaped_print(cell_text(row, j, opt), out)?;
            if j + 1 == ncols {
                out.write_all(b"\n")?;
            } else {
                out.write_all(b"\t")?;
            }
        }
    }

    out.write_all(b".TE\n.DS L\n")?;
    if !tuples_only {
        if let Some(fs) = footers_with_default(t, opt) {
            for f in fs {
                troff_ms_escaped_print(&f, out)?;
                out.write_all(b"\n")?;
            }
        }
    }
    out.write_all(b".DE\n")
}

/// print_troff_ms_vertical (fe_utils/print.c).
fn print_troff_ms_vertical(
    t: &Table,
    opt: &PrintOptions,
    out: &mut dyn Write,
) -> std::io::Result<()> {
    let ncols = t.headers.len();
    let tuples_only = opt.tuples_only;
    let mut border = opt.border as u16;
    if border > 2 {
        border = 2;
    }
    let mut current_format = 0u8; // 0=none, 1=header, 2=body

    troff_title_lines(t, opt, out)?;
    out.write_all(b".LP\n.TS\n")?;
    if border == 2 {
        out.write_all(b"center box;\n")?;
    } else {
        out.write_all(b"center;\n")?;
    }
    if tuples_only {
        out.write_all(b"c l;\n")?;
    }

    for (ri, row) in t.cells.iter().enumerate() {
        let record = ri + 1;
        if !tuples_only {
            if current_format != 1 {
                if border == 2 && record > 1 {
                    out.write_all(b"_\n")?;
                }
                if current_format != 0 {
                    out.write_all(b".T&\n")?;
                }
                out.write_all(b"c s.\n")?;
                current_format = 1;
            }
            write!(out, "\\fIRecord {record}\\fP\n")?;
        }
        if border >= 1 {
            out.write_all(b"_\n")?;
        }
        if !tuples_only && current_format != 2 {
            if current_format != 0 {
                out.write_all(b".T&\n")?;
            }
            if border != 1 {
                out.write_all(b"c l.\n")?;
            } else {
                out.write_all(b"c | l.\n")?;
            }
            current_format = 2;
        }
        for j in 0..ncols {
            let h = t.headers.get(j).map(String::as_str).unwrap_or("");
            troff_ms_escaped_print(h, out)?;
            out.write_all(b"\t")?;
            troff_ms_escaped_print(cell_text(row, j, opt), out)?;
            out.write_all(b"\n")?;
        }
    }

    out.write_all(b".TE\n.DS L\n")?;
    if !tuples_only {
        if let Some(fs) = &t.footers {
            if !fs.is_empty() {
                for f in fs {
                    troff_ms_escaped_print(f, out)?;
                    out.write_all(b"\n")?;
                }
            }
        }
    }
    out.write_all(b".DE\n")
}

#[cfg(test)]
mod tests {
    use super::*;

    fn render(t: &Table, opt: &PrintOptions) -> String {
        let mut out = Vec::new();
        print_table(t, opt, &mut out).unwrap();
        String::from_utf8(out).unwrap()
    }

    fn one_cell(v: &str) -> Table {
        Table {
            title: None,
            headers: vec!["a".into()],
            aligns: vec!['l'],
            cells: vec![vec![Some(v.into())]],
            footers: None,
        }
    }

    // upstream 07a6c262beee (18.6): psql: Fix expanded aligned output
    #[test]
    fn expanded_narrow_multiline_cell_pads_to_record_header() {
        let opt = PrintOptions {
            expanded: 1,
            ..PrintOptions::default()
        };
        assert_eq!(
            render(&one_cell("x\ny"), &opt),
            "-[ RECORD 1 ]\na | x       +\n  | y\n\n"
        );
        assert_eq!(render(&one_cell("1"), &opt), "-[ RECORD 1 ]\na | 1\n\n");
        let topt = PrintOptions {
            expanded: 1,
            tuples_only: true,
            ..PrintOptions::default()
        };
        assert_eq!(render(&one_cell("x\ny"), &topt), "a | x+\n  | y\n\n");
    }

    #[test]
    fn expanded_record_header_digits_widen_data_column() {
        let opt = PrintOptions {
            expanded: 1,
            ..PrintOptions::default()
        };
        // 12 records: "-[ RECORD 10 ]" is 14 wide, so dwidth = 14 - 1 - 4 = 9.
        let t = Table {
            title: None,
            headers: vec!["n".into(), "m".into()],
            aligns: vec!['r', 'l'],
            cells: (1..=12)
                .map(|i| vec![Some(i.to_string()), Some("l1\nl2".into())])
                .collect(),
            footers: None,
        };
        let s = render(&t, &opt);
        assert!(
            s.starts_with("-[ RECORD 1 ]\nn | 1\nm | l1       +\n  | l2\n-[ RECORD 2 ]\n"),
            "{s}"
        );
        assert!(
            s.contains("-[ RECORD 10 ]\nn | 10\nm | l1       +\n  | l2\n"),
            "{s}"
        );
    }

    fn two_by_two() -> Table {
        Table {
            title: None,
            headers: vec!["a".into(), "b".into()],
            aligns: vec!['l', 'l'],
            cells: vec![
                vec![Some("1".into()), None],
                vec![Some("2".into()), Some("x".into())],
            ],
            footers: None,
        }
    }

    #[test]
    fn null_string_is_rendered_in_aligned_and_unaligned() {
        let opt = PrintOptions {
            null_string: "(null)".into(),
            ..PrintOptions::default()
        };
        let s = render(&two_by_two(), &opt);
        assert!(s.contains(" 1 | (null)"), "{s}");
        let opt = PrintOptions {
            format: FORMAT_UNALIGNED,
            null_string: "NULL".into(),
            ..PrintOptions::default()
        };
        let s = render(&two_by_two(), &opt);
        assert_eq!(s, "a|b\n1|NULL\n2|x\n(2 rows)\n");
    }

    #[test]
    fn tuples_only_omits_header_footer_and_title() {
        let mut t = two_by_two();
        t.title = Some("Title".into());
        let opt = PrintOptions {
            tuples_only: true,
            ..PrintOptions::default()
        };
        let s = render(&t, &opt);
        assert_eq!(s, " 1 | \n 2 | x\n\n");
        let opt = PrintOptions {
            tuples_only: true,
            format: FORMAT_UNALIGNED,
            ..PrintOptions::default()
        };
        let s = render(&t, &opt);
        assert_eq!(s, "1|\n2|x\n");
    }

    #[test]
    fn footer_can_be_disabled() {
        let opt = PrintOptions {
            default_footer: false,
            ..PrintOptions::default()
        };
        let s = render(&two_by_two(), &opt);
        assert!(s.ends_with("\n\n") && !s.contains("rows)"), "{s}");
    }

    #[test]
    fn border_0_and_2_render_aligned() {
        let opt = PrintOptions {
            border: 0,
            ..PrintOptions::default()
        };
        let s = render(&two_by_two(), &opt);
        assert_eq!(s, "a b \n- -\n1 \n2 x\n(2 rows)\n\n");
        let opt = PrintOptions {
            border: 2,
            ..PrintOptions::default()
        };
        let s = render(&two_by_two(), &opt);
        assert_eq!(
            s,
            "+---+---+\n| a | b |\n+---+---+\n| 1 |   |\n| 2 | x |\n+---+---+\n(2 rows)\n\n"
        );
    }

    #[test]
    fn border_0_and_2_expanded() {
        let opt = PrintOptions {
            border: 0,
            expanded: 1,
            ..PrintOptions::default()
        };
        let s = render(&two_by_two(), &opt);
        assert_eq!(s, "* Record 1\na 1\nb \n* Record 2\na 2\nb x\n\n");
        let opt = PrintOptions {
            border: 2,
            expanded: 1,
            ..PrintOptions::default()
        };
        let s = render(&two_by_two(), &opt);
        assert_eq!(
            s,
            "+-[ RECORD 1 ]-+\n| a | 1        |\n| b |          |\n+-[ RECORD 2 ]-+\n| a | 2        |\n| b | x        |\n+---+----------+\n\n"
        );
    }

    #[test]
    fn unaligned_fieldsep_recordsep_and_zero_variants() {
        let opt = PrintOptions {
            format: FORMAT_UNALIGNED,
            tuples_only: true,
            fieldsep: ",".into(),
            recordsep: ";".into(),
            ..PrintOptions::default()
        };
        let s = render(&two_by_two(), &opt);
        assert_eq!(s, "1,;2,x\n");
        let opt = PrintOptions {
            format: FORMAT_UNALIGNED,
            tuples_only: true,
            fieldsep_zero: true,
            recordsep_zero: true,
            ..PrintOptions::default()
        };
        let mut out = Vec::new();
        print_table(&two_by_two(), &opt, &mut out).unwrap();
        assert_eq!(out, b"1\0\02\0x\0");
    }

    #[test]
    fn unaligned_expanded_title_and_footers() {
        let mut t = two_by_two();
        t.title = Some("T".into());
        t.footers = Some(vec!["F".into()]);
        let opt = PrintOptions {
            format: FORMAT_UNALIGNED,
            expanded: 1,
            ..PrintOptions::default()
        };
        let s = render(&t, &opt);
        assert_eq!(s, "T\n\na|1\nb|\n\na|2\nb|x\n\nF\n");
    }

    #[test]
    fn csv_text_quotes_escapes_and_ignores_title_footer() {
        let mut t = two_by_two();
        t.title = Some("Title".into());
        t.footers = Some(vec!["F".into()]);
        let opt = PrintOptions {
            format: FORMAT_CSV,
            ..PrintOptions::default()
        };
        assert_eq!(render(&t, &opt), "a,b\n1,\n2,x\n");
        let opt = PrintOptions {
            format: FORMAT_CSV,
            tuples_only: true,
            ..PrintOptions::default()
        };
        assert_eq!(render(&t, &opt), "1,\n2,x\n");
        let opt = PrintOptions {
            format: FORMAT_CSV,
            null_string: "NULL".into(),
            ..PrintOptions::default()
        };
        assert_eq!(render(&t, &opt), "a,b\n1,NULL\n2,x\n");
        let opt = PrintOptions {
            format: FORMAT_CSV,
            csv_fieldsep: ";".into(),
            ..PrintOptions::default()
        };
        assert_eq!(render(&t, &opt), "a;b\n1;\n2;x\n");
    }

    #[test]
    fn csv_print_field_matches_c_quoting_rules() {
        let t = Table {
            title: None,
            headers: vec!["h\"1".into(), "h,2".into(), "plain".into()],
            aligns: vec!['l', 'l', 'l'],
            cells: vec![
                vec![Some("\\.".into()), Some("a,b".into()), Some("x\"y".into())],
                vec![Some("line1\nline2".into()), Some("cr\rhere".into()), None],
            ],
            footers: None,
        };
        let opt = PrintOptions {
            format: FORMAT_CSV,
            ..PrintOptions::default()
        };
        assert_eq!(
            render(&t, &opt),
            "\"h\"\"1\",\"h,2\",plain\n\
\"\\.\",\"a,b\",\"x\"\"y\"\n\
\"line1\nline2\",\"cr\rhere\",\n"
        );
        // A separator of '.' or '\' forces quoting even for plain fields.
        for sep in [".", "\\"] {
            let opt = PrintOptions {
                format: FORMAT_CSV,
                csv_fieldsep: sep.into(),
                ..PrintOptions::default()
            };
            let t = Table {
                title: None,
                headers: vec!["a".into()],
                aligns: vec!['l'],
                cells: vec![vec![Some("1".into())]],
                footers: None,
            };
            assert_eq!(render(&t, &opt), "\"a\"\n\"1\"\n", "{sep}");
        }
    }

    #[test]
    fn csv_vertical_and_empty_result() {
        let mut t = two_by_two();
        t.title = Some("Title".into());
        let opt = PrintOptions {
            format: FORMAT_CSV,
            expanded: 1,
            ..PrintOptions::default()
        };
        assert_eq!(render(&t, &opt), "a,1\nb,\na,2\nb,x\n");
        let opt = PrintOptions {
            format: FORMAT_CSV,
            expanded: 1,
            tuples_only: true,
            ..PrintOptions::default()
        };
        // print.c's print_csv_vertical does not honor tuples_only.
        assert_eq!(render(&t, &opt), "a,1\nb,\na,2\nb,x\n");
        let empty = Table {
            title: None,
            headers: vec!["a".into(), "b".into()],
            aligns: vec!['l', 'l'],
            cells: vec![],
            footers: None,
        };
        let opt = PrintOptions {
            format: FORMAT_CSV,
            ..PrintOptions::default()
        };
        assert_eq!(render(&empty, &opt), "a,b\n");
        let opt = PrintOptions {
            format: FORMAT_CSV,
            tuples_only: true,
            ..PrintOptions::default()
        };
        assert_eq!(render(&empty, &opt), "");
    }

    #[test]
    fn numeric_locale_formats_right_aligned_numbers() {
        let t = Table {
            title: None,
            headers: vec!["n".into()],
            aligns: vec!['r'],
            cells: vec![vec![Some("1234.5".into())], vec![None]],
            footers: None,
        };
        let mut t = t;
        let opt = PrintOptions {
            numericlocale: true,
            ..PrintOptions::default()
        };
        apply_numeric_locale(&mut t, &opt);
        assert_eq!(t.cells[0][0].as_deref(), Some("1,234.5"));
        assert!(t.cells[1][0].is_none());
    }

    fn compact_table() -> Table {
        Table {
            title: None,
            headers: vec!["ab\nc".into(), "a\nbc".into(), "n".into()],
            aligns: vec!['l', 'l', 'r'],
            cells: vec![
                vec![Some("xx".into()), Some("yyyyyyyy".into()), Some("1".into())],
                vec![Some("日本".into()), None, Some("22".into())],
                vec![Some("longtext".into()), Some("β".into()), Some("3".into())],
            ],
            footers: None,
        }
    }

    #[test]
    fn compact_old_ascii_and_unicode_styles_match_c() {
        let t = compact_table();
        let opt = PrintOptions {
            null_string: "(null)".into(),
            linestyle: "old-ascii".into(),
            border: 1,
            ..PrintOptions::default()
        };
        assert_eq!(render(&t, &opt), "    ab    |    a     | n  \n+   c     |+   bc    |+   \n----------+----------+----\n xx       | yyyyyyyy |  1\n 日本     | (null)   | 22\n longtext | β        |  3\n(3 rows)\n\n", "B");
        let opt = PrintOptions {
            null_string: "(null)".into(),
            linestyle: "unicode".into(),
            border: 1,
            ..PrintOptions::default()
        };
        assert_eq!(render(&t, &opt), "    ab   ↵│    a    ↵│ n  \n    c     │    bc    │    \n──────────┼──────────┼────\n xx       │ yyyyyyyy │  1\n 日本     │ (null)   │ 22\n longtext │ β        │  3\n(3 rows)\n\n", "C");
        let opt = PrintOptions {
            null_string: "(null)".into(),
            linestyle: "unicode".into(),
            border: 2,
            unicode_border_linestyle: "double".into(),
            unicode_column_linestyle: "double".into(),
            unicode_header_linestyle: "double".into(),
            ..PrintOptions::default()
        };
        assert_eq!(render(&t, &opt), "╔══════════╦══════════╦════╗\n║    ab   ↵║    a    ↵║ n  ║\n║    c     ║    bc    ║    ║\n╠══════════╬══════════╬════╣\n║ xx       ║ yyyyyyyy ║  1 ║\n║ 日本     ║ (null)   ║ 22 ║\n║ longtext ║ β        ║  3 ║\n╚══════════╩══════════╩════╝\n(3 rows)\n\n", "D");
    }

    #[test]
    fn compact_wrapped_format_matches_c() {
        let t = compact_table();
        let opt = PrintOptions {
            null_string: "(null)".into(),
            format: FORMAT_WRAPPED,
            columns: 24,
            ..PrintOptions::default()
        };
        assert_eq!(render(&t, &opt), "   ab   +|    a    +| n \n    c    |    bc    |   \n---------+----------+---\n xx      | yyyyyyyy | 1\n 日本    | (null)   | 2.\n         |          |.2\n longtex.| β        | 3\n.t       |          | \n(3 rows)\n\n", "E");
        let opt = PrintOptions {
            null_string: "(null)".into(),
            linestyle: "old-ascii".into(),
            format: FORMAT_WRAPPED,
            columns: 24,
            ..PrintOptions::default()
        };
        assert_eq!(render(&t, &opt), "   ab    |    a     | n \n+   c    |+   bc    |+  \n---------+----------+---\n xx      | yyyyyyyy | 1\n 日本    | (null)   | 2 \n                    ; 2\n longtex | β        | 3\n t                    \n(3 rows)\n\n", "F");
        let opt = PrintOptions {
            null_string: "(null)".into(),
            linestyle: "unicode".into(),
            border: 2,
            format: FORMAT_WRAPPED,
            columns: 24,
            ..PrintOptions::default()
        };
        assert_eq!(render(&t, &opt), "┌────────┬─────────┬───┐\n│   ab  ↵│    a   ↵│ n │\n│   c    │   bc    │   │\n├────────┼─────────┼───┤\n│ xx     │ yyyyyyy…│ 1 │\n│        │…y       │   │\n│ 日本   │ (null)  │ 2…│\n│        │         │…2 │\n│ longte…│ β       │ 3 │\n│…xt     │         │   │\n└────────┴─────────┴───┘\n(3 rows)\n\n", "G");
    }

    #[test]
    fn compact_expanded_wrapped_and_unicode_match_c() {
        let t = compact_table();
        let opt = PrintOptions {
            null_string: "(null)".into(),
            linestyle: "unicode".into(),
            border: 2,
            expanded: 1,
            columns: 12,
            xheader_width: "column".into(),
            ..PrintOptions::default()
        };
        assert_eq!(render(&t, &opt), "┌─[ RECORD 1 ]\n│ ab↵│ xx       │\n│ c  │          │\n│ a ↵│ yyyyyyyy │\n│ bc │          │\n│ n  │ 1        │\n├─[ RECORD 2 ]\n│ ab↵│ 日本     │\n│ c  │          │\n│ a ↵│ (null)   │\n│ bc │          │\n│ n  │ 22       │\n├─[ RECORD 3 ]\n│ ab↵│ longtext │\n│ c  │          │\n│ a ↵│ β        │\n│ bc │          │\n│ n  │ 3        │\n└────┘\n\n", "H");
        let opt = PrintOptions {
            null_string: "(null)".into(),
            format: FORMAT_WRAPPED,
            expanded: 1,
            columns: 12,
            ..PrintOptions::default()
        };
        assert_eq!(render(&t, &opt), "-[ RECORD 1 ]\nab+| xx\nc  |\na +| yyyyyyyy\nbc |\nn  | 1\n-[ RECORD 2 ]\nab+| 日本\nc  |\na +| (null)\nbc |\nn  | 22\n-[ RECORD 3 ]\nab+| longtext\nc  |\na +| β\nbc |\nn  | 3\n\n", "I");
        let opt = PrintOptions {
            null_string: "(null)".into(),
            linestyle: "old-ascii".into(),
            format: FORMAT_WRAPPED,
            expanded: 1,
            border: 2,
            columns: 14,
            ..PrintOptions::default()
        };
        assert_eq!(render(&t, &opt), "+-[ RECORD 1 ]-+\n| ab | xx      |\n|+c  ;         |\n| a  | yyyyyyy |\n|+bc ; y       |\n| n  | 1       |\n+-[ RECORD 2 ]-+\n| ab | 日本    |\n|+c  ;         |\n| a  | (null)  |\n|+bc ;         |\n| n  | 22      |\n+-[ RECORD 3 ]-+\n| ab | longtex |\n|+c  ; t       |\n| a  | β       |\n|+bc ;         |\n| n  | 3       |\n+----+---------+\n\n", "J");
    }

    #[test]
    fn compact_xheader_width_column_page_exact_match_c() {
        let t = compact_table();
        let opt = PrintOptions {
            null_string: "(null)".into(),
            linestyle: "old-ascii".into(),
            border: 1,
            expanded: 1,
            xheader_width: "8".into(),
            ..PrintOptions::default()
        };
        assert_eq!(render(&t, &opt), "-[ RECORD 1 ]\n ab | xx\n+c  ;\n a  | yyyyyyyy\n+bc ;\n n  | 1\n-[ RECORD 2 ]\n ab | 日本\n+c  ;\n a  | (null)\n+bc ;\n n  | 22\n-[ RECORD 3 ]\n ab | longtext\n+c  ;\n a  | β\n+bc ;\n n  | 3\n\n", "K");
        let opt = PrintOptions {
            null_string: "(null)".into(),
            border: 0,
            expanded: 1,
            columns: 15,
            xheader_width: "page".into(),
            ..PrintOptions::default()
        };
        assert_eq!(render(&t, &opt), "* Record 1\nab+ xx\nc  \na + yyyyyyyy\nbc \nn   1\n* Record 2\nab+ 日本\nc  \na + (null)\nbc \nn   22\n* Record 3\nab+ longtext\nc  \na + β\nbc \nn   3\n\n", "L");
    }

    #[test]
    fn html_escaped_print_matches_c_rules() {
        let mut out = Vec::new();
        html_escaped_print("a&<>\"b", &mut out).unwrap();
        assert_eq!(out, b"a&amp;&lt;&gt;&quot;b");
        out.clear();
        html_escaped_print("  <foo>\n<bar>", &mut out).unwrap();
        assert_eq!(out, b"&nbsp;&nbsp;&lt;foo&gt;<br />\n&lt;bar&gt;");
        out.clear();
        // Only leading ASCII spaces become &nbsp;; interior/trailing stay.
        html_escaped_print("a  b ", &mut out).unwrap();
        assert_eq!(out, b"a  b ");
        out.clear();
        // A tab stops leading-space protection and is emitted raw like C.
        html_escaped_print(" \tX", &mut out).unwrap();
        assert_eq!(out, b"&nbsp;\tX");
        out.clear();
        // UTF-8 bytes and control bytes pass through unchanged.
        html_escaped_print("日本 β\x01\r", &mut out).unwrap();
        assert_eq!(out, "日本 β\x01\r".as_bytes());
    }

    #[test]
    fn html_text_renders_table_title_tableattr_null_and_footer() {
        let mut t = two_by_two();
        t.title = Some("T & <t>".into());
        t.aligns = vec!['r', 'l'];
        let opt = PrintOptions {
            format: FORMAT_HTML,
            tableattr: Some("class=\"x\" id=y".into()),
            ..PrintOptions::default()
        };
        assert_eq!(
            render(&t, &opt),
            "<table border=\"1\" class=\"x\" id=y>\n  <caption>T &amp; &lt;t&gt;</caption>\n  <tr>\n    <th align=\"center\">a</th>\n    <th align=\"center\">b</th>\n  </tr>\n  <tr valign=\"top\">\n    <td align=\"right\">1</td>\n    <td align=\"left\">&nbsp; </td>\n  </tr>\n  <tr valign=\"top\">\n    <td align=\"right\">2</td>\n    <td align=\"left\">x</td>\n  </tr>\n</table>\n<p>(2 rows)<br />\n</p>\n"
        );
        // Border is emitted as C's unsigned short value, not clamped to 2.
        let opt = PrintOptions {
            format: FORMAT_HTML,
            border: 3,
            null_string: "(null)".into(),
            ..PrintOptions::default()
        };
        let s = render(&t, &opt);
        assert!(s.starts_with("<table border=\"3\">\n"), "{s}");
        assert!(s.contains("<td align=\"left\">(null)</td>\n"), "{s}");
        let opt = PrintOptions {
            format: FORMAT_HTML,
            border: -1,
            ..PrintOptions::default()
        };
        assert!(render(&t, &opt).starts_with("<table border=\"65535\">\n"));
    }

    #[test]
    fn html_text_escapes_cells_whitespace_and_utf8() {
        let t = Table {
            title: None,
            headers: vec!["h&<>\"".into(), "sp".into()],
            aligns: vec!['l', 'l'],
            cells: vec![
                vec![Some("  <foo>\n<bar>".into()), Some("   ".into())],
                vec![Some("日本 β".into()), Some("\t".into())],
                vec![Some(" lead".into()), Some("a  b".into())],
            ],
            footers: None,
        };
        let opt = PrintOptions {
            format: FORMAT_HTML,
            ..PrintOptions::default()
        };
        assert_eq!(
            render(&t, &opt),
            "<table border=\"1\">\n  <tr>\n    <th align=\"center\">h&amp;&lt;&gt;&quot;</th>\n    <th align=\"center\">sp</th>\n  </tr>\n  <tr valign=\"top\">\n    <td align=\"left\">&nbsp;&nbsp;&lt;foo&gt;<br />\n&lt;bar&gt;</td>\n    <td align=\"left\">&nbsp; </td>\n  </tr>\n  <tr valign=\"top\">\n    <td align=\"left\">日本 β</td>\n    <td align=\"left\">&nbsp; </td>\n  </tr>\n  <tr valign=\"top\">\n    <td align=\"left\">&nbsp;lead</td>\n    <td align=\"left\">a  b</td>\n  </tr>\n</table>\n<p>(3 rows)<br />\n</p>\n"
        );
    }

    #[test]
    fn html_text_tuples_only_footer_off_footers_and_empty_result() {
        let mut t = two_by_two();
        t.title = Some("Title".into());
        let opt = PrintOptions {
            format: FORMAT_HTML,
            tuples_only: true,
            ..PrintOptions::default()
        };
        assert_eq!(
            render(&t, &opt),
            "<table border=\"1\">\n  <tr valign=\"top\">\n    <td align=\"left\">1</td>\n    <td align=\"left\">&nbsp; </td>\n  </tr>\n  <tr valign=\"top\">\n    <td align=\"left\">2</td>\n    <td align=\"left\">x</td>\n  </tr>\n</table>\n\n"
        );
        let opt = PrintOptions {
            format: FORMAT_HTML,
            default_footer: false,
            ..PrintOptions::default()
        };
        let s = render(&t, &opt);
        assert!(s.contains("  <caption>Title</caption>\n"), "{s}");
        assert!(s.ends_with("</table>\n\n"), "{s}");
        assert!(!s.contains("<p>"), "{s}");

        t.footers = Some(vec!["F & <f>".into(), "G".into()]);
        let s = render(&t, &opt);
        assert!(
            s.ends_with("</table>\n<p>F &amp; &lt;f&gt;<br />\nG<br />\n</p>\n"),
            "{s}"
        );

        let empty = Table {
            title: None,
            headers: vec!["a".into(), "b".into()],
            aligns: vec!['l', 'l'],
            cells: vec![],
            footers: None,
        };
        let opt = PrintOptions {
            format: FORMAT_HTML,
            ..PrintOptions::default()
        };
        assert_eq!(
            render(&empty, &opt),
            "<table border=\"1\">\n  <tr>\n    <th align=\"center\">a</th>\n    <th align=\"center\">b</th>\n  </tr>\n</table>\n<p>(0 rows)<br />\n</p>\n"
        );
        let opt = PrintOptions {
            format: FORMAT_HTML,
            tuples_only: true,
            ..PrintOptions::default()
        };
        assert_eq!(render(&empty, &opt), "<table border=\"1\">\n</table>\n\n");
    }

    #[test]
    fn html_vertical_renders_records_tuples_only_and_explicit_footers() {
        let mut t = two_by_two();
        t.title = Some("T&".into());
        let opt = PrintOptions {
            format: FORMAT_HTML,
            expanded: 1,
            null_string: "(null)".into(),
            tableattr: Some("id=\"t\"".into()),
            ..PrintOptions::default()
        };
        assert_eq!(
            render(&t, &opt),
            "<table border=\"1\" id=\"t\">\n  <caption>T&amp;</caption>\n\n  <tr><td colspan=\"2\" align=\"center\">Record 1</td></tr>\n  <tr valign=\"top\">\n    <th>a</th>\n    <td align=\"left\">1</td>\n  </tr>\n  <tr valign=\"top\">\n    <th>b</th>\n    <td align=\"left\">(null)</td>\n  </tr>\n\n  <tr><td colspan=\"2\" align=\"center\">Record 2</td></tr>\n  <tr valign=\"top\">\n    <th>a</th>\n    <td align=\"left\">2</td>\n  </tr>\n  <tr valign=\"top\">\n    <th>b</th>\n    <td align=\"left\">x</td>\n  </tr>\n</table>\n\n"
        );
        let opt = PrintOptions {
            format: FORMAT_HTML,
            expanded: 1,
            tuples_only: true,
            ..PrintOptions::default()
        };
        let s = render(&t, &opt);
        assert!(!s.contains("<caption>"), "{s}");
        assert!(!s.contains("Record 1"), "{s}");
        assert!(
            s.contains("<tr><td colspan=\"2\">&nbsp;</td></tr>\n"),
            "{s}"
        );
        assert!(s.contains("    <th>a</th>\n"), "{s}");

        // Vertical HTML ignores the default footer, prints explicit footers.
        t.footers = Some(vec!["Owned by: x & y".into()]);
        let opt = PrintOptions {
            format: FORMAT_HTML,
            expanded: 1,
            ..PrintOptions::default()
        };
        let s = render(&t, &opt);
        assert!(
            s.ends_with("</table>\n<p>Owned by: x &amp; y<br />\n</p>\n"),
            "{s}"
        );
        t.footers = None;
        let s = render(&t, &opt);
        assert!(s.ends_with("</table>\n\n"), "{s}");
        assert!(!s.contains("(2 rows)"), "{s}");

        // expanded auto stays horizontal for HTML (C dispatch only checks == 1).
        let opt = PrintOptions {
            format: FORMAT_HTML,
            expanded: 2,
            columns: 1,
            ..PrintOptions::default()
        };
        let s = render(&t, &opt);
        assert!(
            s.starts_with("<table border=\"1\">\n  <caption>T&amp;</caption>\n  <tr>\n"),
            "{s}"
        );
        assert!(!s.contains("Record 1"), "{s}");

        let empty = Table {
            title: None,
            headers: vec!["a".into()],
            aligns: vec!['l'],
            cells: vec![],
            footers: None,
        };
        let opt = PrintOptions {
            format: FORMAT_HTML,
            expanded: 1,
            ..PrintOptions::default()
        };
        assert_eq!(render(&empty, &opt), "<table border=\"1\">\n</table>\n\n");
    }
    fn numbered_table() -> Table {
        Table {
            title: None,
            headers: vec!["a".into(), "b".into()],
            aligns: vec!['r', 'l'],
            cells: vec![
                vec![Some("1".into()), None],
                vec![Some("2".into()), Some("x".into())],
            ],
            footers: None,
        }
    }

    fn special_table() -> Table {
        Table {
            title: None,
            headers: vec!["a|b".into(), "c&d".into(), "n".into()],
            aligns: vec!['l', 'l', 'r'],
            cells: vec![
                vec![
                    Some("x|y".into()),
                    Some("a&b<tag> %_#${}\\^~{}".into()),
                    Some("1".into()),
                ],
                vec![Some("line1\nline2".into()), Some("  leading".into()), None],
                vec![Some(String::new()), Some("   ".into()), Some("3".into())],
            ],
            footers: None,
        }
    }

    #[test]
    fn asciidoc_text_matches_c() {
        let t = numbered_table();
        let opt = PrintOptions {
            format: FORMAT_ASCIIDOC,
            ..PrintOptions::default()
        };
        assert_eq!(
            render(&t, &opt),
            r#"
[options="header",cols=">l,<l",frame="none"]
|====
^l|a ^l|b
|1 |
|2 |x
|====

....
(2 rows)
....
"#
        );

        let opt = PrintOptions {
            format: FORMAT_ASCIIDOC,
            border: 2,
            ..PrintOptions::default()
        };
        assert_eq!(
            render(&t, &opt),
            r#"
[options="header",cols=">l,<l",frame="all",grid="all"]
|====
^l|a ^l|b
|1 |
|2 |x
|====

....
(2 rows)
....
"#
        );

        let opt = PrintOptions {
            format: FORMAT_ASCIIDOC,
            tuples_only: true,
            ..PrintOptions::default()
        };
        assert_eq!(
            render(&t, &opt),
            r#"
[cols=">l,<l",frame="none"]
|====
|1 |
|2 |x
|====
"#
        );

        let mut titled = numbered_table();
        titled.title = Some("T".into());
        let opt = PrintOptions {
            format: FORMAT_ASCIIDOC,
            ..PrintOptions::default()
        };
        assert_eq!(
            render(&titled, &opt),
            r#"
.T
[options="header",cols=">l,<l",frame="none"]
|====
^l|a ^l|b
|1 |
|2 |x
|====

....
(2 rows)
....
"#
        );

        // Pipes are escaped in headers/cells; whitespace-only cells protect
        // against needless spaces exactly like C.
        let opt = PrintOptions {
            format: FORMAT_ASCIIDOC,
            ..PrintOptions::default()
        };
        assert_eq!(
            render(&special_table(), &opt),
            r#"
[options="header",cols="<l,<l,>l",frame="none"]
|====
^l|a\|b ^l|c&d ^l|n
|x\|y |a&b<tag> %_#${}\^~{} |1
|line1
line2 |  leading |
|  |  |3
|====

....
(3 rows)
....
"#
        );

        let empty = Table {
            title: None,
            headers: vec!["a".into(), "b".into()],
            aligns: vec!['r', 'l'],
            cells: vec![],
            footers: None,
        };
        assert_eq!(
            render(&empty, &opt),
            r#"
[options="header",cols=">l,<l",frame="none"]
|====
^l|a ^l|b
|====

....
(0 rows)
....
"#
        );
    }

    #[test]
    fn asciidoc_vertical_and_footers_match_c() {
        let t = numbered_table();
        let opt = PrintOptions {
            format: FORMAT_ASCIIDOC,
            expanded: 1,
            ..PrintOptions::default()
        };
        assert_eq!(
            render(&t, &opt),
            concat!(
                r#"
[cols="h,l",frame="none"]
|====
2+^|Record 1
<l|a >l|1
<l|b <l|"#,
                " \n",
                r#"2+^|Record 2
<l|a >l|2
<l|b <l|x
|====
"#
            )
        );

        let mut t = numbered_table();
        t.footers = Some(vec!["F1".into(), "F2".into()]);
        let opt = PrintOptions {
            format: FORMAT_ASCIIDOC,
            expanded: 1,
            ..PrintOptions::default()
        };
        assert_eq!(
            render(&t, &opt),
            concat!(
                r#"
[cols="h,l",frame="none"]
|====
2+^|Record 1
<l|a >l|1
<l|b <l|"#,
                " \n",
                r#"2+^|Record 2
<l|a >l|2
<l|b <l|x
|====

....
F1
F2
....
"#
            )
        );
        // Horizontal asciidoc uses explicit footers instead of the default.
        let opt = PrintOptions {
            format: FORMAT_ASCIIDOC,
            ..PrintOptions::default()
        };
        let s = render(&t, &opt);
        assert!(
            s.ends_with("|====\n\n....\nF1\nF2\n....\n") && !s.contains("(2 rows)"),
            "{s}"
        );

        // Vertical asciidoc ignores the default footer and prints explicit
        // footers for tuples-only as well.
        t.footers = None;
        let opt = PrintOptions {
            format: FORMAT_ASCIIDOC,
            expanded: 1,
            tuples_only: true,
            ..PrintOptions::default()
        };
        let s = render(&t, &opt);
        assert!(!s.contains("Record 1"), "{s}");
        assert!(s.contains("2+|\n"), "{s}");
        assert!(!s.contains("(2 rows)"), "{s}");
    }

    #[test]
    fn latex_text_vertical_and_escaping_match_c() {
        let t = numbered_table();
        for (border, expected) in [
            (
                0,
                r#"\begin{tabular}{rl}
\textit{a} & \textit{b} \\
\hline
1 &  \\
2 & x \\
\end{tabular}

\noindent (2 rows) \\

"#,
            ),
            (
                1,
                r#"\begin{tabular}{r | l}
\textit{a} & \textit{b} \\
\hline
1 &  \\
2 & x \\
\end{tabular}

\noindent (2 rows) \\

"#,
            ),
            (
                2,
                r#"\begin{tabular}{| r | l |}
\hline
\textit{a} & \textit{b} \\
\hline
1 &  \\
2 & x \\
\hline
\end{tabular}

\noindent (2 rows) \\

"#,
            ),
            (
                3,
                r#"\begin{tabular}{| r | l |}
\hline
\textit{a} & \textit{b} \\
\hline
1 &  \\
\hline
2 & x \\
\hline
\end{tabular}

\noindent (2 rows) \\

"#,
            ),
        ] {
            let opt = PrintOptions {
                format: FORMAT_LATEX,
                border,
                ..PrintOptions::default()
            };
            assert_eq!(render(&t, &opt), expected, "border={border}");
        }

        let mut titled = numbered_table();
        titled.title = Some("T & <t>".into());
        let opt = PrintOptions {
            format: FORMAT_LATEX,
            ..PrintOptions::default()
        };
        assert_eq!(
            render(&titled, &opt),
            r#"\begin{center}
T \& \textless{}t\textgreater{}
\end{center}

\begin{tabular}{r | l}
\textit{a} & \textit{b} \\
\hline
1 &  \\
2 & x \\
\end{tabular}

\noindent (2 rows) \\

"#
        );

        let opt = PrintOptions {
            format: FORMAT_LATEX,
            ..PrintOptions::default()
        };
        assert_eq!(
            render(&special_table(), &opt),
            r#"\begin{tabular}{l | l | r}
\textit{a\textbar{}b} & \textit{c\&d} & \textit{n} \\
\hline
x\textbar{}y & a\&b\textless{}tag\textgreater{} \%\_\#\$\{\}\textbackslash{}\^{}\~{}\{\} & 1 \\
line1\\line2 &   leading &  \\
 &     & 3 \\
\end{tabular}

\noindent (3 rows) \\

"#
        );

        let opt = PrintOptions {
            format: FORMAT_LATEX,
            expanded: 1,
            ..PrintOptions::default()
        };
        assert_eq!(
            render(&t, &opt),
            concat!(
                r#"\begin{tabular}{c|l}
\multicolumn{2}{c}{\textit{Record 1}} \\
\hline
a & 1 \\
b &  \\
\multicolumn{2}{c}{\textit{Record 2}} \\
\hline
a & 2 \\
b & x \\
\end{tabular}

\noindent"#,
                " \n"
            )
        );

        let opt = PrintOptions {
            format: FORMAT_LATEX,
            expanded: 1,
            border: 0,
            ..PrintOptions::default()
        };
        assert_eq!(
            render(&t, &opt),
            concat!(
                r#"\begin{tabular}{cl}
\multicolumn{2}{c}{\textit{Record 1}} \\
a & 1 \\
b &  \\
\multicolumn{2}{c}{\textit{Record 2}} \\
a & 2 \\
b & x \\
\end{tabular}

\noindent"#,
                " \n"
            )
        );

        let opt = PrintOptions {
            format: FORMAT_LATEX,
            expanded: 1,
            border: 2,
            ..PrintOptions::default()
        };
        assert_eq!(
            render(&t, &opt),
            concat!(
                r#"\begin{tabular}{|c|l|}
\hline
\multicolumn{2}{|c|}{\textit{Record 1}} \\
\hline
a & 1 \\
b &  \\
\hline
\multicolumn{2}{|c|}{\textit{Record 2}} \\
\hline
a & 2 \\
b & x \\
\hline
\end{tabular}

\noindent"#,
                " \n"
            )
        );

        // Vertical latex prints explicit footers only, never the default.
        let mut t = t;
        t.footers = Some(vec!["F1".into()]);
        let s = render(&t, &opt);
        assert!(s.ends_with("\\noindent F1 \\\\\n\n"), "{s}");
        assert!(!s.contains("(2 rows)"), "{s}");
    }

    #[test]
    fn latex_longtable_matches_c() {
        let t = numbered_table();
        let opt = PrintOptions {
            format: FORMAT_LATEX_LONGTABLE,
            ..PrintOptions::default()
        };
        assert_eq!(
            render(&t, &opt),
            r#"\begin{longtable}{r | l}
\small\textbf{\textit{a}} & \small\textbf{\textit{b}} \\
\midrule
\endfirsthead
\small\textbf{\textit{a}} & \small\textbf{\textit{b}} \\
\midrule
\endhead
\raggedright{1}
&
\raggedright{} \tabularnewline
\raggedright{2}
&
\raggedright{x} \tabularnewline
\end{longtable}
"#
        );

        let opt = PrintOptions {
            format: FORMAT_LATEX_LONGTABLE,
            tableattr: Some("0.3 0.7".into()),
            ..PrintOptions::default()
        };
        assert_eq!(
            render(&t, &opt),
            r#"\begin{longtable}{r | p{0.3\textwidth}}
\small\textbf{\textit{a}} & \small\textbf{\textit{b}} \\
\midrule
\endfirsthead
\small\textbf{\textit{a}} & \small\textbf{\textit{b}} \\
\midrule
\endhead
\raggedright{1}
&
\raggedright{} \tabularnewline
\raggedright{2}
&
\raggedright{x} \tabularnewline
\end{longtable}
"#
        );

        let mut t = numbered_table();
        t.headers = vec!["a".into(), "b".into(), "c".into()];
        t.aligns = vec!['r', 'l', 'l'];
        t.cells = vec![vec![Some("1".into()), Some("x".into()), Some("y".into())]];
        // A single token is repeated for later left-aligned columns.
        let opt = PrintOptions {
            format: FORMAT_LATEX_LONGTABLE,
            tableattr: Some("0.3".into()),
            ..PrintOptions::default()
        };
        let s = render(&t, &opt);
        assert!(
            s.starts_with("\\begin{longtable}{r | p{0.3\\textwidth} | p{0.3\\textwidth}}\n"),
            "{s}"
        );

        let opt = PrintOptions {
            format: FORMAT_LATEX_LONGTABLE,
            border: 3,
            ..PrintOptions::default()
        };
        assert_eq!(
            render(&numbered_table(), &opt),
            r#"\begin{longtable}{| r | l |}
\toprule
\small\textbf{\textit{a}} & \small\textbf{\textit{b}} \\
\midrule
\endfirsthead
\toprule
\small\textbf{\textit{a}} & \small\textbf{\textit{b}} \\
\endhead
\bottomrule
\endfoot
\bottomrule
\endlastfoot
\raggedright{1}
&
\raggedright{} \tabularnewline
 \hline
\raggedright{2}
&
\raggedright{x} \tabularnewline
 \hline
\end{longtable}
"#
        );

        let mut titled = numbered_table();
        titled.title = Some("T & <t>".into());
        let opt = PrintOptions {
            format: FORMAT_LATEX_LONGTABLE,
            ..PrintOptions::default()
        };
        let s = render(&titled, &opt);
        assert!(
            s.contains(
                "\\caption[T \\& \\textless{}t\\textgreater{} (Continued)]{T \\& \\textless{}t\\textgreater{}}\n\\endfoot\n\\caption[T \\& \\textless{}t\\textgreater{}]{T \\& \\textless{}t\\textgreater{}}\n\\endlastfoot\n"
            ),
            "{s}"
        );

        let empty = Table {
            title: None,
            headers: vec!["a".into(), "b".into()],
            aligns: vec!['r', 'l'],
            cells: vec![],
            footers: None,
        };
        let opt = PrintOptions {
            format: FORMAT_LATEX_LONGTABLE,
            ..PrintOptions::default()
        };
        assert_eq!(
            render(&empty, &opt),
            r#"\begin{longtable}{r | l}
\small\textbf{\textit{a}} & \small\textbf{\textit{b}} \\
\midrule
\endfirsthead
\small\textbf{\textit{a}} & \small\textbf{\textit{b}} \\
\midrule
\endhead
\end{longtable}
"#
        );

        // expanded latex-longtable uses the vertical latex renderer.
        let opt = PrintOptions {
            format: FORMAT_LATEX_LONGTABLE,
            expanded: 1,
            ..PrintOptions::default()
        };
        assert_eq!(
            render(&numbered_table(), &opt),
            render(
                &numbered_table(),
                &PrintOptions {
                    format: FORMAT_LATEX,
                    expanded: 1,
                    ..PrintOptions::default()
                }
            )
        );
    }

    #[test]
    fn troff_ms_text_vertical_and_escaping_match_c() {
        let t = numbered_table();
        let opt = PrintOptions {
            format: FORMAT_TROFF_MS,
            ..PrintOptions::default()
        };
        assert_eq!(
            render(&t, &opt),
            ".LP\n.TS\ncenter;\nr | l.\n\\fIa\\fP\t\\fIb\\fP\n_\n1\t\n2\tx\n.TE\n.DS L\n(2 rows)\n.DE\n"
        );

        let opt = PrintOptions {
            format: FORMAT_TROFF_MS,
            border: 0,
            ..PrintOptions::default()
        };
        assert_eq!(
            render(&t, &opt),
            ".LP\n.TS\ncenter;\nrl.\n\\fIa\\fP\t\\fIb\\fP\n_\n1\t\n2\tx\n.TE\n.DS L\n(2 rows)\n.DE\n"
        );

        let opt = PrintOptions {
            format: FORMAT_TROFF_MS,
            border: 2,
            ..PrintOptions::default()
        };
        assert_eq!(
            render(&t, &opt),
            ".LP\n.TS\ncenter box;\nr | l.\n\\fIa\\fP\t\\fIb\\fP\n_\n1\t\n2\tx\n.TE\n.DS L\n(2 rows)\n.DE\n"
        );

        let mut titled = numbered_table();
        titled.title = Some("T \\ x".into());
        let opt = PrintOptions {
            format: FORMAT_TROFF_MS,
            ..PrintOptions::default()
        };
        let s = render(&titled, &opt);
        assert!(
            s.starts_with(".LP\n.DS C\nT \\(rs x\n.DE\n.LP\n.TS\n"),
            "{s}"
        );

        let opt = PrintOptions {
            format: FORMAT_TROFF_MS,
            ..PrintOptions::default()
        };
        assert_eq!(
            render(&special_table(), &opt),
            ".LP\n.TS\ncenter;\nl | l | r.\n\\fIa|b\\fP\t\\fIc&d\\fP\t\\fIn\\fP\n_\nx|y\ta&b<tag> %_#${}\\(rs^~{}\t1\nline1\nline2\t  leading\t\n\t   \t3\n.TE\n.DS L\n(3 rows)\n.DE\n"
        );

        let opt = PrintOptions {
            format: FORMAT_TROFF_MS,
            expanded: 1,
            ..PrintOptions::default()
        };
        assert_eq!(
            render(&t, &opt),
            ".LP\n.TS\ncenter;\nc s.\n\\fIRecord 1\\fP\n_\n.T&\nc | l.\na\t1\nb\t\n.T&\nc s.\n\\fIRecord 2\\fP\n_\n.T&\nc | l.\na\t2\nb\tx\n.TE\n.DS L\n.DE\n"
        );

        for (border, expected_body) in [
            (
                0,
                "c s.\n\\fIRecord 1\\fP\n.T&\nc l.\na\t1\nb\t\n.T&\nc s.\n\\fIRecord 2\\fP\n.T&\nc l.\na\t2\nb\tx\n",
            ),
            (
                1,
                "c s.\n\\fIRecord 1\\fP\n_\n.T&\nc | l.\na\t1\nb\t\n.T&\nc s.\n\\fIRecord 2\\fP\n_\n.T&\nc | l.\na\t2\nb\tx\n",
            ),
            (
                2,
                "c s.\n\\fIRecord 1\\fP\n_\n.T&\nc l.\na\t1\nb\t\n_\n.T&\nc s.\n\\fIRecord 2\\fP\n_\n.T&\nc l.\na\t2\nb\tx\n",
            ),
        ] {
            let opt = PrintOptions {
                format: FORMAT_TROFF_MS,
                expanded: 1,
                border,
                ..PrintOptions::default()
            };
            let expected = if border == 2 {
                format!(".LP\n.TS\ncenter box;\n{expected_body}.TE\n.DS L\n.DE\n")
            } else {
                format!(".LP\n.TS\ncenter;\n{expected_body}.TE\n.DS L\n.DE\n")
            };
            assert_eq!(render(&t, &opt), expected, "border={border}");
        }

        let opt = PrintOptions {
            format: FORMAT_TROFF_MS,
            expanded: 1,
            tuples_only: true,
            ..PrintOptions::default()
        };
        assert_eq!(
            render(&t, &opt),
            ".LP\n.TS\ncenter;\nc l;\n_\na\t1\nb\t\n_\na\t2\nb\tx\n.TE\n.DS L\n.DE\n"
        );

        let mut t = t;
        t.footers = Some(vec!["F1".into(), "F2".into()]);
        let opt = PrintOptions {
            format: FORMAT_TROFF_MS,
            ..PrintOptions::default()
        };
        let s = render(&t, &opt);
        assert!(s.ends_with(".TE\n.DS L\nF1\nF2\n.DE\n"), "{s}");
        let opt = PrintOptions {
            format: FORMAT_TROFF_MS,
            expanded: 1,
            ..PrintOptions::default()
        };
        let s = render(&t, &opt);
        assert!(s.ends_with(".TE\n.DS L\nF1\nF2\n.DE\n"), "{s}");

        let empty = Table {
            title: None,
            headers: vec!["a".into(), "b".into()],
            aligns: vec!['r', 'l'],
            cells: vec![],
            footers: None,
        };
        let opt = PrintOptions {
            format: FORMAT_TROFF_MS,
            ..PrintOptions::default()
        };
        assert_eq!(
            render(&empty, &opt),
            ".LP\n.TS\ncenter;\nr | l.\n\\fIa\\fP\t\\fIb\\fP\n_\n.TE\n.DS L\n(0 rows)\n.DE\n"
        );
    }
}
