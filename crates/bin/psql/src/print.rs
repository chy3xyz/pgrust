//! Result rendering in psql's formats (print.c): aligned (border 0/1/2,
//! linestyle ascii), unaligned, csv, and the expanded (\x) variants. Widths
//! are display widths (PQdsplen semantics) computed via the ported wchar crate.

use std::io::Write;

pub const FORMAT_ALIGNED: u8 = 0;
pub const FORMAT_UNALIGNED: u8 = 1;
pub const FORMAT_CSV: u8 = 2;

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
    /// Only "ascii" is rendered; old-ascii/unicode are rejected by \pset.
    pub linestyle: String,
    /// HTML-only attributes; stored and reported, no effect on text output.
    pub tableattr: Option<String>,
    pub numericlocale: bool,
    /// 0 = off, 1 = on (long output), 2 = always. No pager is implemented.
    pub pager: u8,
    pub pager_min_lines: i32,
    pub title: Option<String>,
    pub unicode_border_linestyle: String,
    pub unicode_column_linestyle: String,
    pub unicode_header_linestyle: String,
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

/// Split a cell into display lines (psql treats \n as line break; \r alone
/// is kept as a (zero-width-ish) char — corpus avoids bare \r).
fn cell_lines(s: &str) -> Vec<&str> {
    s.split('\n').collect()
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
    } else if opt.expanded == 1 {
        print_aligned_vertical(t, opt, out)
    } else {
        // expanded == 2 (auto) is resolved inside print_aligned_text once the
        // natural width is known.
        print_aligned_text(t, opt, out)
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
        Some(fs.clone())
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

/// print.c's _print_horizontal_line for the ascii line style.
fn horizontal_line(
    ncolumns: usize,
    widths: &[usize],
    border: usize,
    out: &mut dyn Write,
) -> std::io::Result<()> {
    match border {
        0 => {
            for (j, w) in widths.iter().enumerate().take(ncolumns) {
                if j > 0 {
                    out.write_all(b" ")?;
                }
                out.write_all("-".repeat(*w).as_bytes())?;
            }
            out.write_all(b"\n")?;
        }
        1 => {
            if ncolumns == 0 {
                out.write_all(b"--\n")?;
                return Ok(());
            }
            out.write_all(b"-")?;
            for j in 0..ncolumns {
                if j > 0 {
                    out.write_all(b"-+-")?;
                }
                out.write_all("-".repeat(widths[j]).as_bytes())?;
            }
            out.write_all(b"-\n")?;
        }
        _ => {
            if ncolumns == 0 {
                out.write_all(b"+--+\n")?;
                return Ok(());
            }
            out.write_all(b"+-")?;
            for j in 0..ncolumns {
                if j > 0 {
                    out.write_all(b"-+-")?;
                }
                out.write_all("-".repeat(widths[j]).as_bytes())?;
            }
            out.write_all(b"-+\n")?;
        }
    }
    Ok(())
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

    // Neutralize control chars in server-controlled headers exactly as
    // upstream pg_wcsformat does (terminal escape-injection defense), before
    // any width computation so widths reflect the displayed text.
    let headers: Vec<String> = t.headers.iter().map(|h| wcsformat(h)).collect();
    let header_lines: Vec<Vec<&str>> = headers.iter().map(|h| cell_lines(h)).collect();

    // Resolve cell text (NULL replacement) once, then neutralize control chars
    // the same way upstream pg_wcsformat does.
    let resolved: Vec<Vec<String>> = t
        .cells
        .iter()
        .map(|row| {
            row.iter()
                .map(|c| wcsformat(c.as_deref().unwrap_or(&opt.null_string)))
                .collect()
        })
        .collect();

    // Column widths: max over header lines and all cell lines (upstream
    // includes the headers even in tuples-only mode).
    let mut header_widths: Vec<usize> = vec![0; ncols];
    let mut widths: Vec<usize> = vec![0; ncols];
    for j in 0..ncols {
        for line in &header_lines[j] {
            let w = dsplen(line);
            header_widths[j] = header_widths[j].max(w);
            widths[j] = widths[j].max(w);
        }
    }
    for row in &resolved {
        for (j, cell) in row.iter().enumerate() {
            if j >= ncols {
                continue;
            }
            for line in cell_lines(cell) {
                widths[j] = widths[j].max(dsplen(line));
            }
        }
    }

    // expanded == 2 (auto): escape to vertical mode if the natural width
    // exceeds \pset columns (print.c print_aligned_text).
    if opt.expanded == 2 && opt.columns > 0 && ncols > 1 {
        let base = border_base_width(ncols, border);
        let width_total = base + widths.iter().sum::<usize>();
        let total_header_width = base + header_widths.iter().sum::<usize>();
        let cols = opt.columns as usize;
        if cols < total_header_width || cols < width_total {
            return print_aligned_vertical(t, opt, out);
        }
    }

    let total_width: usize = if ncols > 0 {
        border_base_width(ncols, border) + widths.iter().sum::<usize>()
    } else {
        0
    };
    if !opt.tuples_only {
        if let Some(title) = &t.title {
            // Centered over the total table width.
            let tw = dsplen(title);
            let lpad = if total_width > tw {
                (total_width - tw) / 2
            } else {
                0
            };
            writeln!(out, "{}{}", " ".repeat(lpad), title)?;
        }
        if border == 2 {
            horizontal_line(ncols, &widths, border, out)?;
        }
        if ncols > 0 {
            let max_h = header_lines.iter().map(|l| l.len()).max().unwrap_or(0);
            for hl in 0..max_h {
                if border == 2 {
                    out.write_all(b"|")?;
                }
                for j in 0..ncols {
                    if border != 0 {
                        out.write_all(b" ")?;
                    }
                    let lines = &header_lines[j];
                    if let Some(htext) = lines.get(hl).copied() {
                        let hw = dsplen(htext);
                        let nb = widths[j].saturating_sub(hw);
                        let l = nb / 2;
                        let r = nb - l;
                        out.write_all(" ".repeat(l).as_bytes())?;
                        out.write_all(htext.as_bytes())?;
                        out.write_all(" ".repeat(r).as_bytes())?;
                        let more = hl + 1 < lines.len();
                        out.write_all(if more { b"+" } else { b" " })?;
                    } else {
                        out.write_all(" ".repeat(widths[j]).as_bytes())?;
                        out.write_all(b" ")?;
                    }
                    if border != 0 && j + 1 < ncols {
                        out.write_all(b"|")?;
                    }
                }
                if border == 2 {
                    out.write_all(b"|")?;
                }
                out.write_all(b"\n")?;
            }
        }
        horizontal_line(ncols, &widths, border, out)?;
    }

    for row in &resolved {
        if ncols == 0 {
            continue;
        }
        // Split every cell into lines; emit max-line-count physical lines.
        let split: Vec<Vec<&str>> = row.iter().map(|c| cell_lines(c)).collect();
        let nlines = split.iter().map(|l| l.len()).max().unwrap_or(1);
        for ln in 0..nlines {
            if border == 2 {
                out.write_all(b"|")?;
            }
            for j in 0..ncols {
                let lines = &split[j];
                let cell_line = lines.get(ln).copied();
                let has_more = ln + 1 < lines.len();
                let last = j + 1 == ncols;
                let finalspaces = border == 2 || !last;
                let right = t.aligns.get(j) == Some(&'r');
                if border != 0 {
                    out.write_all(b" ")?;
                }
                if let Some(line) = cell_line {
                    let w = dsplen(line);
                    let pad = widths[j].saturating_sub(w);
                    if right {
                        out.write_all(" ".repeat(pad).as_bytes())?;
                        out.write_all(line.as_bytes())?;
                    } else {
                        out.write_all(line.as_bytes())?;
                        if finalspaces || has_more {
                            out.write_all(" ".repeat(pad).as_bytes())?;
                        }
                    }
                } else if finalspaces {
                    out.write_all(" ".repeat(widths[j]).as_bytes())?;
                }
                if has_more {
                    out.write_all(b"+")?;
                } else if border == 2 || !last {
                    out.write_all(b" ")?;
                }
                if border != 0 && !last {
                    out.write_all(b"|")?;
                }
            }
            if border == 2 {
                out.write_all(b"|")?;
            }
            out.write_all(b"\n")?;
        }
    }

    if border == 2 {
        horizontal_line(ncols, &widths, border, out)?;
    }
    if !opt.tuples_only {
        if let Some(fs) = footers_with_default(t, opt) {
            for f in fs {
                writeln!(out, "{f}")?;
            }
        }
    }
    writeln!(out)?;
    Ok(())
}

/// print_aligned_vertical_line for the ascii line style (border 0/1/2).
fn aligned_vertical_record_line(
    record: Option<usize>,
    hwidth: usize,
    dwidth: usize,
    border: usize,
    out: &mut dyn Write,
) -> std::io::Result<()> {
    let mut line = String::new();
    if border == 2 {
        line.push_str("+-");
    } else if border == 1 {
        line.push('-');
    }
    let text = match record {
        Some(n) if border == 0 => format!("* Record {n}"),
        Some(n) => format!("[ RECORD {n} ]"),
        None => String::new(),
    };
    let mut reclen = text.chars().count() as i64;
    line.push_str(&text);
    if border != 2 {
        reclen += 1;
    }
    let mut i = reclen;
    while i < hwidth as i64 {
        line.push(if border > 0 { '-' } else { ' ' });
        i += 1;
    }
    reclen -= hwidth as i64;
    if border > 0 {
        if reclen <= 0 {
            line.push('-');
        }
        reclen -= 1;
        if reclen <= 0 {
            line.push('+');
        }
        reclen -= 1;
        if reclen <= 0 {
            line.push('-');
        }
        reclen -= 1;
    } else if reclen <= 0 {
        line.push(' ');
    } else {
        reclen -= 1;
    }
    if reclen < 0 {
        reclen = 0;
    }
    let dw = (dwidth as i64).max(reclen);
    let mut i = reclen;
    while i < dw {
        line.push(if border > 0 { '-' } else { ' ' });
        i += 1;
    }
    if border == 2 {
        line.push_str("-+");
    }
    writeln!(out, "{line}")?;
    Ok(())
}

fn print_aligned_vertical(
    t: &Table,
    opt: &PrintOptions,
    out: &mut dyn Write,
) -> std::io::Result<()> {
    let ncols = t.headers.len();
    let border = clamp_border(opt.border);
    let headers: Vec<String> = t.headers.iter().map(|h| wcsformat(h)).collect();
    let header_lines: Vec<Vec<&str>> = headers.iter().map(|h| cell_lines(h)).collect();
    let resolved: Vec<Vec<String>> = t
        .cells
        .iter()
        .map(|row| {
            row.iter()
                .map(|c| wcsformat(c.as_deref().unwrap_or(&opt.null_string)))
                .collect()
        })
        .collect();

    let hmultiline = header_lines.iter().any(|l| l.len() > 1);
    let dmultiline = resolved.iter().flatten().any(|c| cell_lines(c).len() > 1);
    let hwidth = header_lines
        .iter()
        .flat_map(|l| l.iter())
        .map(|l| dsplen(l))
        .max()
        .unwrap_or(0);
    let dwidth_content = resolved
        .iter()
        .flatten()
        .flat_map(|c| cell_lines(c))
        .map(dsplen)
        .max()
        .unwrap_or(0);

    let mut swidth = match border {
        0 => 1 + usize::from(hmultiline),
        1 => 3,
        _ => 7,
    };
    if dmultiline && border < 2 {
        swidth += 1;
    }
    let rwidth = if opt.tuples_only {
        0
    } else {
        let digits = if resolved.is_empty() {
            1
        } else {
            resolved.len().to_string().len()
        };
        digits
            + match border {
                0 => 9,
                1 => 12,
                _ => 15,
            }
    };
    let width = (hwidth + swidth + dwidth_content).max(rwidth);
    let dwidth = width - hwidth - swidth;

    if !opt.tuples_only {
        if let Some(title) = &t.title {
            writeln!(out, "{title}")?;
        }
    }
    if t.cells.is_empty() {
        if !opt.tuples_only {
            if let Some(fs) = footers_with_default(t, opt) {
                for f in fs {
                    writeln!(out, "{f}")?;
                }
            }
        }
        writeln!(out)?;
        return Ok(());
    }

    for (ri, row) in resolved.iter().enumerate() {
        if !opt.tuples_only {
            aligned_vertical_record_line(Some(ri + 1), hwidth, dwidth, border, out)?;
        } else if ri != 0 || border == 2 {
            aligned_vertical_record_line(None, hwidth, dwidth, border, out)?;
        }
        for j in 0..ncols {
            let hlines = &header_lines[j];
            let dlines = cell_lines(&row[j]);
            let mut hline_idx = 0usize;
            let mut dline_idx = 0usize;
            let mut hcomplete = false;
            let mut dcomplete = false;
            while !dcomplete || !hcomplete {
                if border == 2 {
                    out.write_all(b"|")?;
                }
                // Header part.
                if !hcomplete {
                    if let Some(htext) = hlines.get(hline_idx).copied() {
                        if border == 2 {
                            out.write_all(b" ")?;
                        }
                        let hw = dsplen(htext);
                        out.write_all(htext.as_bytes())?;
                        out.write_all(" ".repeat(hwidth.saturating_sub(hw)).as_bytes())?;
                        let more = hline_idx + 1 < hlines.len();
                        if more {
                            if border > 0 || hmultiline {
                                out.write_all(b"+")?;
                            }
                            hline_idx += 1;
                        } else {
                            if border > 0 || hmultiline {
                                out.write_all(b" ")?;
                            }
                            hcomplete = true;
                        }
                    } else {
                        hcomplete = true;
                    }
                } else {
                    let mut sw = hwidth + border;
                    if border == 0 && hmultiline {
                        sw += 1;
                    }
                    out.write_all(" ".repeat(sw).as_bytes())?;
                }
                // Separator.
                if border > 0 {
                    out.write_all(b"|")?;
                }
                // Data part.
                if !dcomplete {
                    if let Some(dtext) = dlines.get(dline_idx).copied() {
                        out.write_all(b" ")?;
                        let w = dsplen(dtext);
                        let consumed = w.min(dwidth);
                        out.write_all(dtext.as_bytes())?;
                        let pad = dwidth.saturating_sub(consumed);
                        let more = dline_idx + 1 < dlines.len();
                        if more {
                            if border > 1 || dmultiline {
                                out.write_all(" ".repeat(pad).as_bytes())?;
                                out.write_all(b"+")?;
                            }
                            dline_idx += 1;
                        } else {
                            if border > 1 {
                                out.write_all(" ".repeat(pad).as_bytes())?;
                                out.write_all(b" ")?;
                            }
                            dcomplete = true;
                        }
                        if border == 2 {
                            out.write_all(b"|")?;
                        }
                        out.write_all(b"\n")?;
                    } else {
                        dcomplete = true;
                    }
                } else if border < 2 {
                    out.write_all(b"\n")?;
                } else {
                    out.write_all(" ".repeat(dwidth + 2).as_bytes())?;
                    out.write_all(b"|\n")?;
                }
            }
        }
    }

    if border == 2 {
        aligned_vertical_record_line(None, hwidth, dwidth, border, out)?;
    }
    if !opt.tuples_only {
        if let Some(fs) = &t.footers {
            if border < 2 {
                writeln!(out)?;
            }
            for f in fs {
                writeln!(out, "{f}")?;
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
            write!(out, "{recordsep}")?;
            for f in fs {
                write!(out, "{recordsep}{f}")?;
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
}
