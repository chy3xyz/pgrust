//! Meta-command (backslash command) parsing and execution, mirroring psql's
//! command.c semantics for the increment-1 command set:
//!   \q \c[onnect] \conninfo \l \d \dt \di \dv \ds \df \dn \? \timing \x \a
//!   \echo \i \set \unset \pset \H/\html \T \C \f
//! Everything else gets psql's "invalid command" error; the deliberately
//! unimplemented psql features (\copy, \gexec, crosstabview, \h, large
//! objects) get a clean "not supported" message instead of a half port.
//! \pset implements the core print options (see do_pset); unsupported
//! formats/line styles/xheader widths fail with a clear error rather than
//! silently rendering the wrong layout.

use std::io::{BufRead as _, Write as _};
use std::process::Command;

use crate::input::InputStack;
use crate::lexer::ScanState;
use crate::proto::PipelineStatus;
use crate::{describe, do_connect, help, print, ConnParams, PsqlState, SendMode};

/// One parsed option token, with psql's OT_NORMAL quoting: single quotes
/// stripped (with escape processing), double quotes KEPT (patterns need
/// them), :var expanded outside quotes. Returns (value, quoted) where
/// quoted records whether a real quote led to the value (for \echo -n).
fn scan_option_q(
    rest: &mut &str,
    vars: &std::collections::HashMap<String, String>,
    strip_semicolon: bool,
    filepipe: bool,
) -> Option<(String, bool)> {
    let s = rest.trim_start();
    if s.is_empty() || s.starts_with('\\') {
        *rest = s;
        return None;
    }
    // OT_FILEPIPE: an argument beginning with '|' consumes the whole rest
    // of the line (xslashwholeline), with no variable/quote processing.
    if filepipe && s.starts_with('|') {
        let mut out = s.to_string();
        if strip_semicolon {
            while out.ends_with(';')
                || out
                    .chars()
                    .last()
                    .map(|c| c.is_ascii_whitespace())
                    .unwrap_or(false)
            {
                out.pop();
            }
        }
        *rest = "";
        return Some((out, false));
    }
    let chars: Vec<char> = s.chars().collect();
    let mut i = 0usize;
    let n = chars.len();
    let mut out = String::new();
    let mut had_quote = false;
    let mut was_quoted = false;
    // Counts trailing output bytes that came from unquoted text, mirroring
    // psqlscanslash.l's unquoted_option_chars for trailing-';' stripping.
    let mut unquoted_tail = 0usize;
    while i < n {
        let c = chars[i];
        match c {
            ' ' | '\t' => break,
            '\\' => break, // next backslash command starts here
            '\'' => {
                had_quote = true;
                was_quoted = true;
                unquoted_tail = 0;
                i += 1;
                while i < n {
                    let q = chars[i];
                    if q == '\'' {
                        if i + 1 < n && chars[i + 1] == '\'' {
                            out.push('\'');
                            i += 2;
                            continue;
                        }
                        i += 1;
                        break;
                    } else if q == '\\' && i + 1 < n {
                        // C-style escapes inside single quotes.
                        let e = chars[i + 1];
                        out.push(match e {
                            'n' => '\n',
                            't' => '\t',
                            'r' => '\r',
                            'b' => '\u{8}',
                            'f' => '\u{c}',
                            _ => e,
                        });
                        i += 2;
                    } else {
                        out.push(q);
                        i += 1;
                    }
                }
            }
            '"' => {
                // Copied verbatim INCLUDING the quotes.
                had_quote = true;
                was_quoted = true;
                unquoted_tail = 0;
                out.push('"');
                i += 1;
                while i < n {
                    let q = chars[i];
                    out.push(q);
                    i += 1;
                    if q == '"' {
                        break;
                    }
                }
            }
            ':' if i + 1 < n && (chars[i + 1].is_alphanumeric() || chars[i + 1] == '_') => {
                let mut j = i + 1;
                while j < n && (chars[j].is_alphanumeric() || chars[j] == '_') {
                    j += 1;
                }
                let name: String = chars[i + 1..j].iter().collect();
                had_quote = true;
                unquoted_tail = 0;
                if let Some(v) = vars.get(&name) {
                    out.push_str(v);
                } else {
                    for &ch in &chars[i..j] {
                        out.push(ch);
                    }
                }
                i = j;
            }
            _ => {
                out.push(c);
                unquoted_tail += c.len_utf8();
                i += 1;
            }
        }
    }
    if strip_semicolon {
        while unquoted_tail > 0 && out.ends_with(';') {
            out.pop();
            unquoted_tail -= 1;
        }
    }
    *rest = &s[chars[..i].iter().map(|c| c.len_utf8()).sum::<usize>()..];
    if out.is_empty() && !had_quote {
        None
    } else {
        Some((out, was_quoted))
    }
}

#[allow(dead_code)]
fn scan_option(
    rest: &mut &str,
    vars: &std::collections::HashMap<String, String>,
    strip_semicolon: bool,
) -> Option<String> {
    scan_option_q(rest, vars, strip_semicolon, false).map(|(s, _)| s)
}

/// Valid psql variable name (variables.c valid_variable_name).
pub fn valid_variable_name(name: &str) -> bool {
    !name.is_empty()
        && name
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || c == '_' || (c as u32) >= 0x80)
}

/// SetVariable (variables.c): validate the name, unsets when value is None,
/// reports invalid names like C.
pub fn set_variable_checked(
    vars: &mut std::collections::HashMap<String, String>,
    name: &str,
    value: Option<String>,
) -> bool {
    if !valid_variable_name(name) {
        if value.is_none() {
            return true;
        }
        eprintln!("invalid variable name: \"{name}\"");
        return false;
    }
    match value {
        Some(v) => {
            vars.insert(name.to_string(), v);
        }
        None => {
            vars.remove(name);
        }
    }
    true
}

/// Variables with assign hooks in C psql; \gset warns and skips them.
pub fn is_special_variable(name: &str) -> bool {
    matches!(
        name,
        "AUTOCOMMIT"
            | "ON_ERROR_STOP"
            | "QUIET"
            | "SINGLELINE"
            | "SINGLESTEP"
            | "FETCH_COUNT"
            | "HISTFILE"
            | "HISTSIZE"
            | "IGNOREEOF"
            | "ECHO"
            | "ECHO_HIDDEN"
            | "ON_ERROR_ROLLBACK"
            | "COMP_KEYWORD_CASE"
            | "HISTCONTROL"
            | "PROMPT1"
            | "PROMPT2"
            | "PROMPT3"
            | "VERBOSITY"
            | "SHOW_ALL_RESULTS"
            | "SHOW_CONTEXT"
            | "HIDE_TOAST_COMPRESSION"
            | "HIDE_TABLEAM"
            | "WATCH_INTERVAL"
    )
}

/// conditional_active (fe_utils/conditional.c).
pub fn conditional_active(st: &PsqlState) -> bool {
    match st.cond_stack.last().map(|f| f.state) {
        None | Some(crate::IfState::True) | Some(crate::IfState::ElseTrue) => true,
        _ => false,
    }
}

/// expand_tilde (common.c): ~ and ~/ use HOME; ~user uses getpwnam.
fn expand_tilde(filename: &str) -> String {
    if !filename.starts_with('~') {
        return filename.to_string();
    }
    let (user, rest) = match filename.find('/') {
        Some(i) => (&filename[1..i], &filename[i..]),
        None => (&filename[1..], ""),
    };
    let home = if user.is_empty() {
        std::env::var("HOME").ok().filter(|v| !v.is_empty())
    } else {
        #[cfg(unix)]
        {
            let cuser = std::ffi::CString::new(user).ok();
            cuser.and_then(|cu| unsafe {
                let pw = libc::getpwnam(cu.as_ptr());
                if pw.is_null() || (*pw).pw_dir.is_null() {
                    None
                } else {
                    Some(
                        std::ffi::CStr::from_ptr((*pw).pw_dir)
                            .to_string_lossy()
                            .into_owned(),
                    )
                }
            })
        }
        #[cfg(not(unix))]
        {
            None
        }
    };
    match home {
        Some(h) if !h.is_empty() => format!("{h}{rest}"),
        _ => filename.to_string(),
    }
}

fn home_dir() -> Option<String> {
    if let Ok(h) = std::env::var("HOME") {
        if !h.is_empty() {
            return Some(h);
        }
    }
    #[cfg(unix)]
    unsafe {
        let pw = libc::getpwuid(libc::geteuid());
        if !pw.is_null() && !(*pw).pw_dir.is_null() {
            return Some(
                std::ffi::CStr::from_ptr((*pw).pw_dir)
                    .to_string_lossy()
                    .into_owned(),
            );
        }
    }
    None
}

/// Execute one backslash line (without the leading '\'). May contain a
/// chained further command after this one's arguments.
pub fn exec_meta(st: &mut PsqlState, line: &str, input: &mut InputStack, scan: &mut ScanState) {
    let mut rest = line;
    // Command word: everything up to whitespace or backslash.
    let cmd_end = rest
        .char_indices()
        .find(|(_, c)| c.is_whitespace() || *c == '\\')
        .map(|(i, _)| i)
        .unwrap_or(rest.len());
    let cmd = &rest[..cmd_end];
    rest = &rest[cmd_end..];
    if cmd.is_empty() {
        // "\\" alone: psql's separator; nothing to do.
        return;
    }
    // In inactive \if branches, variable substitution is suppressed. \elif
    // in a false branch is about to evaluate its expression, so it gets
    // normal expansion.
    let active = conditional_active(st);
    let expand = active
        || (cmd == "elif"
            && matches!(
                st.cond_stack.last().map(|f| f.state),
                Some(crate::IfState::False)
            ));
    let vars = if expand {
        st.vars.clone()
    } else {
        std::collections::HashMap::new()
    };
    let mut opts: Vec<String> = Vec::new();
    let mut opt_quoted: Vec<bool> = Vec::new();
    let mut opt_rest = rest;
    // Pre-scan all options (commands consume what they need). C scans the
    // first argument of \C, \t, \x, and \o with trailing unquoted
    // semicolons stripped, and every \watch option likewise. \o/\g/\gx use
    // OT_FILEPIPE. \copy, \h/\help, and \! take the whole rest of the line
    // (OT_WHOLE_LINE), with no option splitting or chained command.
    let strip_first_semicolon = matches!(cmd, "C" | "t" | "x" | "o" | "out");
    let strip_watch_semicolon = cmd == "watch";
    let filepipe = matches!(cmd, "o" | "out" | "g" | "gx");
    let whole_line = cmd == "!" || matches!(cmd, "h" | "help") || cmd.eq_ignore_ascii_case("copy");
    if !whole_line {
        loop {
            let before = opt_rest;
            let strip = (strip_first_semicolon && opts.is_empty()) || strip_watch_semicolon;
            match scan_option_q(&mut opt_rest, &vars, strip, filepipe) {
                Some((o, q)) => {
                    opts.push(o);
                    opt_quoted.push(q);
                }
                None => {
                    opt_rest = before.trim_start();
                    break;
                }
            }
        }
    }
    let chained = if whole_line {
        None
    } else {
        opt_rest.strip_prefix('\\').map(|s| s.to_string())
    };

    dispatch(st, cmd, &opts, &opt_quoted, rest.trim_start(), input, scan);

    if let Some(next) = chained {
        if !next.is_empty() {
            exec_meta(st, &next, input, scan);
        }
    }
}

fn on_off(b: bool) -> &'static str {
    if b {
        "on"
    } else {
        "off"
    }
}

/// ParseVariableBool (variables.c) without emitting its diagnostic, so CLI
/// option parsing can attach psql's "psql: error:" prefix.
fn parse_bool_value(v: &str) -> Option<bool> {
    // true/false/yes/no/on/off/1/0 and unique prefixes, case-insensitive.
    // "o" is not unique enough for on/off.
    let lower = v.to_ascii_lowercase();
    if !lower.is_empty() && "true".starts_with(&lower) {
        Some(true)
    } else if !lower.is_empty() && "false".starts_with(&lower) {
        Some(false)
    } else if !lower.is_empty() && "yes".starts_with(&lower) {
        Some(true)
    } else if !lower.is_empty() && "no".starts_with(&lower) {
        Some(false)
    } else if lower == "on" {
        Some(true)
    } else if lower.len() >= 2 && "off".starts_with(&lower) {
        Some(false)
    } else if lower == "1" {
        Some(true)
    } else if lower == "0" {
        Some(false)
    } else {
        None
    }
}

fn parse_bool(v: &str, name: Option<&str>) -> Option<bool> {
    let result = parse_bool_value(v);
    if result.is_none() {
        if let Some(n) = name {
            eprintln!("unrecognized value \"{v}\" for \"{n}\": Boolean expected");
        }
    }
    result
}

fn ci_prefix(name: &str, value: &str) -> bool {
    // pg_strncasecmp(name, value, strlen(value)) == 0
    let v = value.as_bytes();
    v.len() <= name.len() && name.as_bytes()[..v.len()].eq_ignore_ascii_case(v)
}

/// C atoi(): optional whitespace/sign, decimal digits, stop at first
/// non-digit; no error reporting.
fn atoi_c(s: &str) -> i32 {
    let b = s.as_bytes();
    let mut i = 0;
    while i < b.len() && b[i].is_ascii_whitespace() {
        i += 1;
    }
    let mut neg = false;
    if i < b.len() && (b[i] == b'+' || b[i] == b'-') {
        neg = b[i] == b'-';
        i += 1;
    }
    let start = i;
    let mut val: i64 = 0;
    while i < b.len() && b[i].is_ascii_digit() {
        val = val.saturating_mul(10).saturating_add((b[i] - b'0') as i64);
        i += 1;
    }
    if i == start {
        return 0;
    }
    if neg {
        val = -val;
    }
    val as i32
}

/// \getresults [NUM_RES]: C's exec_command_getresults parses the optional
/// argument with atoi(), rejects negatives, and treats no argument as 0 (all
/// currently available results).
fn getresults_requested(opt: Option<&str>) -> Result<i32, ()> {
    match opt {
        None => Ok(0),
        Some(o) => {
            let n = atoi_c(o);
            if n < 0 {
                Err(())
            } else {
                Ok(n)
            }
        }
    }
}

/// ParseVariableNum (variables.c): base-0 integer, no trailing garbage.
fn parse_int_c(s: &str) -> Option<i32> {
    let t = s.trim_start();
    if t.is_empty() {
        return None;
    }
    let (neg, rest) = match t.as_bytes()[0] {
        b'-' => (true, &t[1..]),
        b'+' => (false, &t[1..]),
        _ => (false, t),
    };
    let (radix, digits) =
        if let Some(r) = rest.strip_prefix("0x").or_else(|| rest.strip_prefix("0X")) {
            (16, r)
        } else if rest.len() > 1 && rest.starts_with('0') {
            (8, &rest[1..])
        } else {
            (10, rest)
        };
    if digits.is_empty() {
        return None;
    }
    let mut val: i64 = 0;
    for c in digits.chars() {
        let d = c.to_digit(radix)?;
        val = val.checked_mul(radix as i64)?.checked_add(d as i64)?;
    }
    if neg {
        val = -val;
    }
    if val < i32::MIN as i64 || val > i32::MAX as i64 {
        return None;
    }
    Some(val as i32)
}

fn pset_quoted_string(s: &str) -> String {
    let mut out = String::with_capacity(s.len() + 2);
    out.push('\'');
    for c in s.chars() {
        match c {
            '\n' => out.push_str("\\n"),
            '\'' => out.push_str("\\'"),
            _ => out.push(c),
        }
    }
    out.push('\'');
    out
}

fn pset_bool_string(b: bool) -> &'static str {
    if b {
        "on"
    } else {
        "off"
    }
}

/// pset_value_string (command.c): the value shown by no-argument \pset.
fn pset_value_string(param: &str, popt: &print::PrintOptions) -> String {
    match param {
        "border" => format!("{}", popt.border),
        "columns" => format!("{}", popt.columns),
        "csv_fieldsep" => pset_quoted_string(&popt.csv_fieldsep),
        "expanded" => {
            if popt.expanded == 2 {
                "auto".to_string()
            } else {
                pset_bool_string(popt.expanded == 1).to_string()
            }
        }
        "fieldsep" => pset_quoted_string(&popt.fieldsep),
        "fieldsep_zero" => pset_bool_string(popt.fieldsep_zero).to_string(),
        "footer" => pset_bool_string(popt.default_footer).to_string(),
        "format" => print::format_name(popt.format).to_string(),
        "linestyle" => popt.linestyle.clone(),
        "null" => pset_quoted_string(&popt.null_string),
        "numericlocale" => pset_bool_string(popt.numericlocale).to_string(),
        "pager" => format!("{}", popt.pager),
        "pager_min_lines" => format!("{}", popt.pager_min_lines),
        "recordsep" => pset_quoted_string(&popt.recordsep),
        "recordsep_zero" => pset_bool_string(popt.recordsep_zero).to_string(),
        "tableattr" => popt
            .tableattr
            .as_deref()
            .map(pset_quoted_string)
            .unwrap_or_default(),
        "title" => popt
            .title
            .as_deref()
            .map(pset_quoted_string)
            .unwrap_or_default(),
        "tuples_only" => pset_bool_string(popt.tuples_only).to_string(),
        "unicode_border_linestyle" => popt.unicode_border_linestyle.clone(),
        "unicode_column_linestyle" => popt.unicode_column_linestyle.clone(),
        "unicode_header_linestyle" => popt.unicode_header_linestyle.clone(),
        "xheader_width" => popt.xheader_width.clone(),
        _ => "ERROR".to_string(),
    }
}

fn print_pset_list(popt: &print::PrintOptions) {
    const LIST: [&str; 22] = [
        "border",
        "columns",
        "csv_fieldsep",
        "expanded",
        "fieldsep",
        "fieldsep_zero",
        "footer",
        "format",
        "linestyle",
        "null",
        "numericlocale",
        "pager",
        "pager_min_lines",
        "recordsep",
        "recordsep_zero",
        "tableattr",
        "title",
        "tuples_only",
        "unicode_border_linestyle",
        "unicode_column_linestyle",
        "unicode_header_linestyle",
        "xheader_width",
    ];
    for name in LIST {
        println!("{:<24} {}", name, pset_value_string(name, popt));
    }
}

/// printPsetInfo (command.c).
fn print_pset_info(param: &str, popt: &print::PrintOptions) {
    match param {
        "border" => println!("Border style is {}.", popt.border),
        "columns" => {
            if popt.columns == 0 {
                println!("Target width is unset.");
            } else {
                println!("Target width is {}.", popt.columns);
            }
        }
        "x" | "expanded" | "vertical" => {
            if popt.expanded == 1 {
                println!("Expanded display is on.");
            } else if popt.expanded == 2 {
                println!("Expanded display is used automatically.");
            } else {
                println!("Expanded display is off.");
            }
        }
        "xheader_width" => {
            if matches!(popt.xheader_width.as_str(), "full" | "column" | "page") {
                println!("Expanded header width is \"{}\".", popt.xheader_width);
            } else {
                println!("Expanded header width is {}.", popt.xheader_width);
            }
        }
        "csv_fieldsep" => {
            println!("Field separator for CSV is \"{}\".", popt.csv_fieldsep);
        }
        "fieldsep" => {
            if popt.fieldsep_zero {
                println!("Field separator is zero byte.");
            } else {
                println!("Field separator is \"{}\".", popt.fieldsep);
            }
        }
        "fieldsep_zero" => println!("Field separator is zero byte."),
        "footer" => {
            if popt.default_footer {
                println!("Default footer is on.");
            } else {
                println!("Default footer is off.");
            }
        }
        "format" => {
            println!("Output format is {}.", print::format_name(popt.format));
        }
        "linestyle" => println!("Line style is {}.", popt.linestyle),
        "null" => println!("Null display is \"{}\".", popt.null_string),
        "numericlocale" => {
            if popt.numericlocale {
                println!("Locale-adjusted numeric output is on.");
            } else {
                println!("Locale-adjusted numeric output is off.");
            }
        }
        "pager" => {
            if popt.pager == 1 {
                println!("Pager is used for long output.");
            } else if popt.pager == 2 {
                println!("Pager is always used.");
            } else {
                println!("Pager usage is off.");
            }
        }
        "pager_min_lines" => {
            if popt.pager_min_lines == 1 {
                println!("Pager won't be used for less than 1 line.");
            } else {
                println!(
                    "Pager won't be used for less than {} lines.",
                    popt.pager_min_lines
                );
            }
        }
        "recordsep" => {
            if popt.recordsep_zero {
                println!("Record separator is zero byte.");
            } else if popt.recordsep == "\n" {
                println!("Record separator is <newline>.");
            } else {
                println!("Record separator is \"{}\".", popt.recordsep);
            }
        }
        "recordsep_zero" => println!("Record separator is zero byte."),
        "T" | "tableattr" => {
            if let Some(a) = &popt.tableattr {
                println!("Table attributes are \"{a}\".");
            } else {
                println!("Table attributes unset.");
            }
        }
        "C" | "title" => {
            if let Some(t) = &popt.title {
                println!("Title is \"{t}\".");
            } else {
                println!("Title is unset.");
            }
        }
        "t" | "tuples_only" => {
            if popt.tuples_only {
                println!("Tuples only is on.");
            } else {
                println!("Tuples only is off.");
            }
        }
        "unicode_border_linestyle" => {
            println!(
                "Unicode border line style is \"{}\".",
                popt.unicode_border_linestyle
            );
        }
        "unicode_column_linestyle" => {
            println!(
                "Unicode column line style is \"{}\".",
                popt.unicode_column_linestyle
            );
        }
        "unicode_header_linestyle" => {
            println!(
                "Unicode header line style is \"{}\".",
                popt.unicode_header_linestyle
            );
        }
        _ => eprintln!("\\pset: unknown option: {param}"),
    }
}

/// do_pset (command.c): set one printing parameter and (unless quiet) report
/// the new state. Returns false on invalid option/value.
fn do_pset(popt: &mut print::PrintOptions, param: &str, value: Option<&str>, quiet: bool) -> bool {
    let mut errors = Vec::new();
    let ok = do_pset_impl(popt, param, value, quiet, &mut errors);
    for e in &errors {
        eprintln!("{e}");
    }
    ok
}

/// Apply one command-line `-P/--pset` argument exactly like startup.c's
/// case 'P': split at the first '=' (no '=' means no value, e.g. a toggle),
/// run quietly, and prefix diagnostics with psql's "psql: error:". The caller
/// exits 1 on failure after printing the matching pg_fatal line.
pub(crate) fn do_pset_cli(popt: &mut print::PrintOptions, optarg: &str) -> bool {
    let (param, value) = match optarg.split_once('=') {
        Some((param, value)) => (param, Some(value)),
        None => (optarg, None),
    };
    let mut errors = Vec::new();
    let ok = do_pset_impl(popt, param, value, true, &mut errors);
    for e in &errors {
        eprintln!("psql: error: {e}");
    }
    if !ok {
        // startup.c frees/truncates the argument at '=' before pg_fatal, so
        // the message names the parameter, not the full VAR=ARG spelling.
        eprintln!("psql: error: could not set printing parameter \"{param}\"");
    }
    ok
}

fn do_pset_impl(
    popt: &mut print::PrintOptions,
    param: &str,
    value: Option<&str>,
    quiet: bool,
    errors: &mut Vec<String>,
) -> bool {
    match param {
        "format" => {
            if let Some(v) = value {
                const FORMATS: [&str; 8] = [
                    "aligned",
                    "asciidoc",
                    "csv",
                    "html",
                    "latex",
                    "troff-ms",
                    "unaligned",
                    "wrapped",
                ];
                let mut match_pos: Option<usize> = None;
                for (i, name) in FORMATS.iter().enumerate() {
                    if ci_prefix(name, v) {
                        if let Some(prev) = match_pos {
                            errors.push(format!(
                                "\\pset: ambiguous abbreviation \"{v}\" matches both \"{}\" and \"{name}\"",
                                FORMATS[prev]
                            ));
                            return false;
                        }
                        match_pos = Some(i);
                    }
                }
                if let Some(i) = match_pos {
                    popt.format = match FORMATS[i] {
                        "aligned" => print::FORMAT_ALIGNED,
                        "asciidoc" => print::FORMAT_ASCIIDOC,
                        "csv" => print::FORMAT_CSV,
                        "html" => print::FORMAT_HTML,
                        "latex" => print::FORMAT_LATEX,
                        "troff-ms" => print::FORMAT_TROFF_MS,
                        "unaligned" => print::FORMAT_UNALIGNED,
                        "wrapped" => print::FORMAT_WRAPPED,
                        _ => unreachable!(),
                    };
                } else if ci_prefix("latex-longtable", v) {
                    popt.format = print::FORMAT_LATEX_LONGTABLE;
                } else {
                    errors.push(
                        "\\pset: allowed formats are aligned, asciidoc, csv, html, latex, latex-longtable, troff-ms, unaligned, wrapped"
                            .to_string(),
                    );
                    return false;
                }
            }
        }
        "linestyle" => {
            if let Some(v) = value {
                if ci_prefix("ascii", v) {
                    popt.linestyle = "ascii".to_string();
                } else if ci_prefix("old-ascii", v) {
                    popt.linestyle = "old-ascii".to_string();
                } else if ci_prefix("unicode", v) {
                    popt.linestyle = "unicode".to_string();
                } else {
                    errors.push(
                        "\\pset: allowed line styles are ascii, old-ascii, unicode".to_string(),
                    );
                    return false;
                }
            }
        }
        "unicode_border_linestyle" | "unicode_column_linestyle" | "unicode_header_linestyle" => {
            if let Some(v) = value {
                let val = if ci_prefix("single", v) {
                    "single"
                } else if ci_prefix("double", v) {
                    "double"
                } else {
                    let what = match param {
                        "unicode_border_linestyle" => "border",
                        "unicode_column_linestyle" => "column",
                        _ => "header",
                    };
                    errors.push(format!(
                        "\\pset: allowed Unicode {what} line styles are single, double"
                    ));
                    return false;
                };
                match param {
                    "unicode_border_linestyle" => {
                        popt.unicode_border_linestyle = val.to_string();
                    }
                    "unicode_column_linestyle" => {
                        popt.unicode_column_linestyle = val.to_string();
                    }
                    _ => popt.unicode_header_linestyle = val.to_string(),
                }
            }
        }
        "border" => {
            if let Some(v) = value {
                popt.border = atoi_c(v);
            }
        }
        "x" | "expanded" | "vertical" => {
            if let Some(v) = value {
                if v.eq_ignore_ascii_case("auto") {
                    popt.expanded = 2;
                } else if let Some(b) = parse_bool_value(v) {
                    popt.expanded = if b { 1 } else { 0 };
                } else {
                    errors.push(format!(
                        "unrecognized value \"{v}\" for \"{param}\"\nAvailable values are: on, off, auto."
                    ));
                    return false;
                }
            } else {
                popt.expanded = if popt.expanded == 0 { 1 } else { 0 };
            }
        }
        "xheader_width" => {
            if let Some(v) = value {
                if v.eq_ignore_ascii_case("full") {
                    popt.xheader_width = "full".to_string();
                } else if v.eq_ignore_ascii_case("column") {
                    popt.xheader_width = "column".to_string();
                } else if v.eq_ignore_ascii_case("page") {
                    popt.xheader_width = "page".to_string();
                } else {
                    let intval = atoi_c(v);
                    if intval == 0 {
                        errors.push(
                            "\\pset: allowed xheader_width values are \"full\" (default), \"column\", \"page\", or a number specifying the exact width"
                                .to_string(),
                        );
                        return false;
                    }
                    popt.xheader_width = intval.to_string();
                }
            }
        }
        "csv_fieldsep" => {
            if let Some(v) = value {
                if v.len() != 1 {
                    errors.push(
                        "\\pset: csv_fieldsep must be a single one-byte character".to_string(),
                    );
                    return false;
                }
                if v == "\"" || v == "\n" || v == "\r" {
                    errors.push(
                        "\\pset: csv_fieldsep cannot be a double quote, a newline, or a carriage return"
                            .to_string(),
                    );
                    return false;
                }
                popt.csv_fieldsep = v.to_string();
            }
        }
        "numericlocale" => {
            if let Some(v) = value {
                // C returns directly here (no printPsetInfo on success).
                return match parse_bool_value(v) {
                    Some(b) => {
                        popt.numericlocale = b;
                        true
                    }
                    None => {
                        errors.push(format!(
                            "unrecognized value \"{v}\" for \"{param}\": Boolean expected"
                        ));
                        false
                    }
                };
            }
            popt.numericlocale = !popt.numericlocale;
        }
        "null" => {
            if let Some(v) = value {
                popt.null_string = v.to_string();
            }
        }
        "fieldsep" => {
            if let Some(v) = value {
                popt.fieldsep = v.to_string();
                popt.fieldsep_zero = false;
            }
        }
        "fieldsep_zero" => {
            // C frees the separator string and switches to zero-byte mode.
            popt.fieldsep.clear();
            popt.fieldsep_zero = true;
        }
        "recordsep" => {
            if let Some(v) = value {
                popt.recordsep = v.to_string();
                popt.recordsep_zero = false;
            }
        }
        "recordsep_zero" => {
            popt.recordsep.clear();
            popt.recordsep_zero = true;
        }
        "t" | "tuples_only" => {
            if let Some(v) = value {
                return match parse_bool_value(v) {
                    Some(b) => {
                        popt.tuples_only = b;
                        true
                    }
                    None => {
                        errors.push(format!(
                            "unrecognized value \"{v}\" for \"{param}\": Boolean expected"
                        ));
                        false
                    }
                };
            }
            popt.tuples_only = !popt.tuples_only;
        }
        "C" | "title" => {
            popt.title = value.map(|v| v.to_string());
        }
        "T" | "tableattr" => {
            popt.tableattr = value.map(|v| v.to_string());
        }
        "pager" => {
            if let Some(v) = value {
                if v.eq_ignore_ascii_case("always") {
                    popt.pager = 2;
                } else if let Some(b) = parse_bool_value(v) {
                    popt.pager = if b { 1 } else { 0 };
                } else {
                    errors.push(format!(
                        "unrecognized value \"{v}\" for \"{param}\"\nAvailable values are: on, off, always."
                    ));
                    return false;
                }
            } else if popt.pager == 1 {
                popt.pager = 0;
            } else {
                popt.pager = 1;
            }
        }
        "pager_min_lines" => {
            if let Some(v) = value {
                match parse_int_c(v) {
                    Some(n) => popt.pager_min_lines = n,
                    None => {
                        errors.push(format!(
                            "invalid value \"{v}\" for \"{param}\": integer expected"
                        ));
                        return false;
                    }
                }
            }
        }
        "footer" => {
            if let Some(v) = value {
                return match parse_bool_value(v) {
                    Some(b) => {
                        popt.default_footer = b;
                        true
                    }
                    None => {
                        errors.push(format!(
                            "unrecognized value \"{v}\" for \"{param}\": Boolean expected"
                        ));
                        false
                    }
                };
            }
            popt.default_footer = !popt.default_footer;
        }
        "columns" => {
            if let Some(v) = value {
                popt.columns = atoi_c(v);
            }
        }
        _ => {
            errors.push(format!("\\pset: unknown option: {param}"));
            return false;
        }
    }
    if !quiet {
        print_pset_info(param, popt);
    }
    true
}

fn warn_extra_args(cmd: &str, opts: &[String], used: usize) {
    for extra in opts.iter().skip(used) {
        eprintln!("\\{cmd}: extra argument \"{extra}\" ignored");
    }
}

/// PSQL_CMD_SEND handling in mainloop.c: execute the current query buffer
/// (recalling the previous query when the buffer is empty), then transfer it
/// to previous_buf and reset the buffer/lexer state.
fn send_slash_query(st: &mut PsqlState, input: &mut InputStack, scan: &mut ScanState) -> bool {
    let q = scan.query_for_g();
    let ok = crate::send_query(st, &q, input, -1);
    scan.finish_g_query(q);
    ok
}

fn pipeline_mode_active(st: &PsqlState) -> bool {
    st.conn
        .as_ref()
        .map(|c| c.pipeline != PipelineStatus::Off)
        .unwrap_or(false)
}

pub(crate) fn record_shell_status(st: &mut PsqlState, status: Option<std::process::ExitStatus>) {
    let code = match status {
        Some(s) => {
            if let Some(c) = s.code() {
                c
            } else {
                #[cfg(unix)]
                {
                    use std::os::unix::process::ExitStatusExt;
                    s.signal().map(|sig| 128 + sig).unwrap_or(1)
                }
                #[cfg(not(unix))]
                {
                    1
                }
            }
        }
        None => 0,
    };
    st.vars.insert(
        "SHELL_ERROR".to_string(),
        if code == 0 { "false" } else { "true" }.to_string(),
    );
    st.vars
        .insert("SHELL_EXIT_CODE".to_string(), code.to_string());
}

fn save_cond_snapshot(st: &mut PsqlState, scan: &ScanState) {
    if let Some(f) = st.cond_stack.last_mut() {
        f.saved = Some(scan.snapshot());
    }
}

fn restore_cond_snapshot(st: &PsqlState, scan: &mut ScanState) {
    let snap = st.cond_stack.last().and_then(|f| f.saved.clone());
    if let Some(s) = snap {
        scan.restore(&s);
    }
}

fn set_cond_state(st: &mut PsqlState, state: crate::IfState) {
    if let Some(f) = st.cond_stack.last_mut() {
        f.state = state;
    }
}

fn cmd_if(st: &mut PsqlState, opts: &[String], scan: &ScanState) {
    let expr = opts.join(" ");
    if conditional_active(st) {
        st.cond_stack.push(crate::CondFrame {
            state: crate::IfState::True,
            saved: Some(scan.snapshot()),
        });
        let truth = parse_bool(&expr, Some("\\if expression")) == Some(true);
        if !truth {
            set_cond_state(st, crate::IfState::False);
        }
    } else {
        st.cond_stack.push(crate::CondFrame {
            state: crate::IfState::Ignored,
            saved: Some(scan.snapshot()),
        });
    }
}

fn cmd_elif(st: &mut PsqlState, opts: &[String], scan: &mut ScanState) {
    let Some(state) = st.cond_stack.last().map(|f| f.state) else {
        eprintln!("\\elif: no matching \\if");
        st.last_error = true;
        return;
    };
    match state {
        crate::IfState::True => {
            save_cond_snapshot(st, scan);
            set_cond_state(st, crate::IfState::Ignored);
        }
        crate::IfState::False => {
            restore_cond_snapshot(st, scan);
            set_cond_state(st, crate::IfState::True);
            let expr = opts.join(" ");
            let truth = parse_bool(&expr, Some("\\elif expression")) == Some(true);
            if !truth {
                set_cond_state(st, crate::IfState::False);
            }
        }
        crate::IfState::Ignored => {
            restore_cond_snapshot(st, scan);
        }
        crate::IfState::ElseTrue | crate::IfState::ElseFalse => {
            eprintln!("\\elif: cannot occur after \\else");
            st.last_error = true;
        }
    }
}

fn cmd_else(st: &mut PsqlState, scan: &mut ScanState) {
    let Some(state) = st.cond_stack.last().map(|f| f.state) else {
        eprintln!("\\else: no matching \\if");
        st.last_error = true;
        return;
    };
    match state {
        crate::IfState::True => {
            save_cond_snapshot(st, scan);
            set_cond_state(st, crate::IfState::ElseFalse);
        }
        crate::IfState::False => {
            restore_cond_snapshot(st, scan);
            set_cond_state(st, crate::IfState::ElseTrue);
        }
        crate::IfState::Ignored => {
            restore_cond_snapshot(st, scan);
            set_cond_state(st, crate::IfState::ElseFalse);
        }
        crate::IfState::ElseTrue | crate::IfState::ElseFalse => {
            eprintln!("\\else: cannot occur after \\else");
            st.last_error = true;
        }
    }
}

fn cmd_endif(st: &mut PsqlState, scan: &mut ScanState) {
    let Some(state) = st.cond_stack.last().map(|f| f.state) else {
        eprintln!("\\endif: no matching \\if");
        st.last_error = true;
        return;
    };
    match state {
        crate::IfState::True | crate::IfState::ElseTrue => {
            st.cond_stack.pop();
        }
        crate::IfState::False | crate::IfState::Ignored | crate::IfState::ElseFalse => {
            restore_cond_snapshot(st, scan);
            st.cond_stack.pop();
        }
    }
}

fn cmd_g(
    st: &mut PsqlState,
    cmd: &str,
    opts: &[String],
    input: &mut InputStack,
    scan: &mut ScanState,
) {
    let saved_popt = st.popt.clone();
    let mut idx = 0usize;
    let mut failed = false;
    if let Some(first) = opts.first() {
        if first.starts_with('(') {
            let mut first_opt = true;
            let mut found_rparen = false;
            while idx < opts.len() && !found_rparen {
                let token = opts[idx].clone();
                idx += 1;
                let mut option = if first_opt {
                    token[1..].to_string()
                } else {
                    token
                };
                first_opt = false;
                if option.ends_with(')') {
                    option.pop();
                    found_rparen = true;
                }
                if !option.is_empty() {
                    let (name, value) = match option.split_once('=') {
                        Some((n, v)) => (n, Some(v)),
                        None => (option.as_str(), None),
                    };
                    if !do_pset(&mut st.popt, name, value, true) {
                        failed = true;
                    }
                }
            }
            if !found_rparen {
                eprintln!("\\{cmd}: missing right parenthesis");
                failed = true;
            }
        }
    }
    if failed {
        st.popt = saved_popt;
        st.last_error = true;
        return;
    }
    if pipeline_mode_active(st) {
        eprintln!("\\{cmd} not allowed in pipeline mode");
        st.popt = saved_popt;
        st.clean_extended_state();
        st.last_error = true;
        return;
    }
    let fname = if idx < opts.len() {
        let f = opts[idx].clone();
        idx += 1;
        Some(f)
    } else {
        None
    };
    warn_extra_args(cmd, opts, idx);
    if cmd == "gx" {
        st.popt.expanded = 1;
    }
    if let Some(f) = fname {
        let expanded = expand_tilde(&f);
        // An empty quoted filename opens stdout, like openQueryOutputFile.
        st.gfname = Some(expanded);
    }
    let q = scan.query_for_g();
    let ok = crate::send_query(st, &q, input, -1);
    scan.finish_g_query(q);
    st.popt = saved_popt;
    if !ok {
        st.last_error = true;
    }
}

// ------------------------------------------------------------------- \copy

struct CopyOptions {
    before_tofrom: String,
    after_tofrom: Option<String>,
    file: Option<String>,
    program: bool,
    psql_inout: bool,
    from: bool,
}

/// strtokx() cursor over a mutable copy of the argument string. Mirrors
/// C's token boundary/whitespace-consumption rules closely enough to
/// reproduce parse_slash_copy's token stream and trailing option text.
struct CopyTok {
    chars: Vec<char>,
    pos: usize,
}

impl CopyTok {
    fn new(s: &str) -> Self {
        CopyTok {
            chars: s.chars().collect(),
            pos: 0,
        }
    }

    fn consume_one_ws(&mut self, whitespace: &str) {
        if self.pos < self.chars.len() && whitespace.contains(self.chars[self.pos]) {
            self.pos += 1;
        }
    }

    fn next(
        &mut self,
        whitespace: &str,
        delim: Option<&str>,
        quote: Option<&str>,
        escape: Option<char>,
        e_strings: bool,
        del_quotes: bool,
    ) -> Option<String> {
        while self.pos < self.chars.len() && whitespace.contains(self.chars[self.pos]) {
            self.pos += 1;
        }
        if self.pos >= self.chars.len() {
            return None;
        }
        let start = self.pos;
        let c = self.chars[self.pos];
        if let Some(d) = delim {
            if d.contains(c) {
                self.pos += 1;
                self.consume_one_ws(whitespace);
                return Some(c.to_string());
            }
        }
        if let Some(qs) = quote {
            let mut esc = escape;
            let mut p = self.pos;
            if e_strings && (c == 'e' || c == 'E') && self.chars.get(p + 1) == Some(&'\'') {
                esc = Some('\\');
                p += 1;
            }
            if let Some(&q) = self.chars.get(p).filter(|&&ch| qs.contains(ch)) {
                p += 1;
                while p < self.chars.len() {
                    let ch = self.chars[p];
                    if esc == Some(ch) && p + 1 < self.chars.len() {
                        p += 2;
                        continue;
                    }
                    if ch == q {
                        if p + 1 < self.chars.len() && self.chars[p + 1] == q {
                            p += 2;
                            continue;
                        }
                        p += 1;
                        break;
                    }
                    p += 1;
                }
                let raw: String = self.chars[start..p].iter().collect();
                self.pos = p;
                self.consume_one_ws(whitespace);
                if del_quotes {
                    return Some(strip_quotes(&raw, q, esc));
                }
                return Some(raw);
            }
        }
        let mut p = self.pos;
        while p < self.chars.len() {
            let ch = self.chars[p];
            if whitespace.contains(ch) {
                break;
            }
            if let Some(d) = delim {
                if d.contains(ch) {
                    break;
                }
            }
            if let Some(q) = quote {
                if q.contains(ch) {
                    break;
                }
            }
            p += 1;
        }
        let tok: String = self.chars[start..p].iter().collect();
        self.pos = p;
        self.consume_one_ws(whitespace);
        Some(tok)
    }
}

/// strip_quotes (stringutils.c).
fn strip_quotes(s: &str, quote: char, escape: Option<char>) -> String {
    let mut it = s.chars().peekable();
    if it.peek() == Some(&quote) {
        it.next();
    }
    let mut out = String::new();
    while let Some(c) = it.next() {
        if c == quote {
            if it.peek() == Some(&quote) {
                it.next();
                out.push(quote);
            } else if it.peek().is_none() {
                break;
            } else {
                out.push(c);
            }
        } else if escape == Some(c) {
            if let Some(n) = it.next() {
                out.push(n);
            } else {
                out.push(c);
            }
        } else {
            out.push(c);
        }
    }
    out
}

fn copy_parse_error_at(tok: Option<&str>) -> Option<CopyOptions> {
    match tok {
        Some(t) => eprintln!("\\copy: parse error at \"{t}\""),
        None => eprintln!("\\copy: parse error at end of line"),
    }
    None
}

/// parse_slash_copy (copy.c): parse `\copy ...` into the pieces used to
/// build `COPY <before> FROM STDIN / TO STDOUT <after>`.
fn parse_slash_copy(args: Option<&str>) -> Option<CopyOptions> {
    let Some(args) = args else {
        eprintln!("\\copy: arguments required");
        return None;
    };
    let mut tk = CopyTok::new(args);
    macro_rules! tok_or_end {
        ($e:expr) => {
            match $e {
                Some(t) => t,
                None => return copy_parse_error_at(None),
            }
        };
    }
    macro_rules! parse_err {
        ($tok:expr) => {{
            let t: &str = &$tok;
            return copy_parse_error_at(Some(t));
        }};
    }
    let mut before = String::new();
    let mut token = tok_or_end!(tk.next(" \t\n\r", Some(".,()"), Some("\""), None, false, false));
    if token.eq_ignore_ascii_case("binary") {
        before.push_str(&token);
        token = tok_or_end!(tk.next(" \t\n\r", Some(".,()"), Some("\""), None, false, false));
    }
    if token.starts_with('(') {
        let mut parens = 1;
        while parens > 0 {
            before.push(' ');
            before.push_str(&token);
            token = tok_or_end!(tk.next(" \t\n\r", Some("()"), Some("\"'"), None, true, false));
            if token.starts_with('(') {
                parens += 1;
            } else if token.starts_with(')') {
                parens -= 1;
            }
        }
    }
    before.push(' ');
    before.push_str(&token);
    token = tok_or_end!(tk.next(" \t\n\r", Some(".,()"), Some("\""), None, false, false));
    if token.starts_with('.') {
        before.push_str(&token);
        token = tok_or_end!(tk.next(" \t\n\r", Some(".,()"), Some("\""), None, false, false));
        before.push_str(&token);
        token = tok_or_end!(tk.next(" \t\n\r", Some(".,()"), Some("\""), None, false, false));
    }
    if token.starts_with('(') {
        loop {
            before.push(' ');
            before.push_str(&token);
            token = tok_or_end!(tk.next(" \t\n\r", Some("()"), Some("\""), None, false, false));
            if token.starts_with(')') {
                break;
            }
        }
        before.push(' ');
        before.push_str(&token);
        token = tok_or_end!(tk.next(" \t\n\r", Some(".,()"), Some("\""), None, false, false));
    }
    let from = if token.eq_ignore_ascii_case("from") {
        true
    } else if token.eq_ignore_ascii_case("to") {
        false
    } else {
        parse_err!(token);
    };
    token = tok_or_end!(tk.next(" \t\n\r", Some(";"), Some("'"), None, false, false));
    let mut program = false;
    let mut psql_inout = false;
    let file: Option<String>;
    if token.eq_ignore_ascii_case("program") {
        token = tok_or_end!(tk.next(" \t\n\r", Some(";"), Some("'"), None, false, false));
        let chars: Vec<char> = token.chars().collect();
        if chars.len() < 2 || chars[0] != '\'' || chars[chars.len() - 1] != '\'' {
            parse_err!(token);
        }
        let cmd = strip_quotes(&token, '\'', None);
        program = true;
        file = Some(cmd);
    } else if token.eq_ignore_ascii_case("stdin") || token.eq_ignore_ascii_case("stdout") {
        file = None;
    } else if token.eq_ignore_ascii_case("pstdin") || token.eq_ignore_ascii_case("pstdout") {
        psql_inout = true;
        file = None;
    } else {
        let f = strip_quotes(&token, '\'', None);
        file = Some(expand_tilde(&f));
    }
    let after_tofrom = tk.next("", None, None, None, false, false);
    Some(CopyOptions {
        before_tofrom: before,
        after_tofrom,
        file,
        program,
        psql_inout,
        from,
    })
}

fn do_copy(st: &mut PsqlState, args: Option<&str>, input: &mut InputStack) -> bool {
    let Some(opts) = parse_slash_copy(args) else {
        return false;
    };
    let file = opts.file.as_deref().map(|f| {
        if opts.program {
            f.to_string()
        } else {
            pg_path::canonicalize_path(f)
        }
    });
    st.copy_in = None;
    st.copy_out = None;
    if opts.from {
        if let Some(file) = file.as_deref() {
            if opts.program {
                let spawn = Command::new("/bin/sh")
                    .arg("-c")
                    .arg(file)
                    .stdout(std::process::Stdio::piped())
                    .spawn();
                match spawn {
                    Ok(mut child) => {
                        let Some(stdout) = child.stdout.take() else {
                            eprintln!("could not execute command \"{file}\": pipe unavailable");
                            return false;
                        };
                        st.copy_in = Some(crate::CopyInSource::Program {
                            child,
                            stdout,
                            cmd: file.to_string(),
                        });
                    }
                    Err(e) => {
                        eprintln!(
                            "could not execute command \"{file}\": {}",
                            crate::input::io_errmsg(&e)
                        );
                        return false;
                    }
                }
            } else {
                match std::fs::File::open(file) {
                    Ok(f) => {
                        if f.metadata().map(|m| m.is_dir()).unwrap_or(false) {
                            eprintln!("{file}: cannot copy from/to a directory");
                            return false;
                        }
                        st.copy_in = Some(crate::CopyInSource::File {
                            file: f,
                            path: file.to_string(),
                        });
                    }
                    Err(e) => {
                        eprintln!("{file}: {}", crate::input::io_errmsg(&e));
                        return false;
                    }
                }
            }
        } else if opts.psql_inout {
            st.copy_in = Some(crate::CopyInSource::Stdin);
        }
    } else if let Some(file) = file.as_deref() {
        if opts.program {
            let spawn = Command::new("/bin/sh")
                .arg("-c")
                .arg(file)
                .stdin(std::process::Stdio::piped())
                .spawn();
            match spawn {
                Ok(child) => {
                    st.copy_out = Some(crate::CopyOutDest::Program {
                        child,
                        cmd: file.to_string(),
                    });
                }
                Err(e) => {
                    eprintln!(
                        "could not execute command \"{file}\": {}",
                        crate::input::io_errmsg(&e)
                    );
                    return false;
                }
            }
        } else {
            match std::fs::File::create(file) {
                Ok(f) => {
                    if f.metadata().map(|m| m.is_dir()).unwrap_or(false) {
                        eprintln!("{file}: cannot copy from/to a directory");
                        return false;
                    }
                    st.copy_out = Some(crate::CopyOutDest::File {
                        file: f,
                        path: file.to_string(),
                    });
                }
                Err(e) => {
                    eprintln!("{file}: {}", crate::input::io_errmsg(&e));
                    return false;
                }
            }
        }
    } else if opts.psql_inout {
        st.copy_out = Some(crate::CopyOutDest::Stdout);
    } else {
        st.copy_out = Some(crate::CopyOutDest::QueryOut);
    }

    let mut query = String::from("COPY ");
    query.push_str(&opts.before_tofrom);
    if opts.from {
        query.push_str(" FROM STDIN ");
    } else {
        query.push_str(" TO STDOUT ");
    }
    if let Some(after) = &opts.after_tofrom {
        query.push_str(after);
    }
    let sent = crate::send_query(st, &query, input, if opts.from { 1 } else { 0 });
    let fin = crate::finalize_copy_streams(st);
    sent && fin
}

// ------------------------------------------------------------------ \watch

fn parse_watch_double(s: &str) -> Option<f64> {
    if s.is_empty() {
        return None;
    }
    s.parse::<f64>().ok()
}

fn parse_watch_int(s: &str) -> Option<i32> {
    if s.is_empty() {
        return None;
    }
    let v = s.parse::<i64>().ok()?;
    if !(i32::MIN as i64..=i32::MAX as i64).contains(&v) {
        return None;
    }
    Some(v as i32)
}

fn watch_default_interval(st: &PsqlState) -> f64 {
    st.vars
        .get("WATCH_INTERVAL")
        .and_then(|s| parse_watch_double(s))
        .filter(|v| *v >= 0.0 && *v <= 1_000_000.0)
        .unwrap_or(2.0)
}

/// watch_interval_hook / ParseVariableDouble (variables.c) for
/// WATCH_INTERVAL: range [0, 1000000].
fn watch_interval_valid(value: &str) -> bool {
    if value.is_empty() {
        eprintln!("invalid input syntax for variable \"WATCH_INTERVAL\"");
        return false;
    }
    match parse_watch_double(value) {
        Some(v) if !v.is_finite() => {
            eprintln!("value \"{value}\" is out of range for variable \"WATCH_INTERVAL\"");
            false
        }
        Some(v) if v < 0.0 => {
            eprintln!(
                "invalid value \"{value}\" for variable \"WATCH_INTERVAL\": must be greater than 0.00"
            );
            false
        }
        Some(v) if v > 1_000_000.0 => {
            eprintln!(
                "invalid value \"{value}\" for variable \"WATCH_INTERVAL\": must be less than 1000000.00"
            );
            false
        }
        Some(_) => true,
        None => {
            eprintln!("invalid value \"{value}\" for variable \"WATCH_INTERVAL\"");
            false
        }
    }
}

/// C printf("%g") for the `(every %gs)` watch title.
#[cfg(unix)]
fn c_format_g(v: f64) -> String {
    let mut buf = [0u8; 64];
    let n = unsafe {
        libc::snprintf(
            buf.as_mut_ptr().cast(),
            buf.len(),
            b"%g\0".as_ptr().cast(),
            v,
        )
    };
    if n > 0 {
        let len = (n as usize).min(buf.len() - 1);
        return String::from_utf8_lossy(&buf[..len]).into_owned();
    }
    format!("{v}")
}

#[cfg(not(unix))]
fn c_format_g(v: f64) -> String {
    format!("{v}")
}

/// `(every <g>)` timestamp title for one \watch iteration (do_watch).
fn watch_title(user_title: Option<&str>, sleep_ms: i64) -> String {
    let mut timebuf = String::new();
    #[cfg(unix)]
    unsafe {
        let mut t: libc::time_t = 0;
        libc::time(&mut t);
        let mut tm: libc::tm = std::mem::zeroed();
        if !libc::localtime_r(&t, &mut tm).is_null() {
            let mut buf = [0u8; 128];
            let n = libc::strftime(
                buf.as_mut_ptr().cast(),
                buf.len(),
                b"%c\0".as_ptr().cast(),
                &tm,
            );
            if n > 0 {
                timebuf = String::from_utf8_lossy(&buf[..n]).into_owned();
            }
        }
    }
    let every = c_format_g(sleep_ms as f64 / 1000.0);
    match user_title {
        Some(t) => format!("{t}\t{timebuf} (every {every}s)\n"),
        None => format!("{timebuf} (every {every}s)\n"),
    }
}

fn cmd_watch(st: &mut PsqlState, opts: &[String], input: &mut InputStack, scan: &mut ScanState) {
    if pipeline_mode_active(st) {
        eprintln!("\\watch not allowed in pipeline mode");
        st.clean_extended_state();
        scan.reset_buffer();
        st.last_error = true;
        return;
    }
    let mut sleep = watch_default_interval(st);
    let mut iter: i32 = 0;
    let mut min_rows: i32 = 0;
    let mut have_sleep = false;
    let mut have_iter = false;
    let mut have_min_rows = false;
    let mut success = true;
    for opt in opts {
        let Some(eq) = opt.find('=') else {
            if have_sleep {
                eprintln!("\\watch: interval value is specified more than once");
                success = false;
                break;
            }
            have_sleep = true;
            match parse_watch_double(opt) {
                Some(v) if v >= 0.0 => sleep = v,
                _ => {
                    eprintln!("\\watch: incorrect interval value \"{opt}\"");
                    success = false;
                    break;
                }
            }
            continue;
        };
        let name = &opt[..eq];
        let val = &opt[eq + 1..];
        match name {
            "i" | "interval" => {
                if have_sleep {
                    eprintln!("\\watch: interval value is specified more than once");
                    success = false;
                    break;
                }
                have_sleep = true;
                match parse_watch_double(val) {
                    Some(v) if v >= 0.0 => sleep = v,
                    _ => {
                        eprintln!("\\watch: incorrect interval value \"{val}\"");
                        success = false;
                        break;
                    }
                }
            }
            "c" | "count" => {
                if have_iter {
                    eprintln!("\\watch: iteration count is specified more than once");
                    success = false;
                    break;
                }
                have_iter = true;
                match parse_watch_int(val) {
                    Some(v) if v > 0 => iter = v,
                    _ => {
                        eprintln!("\\watch: incorrect iteration count \"{val}\"");
                        success = false;
                        break;
                    }
                }
            }
            "m" | "min_rows" => {
                if have_min_rows {
                    eprintln!("\\watch: minimum row count specified more than once");
                    success = false;
                    break;
                }
                have_min_rows = true;
                match parse_watch_int(val) {
                    Some(v) if v > 0 => min_rows = v,
                    _ => {
                        eprintln!("\\watch: incorrect minimum row count \"{val}\"");
                        success = false;
                        break;
                    }
                }
            }
            _ => {
                eprintln!("\\watch: unrecognized parameter \"{opt}\"");
                success = false;
                break;
            }
        }
    }
    if success {
        let query = scan.query_for_g();
        if query.is_empty() {
            eprintln!("\\watch cannot be used with an empty query");
            success = false;
        } else {
            let saved_popt = st.popt.clone();
            let saved_title = saved_popt.title.clone();
            let sleep_ms = (sleep * 1000.0) as i64;
            let mut remaining = iter;
            loop {
                let title = watch_title(saved_title.as_deref(), sleep_ms);
                st.popt.title = Some(title);
                st.watch_mode = true;
                let ok = crate::send_query(st, &query, input, -1);
                st.watch_mode = false;
                st.popt = saved_popt.clone();
                if !ok {
                    success = false;
                    break;
                }
                if remaining != 0 {
                    remaining -= 1;
                    if remaining <= 0 {
                        break;
                    }
                }
                if min_rows > 0 && (st.last_query_rows as i32) < min_rows {
                    break;
                }
                if sleep_ms > 0 {
                    std::thread::sleep(std::time::Duration::from_millis(sleep_ms as u64));
                }
            }
            st.popt = saved_popt;
            // do_watch prints a final newline to stdout when no pager is used.
            println!();
            let _ = std::io::stdout().flush();
        }
    }
    // exec_command_watch resets the query buffer as though for \r, even
    // after argument errors or an empty query.
    scan.reset_buffer();
    if !success {
        st.last_error = true;
    }
}

// ----------------------------------------------------------------- \prompt

/// simple_prompt_extended(prompt, echo=true): try /dev/tty (prompt to the
/// tty, line from it); else fall back to stderr prompt + stdin line.
fn simple_prompt_extended(prompt_text: Option<&str>, input: &mut InputStack) -> String {
    #[cfg(unix)]
    {
        if let (Ok(fin), Ok(mut fout)) = (
            std::fs::File::open("/dev/tty"),
            std::fs::OpenOptions::new().write(true).open("/dev/tty"),
        ) {
            if let Some(p) = prompt_text {
                let _ = fout.write_all(p.as_bytes());
                let _ = fout.flush();
            }
            let mut reader = std::io::BufReader::new(fin);
            let mut s = String::new();
            return match reader.read_line(&mut s) {
                Ok(0) | Err(_) => String::new(),
                Ok(_) => {
                    while s.ends_with('\n') || s.ends_with('\r') {
                        s.pop();
                    }
                    s
                }
            };
        }
    }
    if let Some(p) = prompt_text {
        let mut err = std::io::stderr();
        let _ = err.write_all(p.as_bytes());
        let _ = err.flush();
    }
    input.read_prompt_stdin_line().unwrap_or_default()
}

fn cmd_prompt(st: &mut PsqlState, cmd: &str, opts: &[String], input: &mut InputStack) {
    if opts.is_empty() {
        eprintln!("\\{cmd}: missing required argument");
        st.last_error = true;
        return;
    }
    let (prompt_text, varname) = if opts.len() >= 2 {
        (Some(opts[0].as_str()), opts[1].as_str())
    } else {
        (None, opts[0].as_str())
    };
    let value: Option<String>;
    if input.current_is_inputfile() {
        if let Some(p) = prompt_text {
            print!("{p}");
            let _ = std::io::stdout().flush();
        }
        match input.read_prompt_stdin_line() {
            Some(line) => value = Some(line),
            None => {
                eprintln!("\\{cmd}: could not read value for variable");
                st.last_error = true;
                return;
            }
        }
    } else {
        value = Some(simple_prompt_extended(prompt_text, input));
    }
    if let Some(v) = value {
        if !set_variable_checked(&mut st.vars, varname, Some(v)) {
            st.last_error = true;
            return;
        }
    }
    warn_extra_args(cmd, opts, 2);
}

// --------------------------------------------------------------------- \h

fn strip_help_trailing(rest: &str) -> &str {
    let b = rest.as_bytes();
    let mut end = b.len();
    while end > 0 && (b[end - 1] == b';' || b[end - 1].is_ascii_whitespace()) {
        end -= 1;
    }
    &rest[..end]
}

fn cmd_help(raw_rest: &str) {
    let topic = strip_help_trailing(raw_rest.trim_start());
    print!("{}", help::help_sql(topic));
    let _ = std::io::stdout().flush();
}

fn dispatch(
    st: &mut PsqlState,
    cmd: &str,
    opts: &[String],
    opt_quoted: &[bool],
    raw_rest: &str,
    input: &mut InputStack,
    scan: &mut ScanState,
) {
    st.last_error = false;
    let active = conditional_active(st);
    if !active && !matches!(cmd, "if" | "elif" | "else" | "endif") {
        if st.interactive {
            eprintln!("\\{cmd} command ignored; use \\endif or Ctrl+C to exit current \\if block");
        }
        return;
    }
    // C's exec_command matches \copy case-insensitively (pg_strcasecmp).
    let dcmd = if cmd.eq_ignore_ascii_case("copy") {
        "copy"
    } else {
        cmd
    };
    match dcmd {
        "q" | "quit" => st.quit = true,
        "pset" => match opts.first() {
            None => print_pset_list(&st.popt),
            Some(param) => {
                let value = opts.get(1).map(|s| s.as_str());
                if do_pset(&mut st.popt, param, value, st.quiet) {
                    warn_extra_args(cmd, opts, 2);
                } else {
                    st.last_error = true;
                }
            }
        },
        "x" => {
            let opt = opts.first().map(|s| s.as_str());
            if do_pset(&mut st.popt, "expanded", opt, st.quiet) {
                warn_extra_args(cmd, opts, 1);
            } else {
                st.last_error = true;
            }
        }
        "a" => {
            if st.popt.format == print::FORMAT_ALIGNED {
                st.popt.format = print::FORMAT_UNALIGNED;
            } else {
                st.popt.format = print::FORMAT_ALIGNED;
            }
            if !st.quiet {
                if st.popt.format == print::FORMAT_ALIGNED {
                    println!("Output format is aligned.");
                } else {
                    println!("Output format is unaligned.");
                }
            }
            warn_extra_args(cmd, opts, 0);
        }
        "H" | "html" => {
            let target = if st.popt.format == print::FORMAT_HTML {
                "aligned"
            } else {
                "html"
            };
            if do_pset(&mut st.popt, "format", Some(target), st.quiet) {
                warn_extra_args(cmd, opts, 0);
            } else {
                st.last_error = true;
            }
        }
        "C" => {
            let opt = opts.first().map(|s| s.as_str());
            if do_pset(&mut st.popt, "title", opt, st.quiet) {
                warn_extra_args(cmd, opts, 1);
            } else {
                st.last_error = true;
            }
        }
        "T" => {
            let opt = opts.first().map(|s| s.as_str());
            if do_pset(&mut st.popt, "tableattr", opt, st.quiet) {
                warn_extra_args(cmd, opts, 1);
            } else {
                st.last_error = true;
            }
        }
        "f" => {
            let opt = opts.first().map(|s| s.as_str());
            if do_pset(&mut st.popt, "fieldsep", opt, st.quiet) {
                warn_extra_args(cmd, opts, 1);
            } else {
                st.last_error = true;
            }
        }
        "t" => {
            let opt = opts.first().map(|s| s.as_str());
            if do_pset(&mut st.popt, "tuples_only", opt, st.quiet) {
                warn_extra_args(cmd, opts, 1);
            } else {
                st.last_error = true;
            }
        }
        "timing" => {
            match opts.first() {
                None => st.timing = !st.timing,
                Some(v) => match parse_bool(v, Some("\\timing")) {
                    Some(b) => st.timing = b,
                    None => {
                        st.last_error = true;
                        return;
                    }
                },
            }
            if !st.quiet {
                println!("Timing is {}.", on_off(st.timing));
            }
        }
        "echo" | "qecho" | "warn" => {
            // exec_command_echo (command.c): `-n` is only special when it is
            // the first unquoted option.
            let mut no_newline = false;
            let mut first = true;
            let mut text = String::new();
            for (i, value) in opts.iter().enumerate() {
                let quoted = opt_quoted.get(i).copied().unwrap_or(false);
                if first && !no_newline && !quoted && value == "-n" {
                    no_newline = true;
                } else {
                    if first {
                        first = false;
                    } else {
                        text.push(' ');
                    }
                    text.push_str(value);
                }
            }
            if !no_newline {
                text.push('\n');
            }
            match cmd {
                "warn" => {
                    let mut err = std::io::stderr();
                    let _ = err.write_all(text.as_bytes());
                    let _ = err.flush();
                }
                "qecho" => {
                    let _ = st.query_out.write_bytes(text.as_bytes());
                    st.query_out.flush_out();
                }
                _ => {
                    let mut out = std::io::stdout();
                    let _ = out.write_all(text.as_bytes());
                    let _ = out.flush();
                }
            }
        }
        "set" => match opts.len() {
            0 => {
                let mut names: Vec<&String> = st.vars.keys().collect();
                names.sort();
                for n in names {
                    println!("{n} = '{}'", st.vars[n]);
                }
            }
            _ => {
                let name = opts[0].clone();
                let value = opts[1..].concat();
                if name == "WATCH_INTERVAL" {
                    if !watch_interval_valid(&value) {
                        st.last_error = true;
                        return;
                    }
                }
                st.vars.insert(name, value);
            }
        },
        "unset" => match opts.first() {
            None => {
                eprintln!("\\unset: missing required argument");
                st.last_error = true;
            }
            Some(n) => {
                if n == "WATCH_INTERVAL" {
                    // watch_interval_substitute_hook restores "2".
                    st.vars.insert(n.clone(), "2".to_string());
                } else {
                    st.vars.remove(n.as_str());
                }
            }
        },
        "i" | "include" => match opts.first() {
            None => {
                eprintln!("\\i: missing required argument");
                st.last_error = true;
            }
            Some(f) => {
                if let Err(e) = input.push_file(f) {
                    eprintln!("{e}");
                    st.last_error = true;
                }
            }
        },
        "?" => {
            let db = if st.conn.is_some() {
                Some(st.cparams.dbname.as_str())
            } else {
                None
            };
            print!("{}", help::slash_usage(db));
            let _ = std::io::Write::flush(&mut std::io::stdout());
        }
        "conninfo" => {
            describe::conninfo(st);
        }
        "c" | "connect" => {
            do_connect_meta(st, opts);
        }
        "l" | "list" | "l+" | "list+" => {
            let plus = cmd.ends_with('+');
            if let Err(e) = describe::list_databases(st, opts.first().map(|s| s.as_str()), plus) {
                eprintln!("{e}");
                st.last_error = true;
            }
        }
        "d" | "d+" | "dt" | "dt+" | "di" | "di+" | "dv" | "dv+" | "ds" | "ds+" | "dn" | "dn+"
        | "df" | "df+" => {
            let plus = cmd.ends_with('+');
            let base = cmd.trim_end_matches('+');
            let pattern = opts.first().map(|s| s.as_str());
            let r = match base {
                "d" => describe::d_command(st, pattern, plus),
                "dn" => describe::list_schemas(st, pattern, plus),
                "df" => describe::list_functions(st, pattern, plus),
                _ => {
                    let kinds = &base[1..]; // t / i / v / s
                    describe::list_relations(st, kinds, pattern, plus)
                }
            };
            if let Err(e) = r {
                eprintln!("{e}");
                st.last_error = true;
            }
        }
        "if" => cmd_if(st, opts, scan),
        "elif" => cmd_elif(st, opts, scan),
        "else" => cmd_else(st, scan),
        "endif" => cmd_endif(st, scan),
        "g" | "gx" => cmd_g(st, cmd, opts, input, scan),
        "gset" => {
            if pipeline_mode_active(st) {
                eprintln!("\\gset not allowed in pipeline mode");
                st.clean_extended_state();
                st.last_error = true;
                return;
            }
            warn_extra_args(cmd, opts, 1);
            st.gset_prefix = Some(opts.first().cloned().unwrap_or_default());
            let q = scan.query_for_g();
            let ok = crate::send_query(st, &q, input, -1);
            scan.finish_g_query(q);
            if !ok {
                st.last_error = true;
            }
        }
        "gexec" => {
            if pipeline_mode_active(st) {
                eprintln!("\\gexec not allowed in pipeline mode");
                st.clean_extended_state();
                st.last_error = true;
                return;
            }
            warn_extra_args(cmd, opts, 0);
            st.gexec_flag = true;
            let q = scan.query_for_g();
            let ok = crate::send_query(st, &q, input, -1);
            scan.finish_g_query(q);
            if !ok {
                st.last_error = true;
            }
        }
        "gdesc" => {
            warn_extra_args(cmd, opts, 0);
            st.gdesc_flag = true;
            let q = scan.query_for_g();
            let ok = crate::send_query(st, &q, input, -1);
            scan.finish_g_query(q);
            if !ok {
                st.last_error = true;
            }
        }
        "bind" => {
            st.clean_extended_state();
            st.bind_params = opts.to_vec();
            st.send_mode = SendMode::ExtendedQueryParams;
        }
        "bind_named" => {
            st.clean_extended_state();
            if opts.is_empty() {
                eprintln!("\\{cmd}: missing required argument");
                st.last_error = true;
            } else {
                st.stmt_name = Some(opts[0].clone());
                st.bind_params = opts[1..].to_vec();
                st.send_mode = SendMode::ExtendedQueryPrepared;
            }
        }
        "close_prepared" => {
            st.clean_extended_state();
            if opts.is_empty() {
                eprintln!("\\{cmd}: missing required argument");
                st.last_error = true;
            } else {
                st.stmt_name = Some(opts[0].clone());
                st.send_mode = SendMode::ExtendedClose;
                warn_extra_args(cmd, opts, 1);
                if !send_slash_query(st, input, scan) {
                    st.last_error = true;
                }
            }
        }
        "parse" => {
            st.clean_extended_state();
            if opts.is_empty() {
                eprintln!("\\{cmd}: missing required argument");
                st.last_error = true;
            } else {
                st.stmt_name = Some(opts[0].clone());
                st.send_mode = SendMode::ExtendedParse;
                warn_extra_args(cmd, opts, 1);
                if !send_slash_query(st, input, scan) {
                    st.last_error = true;
                }
            }
        }
        "startpipeline" => {
            st.send_mode = SendMode::StartPipeline;
            warn_extra_args(cmd, opts, 0);
            if !send_slash_query(st, input, scan) {
                st.last_error = true;
            }
        }
        "syncpipeline" => {
            st.send_mode = SendMode::PipelineSync;
            warn_extra_args(cmd, opts, 0);
            if !send_slash_query(st, input, scan) {
                st.last_error = true;
            }
        }
        "endpipeline" => {
            st.send_mode = SendMode::EndPipeline;
            warn_extra_args(cmd, opts, 0);
            if !send_slash_query(st, input, scan) {
                st.last_error = true;
            }
        }
        "flush" => {
            st.send_mode = SendMode::Flush;
            warn_extra_args(cmd, opts, 0);
            if !send_slash_query(st, input, scan) {
                st.last_error = true;
            }
        }
        "flushrequest" => {
            st.send_mode = SendMode::FlushRequest;
            warn_extra_args(cmd, opts, 0);
            if !send_slash_query(st, input, scan) {
                st.last_error = true;
            }
        }
        "getresults" => {
            st.send_mode = SendMode::GetResults;
            match getresults_requested(opts.first().map(|s| s.as_str())) {
                Ok(n) => st.requested_results = n,
                Err(()) => {
                    eprintln!("\\getresults: invalid number of requested results");
                    st.clean_extended_state();
                    st.last_error = true;
                    return;
                }
            }
            warn_extra_args(cmd, opts, 1);
            if !send_slash_query(st, input, scan) {
                st.last_error = true;
            }
        }
        "sendpipeline" => {
            if !pipeline_mode_active(st) {
                eprintln!("\\sendpipeline not allowed outside of pipeline mode");
                st.clean_extended_state();
                st.last_error = true;
            } else if !matches!(
                st.send_mode,
                SendMode::ExtendedQueryParams | SendMode::ExtendedQueryPrepared
            ) {
                eprintln!("\\sendpipeline must be used after \\bind or \\bind_named");
                st.clean_extended_state();
                st.last_error = true;
            } else {
                warn_extra_args(cmd, opts, 0);
                if !send_slash_query(st, input, scan) {
                    st.last_error = true;
                }
            }
        }
        "copy" => {
            let args = if raw_rest.trim().is_empty() {
                None
            } else {
                Some(raw_rest)
            };
            if !do_copy(st, args, input) {
                st.last_error = true;
            }
        }
        "watch" => cmd_watch(st, opts, input, scan),
        "prompt" => cmd_prompt(st, cmd, opts, input),
        "h" | "help" => cmd_help(raw_rest),
        "o" | "out" => {
            let fname = opts.first().map(|f| expand_tilde(f));
            match crate::open_query_output(fname.as_deref()) {
                Ok(new_out) => {
                    let mut old = std::mem::replace(&mut st.query_out, new_out);
                    if let Some(status) = old.close() {
                        record_shell_status(st, Some(status));
                    }
                    warn_extra_args(cmd, opts, 1);
                }
                Err(e) => {
                    eprintln!("{e}");
                    st.last_error = true;
                }
            }
        }
        "cd" => {
            let dir = match opts.first() {
                Some(d) => Some(d.clone()),
                None => home_dir(),
            };
            let Some(dir) = dir else {
                #[cfg(not(target_family = "wasm"))]
                let uid = unsafe { libc::geteuid() };
                #[cfg(target_family = "wasm")]
                let uid = std::env::var("UID")
                    .ok()
                    .and_then(|v| v.parse::<u32>().ok())
                    .unwrap_or(0);
                eprintln!("could not get home directory for user ID {uid}");
                st.last_error = true;
                return;
            };
            match std::env::set_current_dir(&dir) {
                Ok(()) => warn_extra_args(cmd, opts, 1),
                Err(e) => {
                    eprintln!(
                        "\\{cmd}: could not change directory to \"{dir}\": {}",
                        crate::input::io_errmsg(&e)
                    );
                    st.last_error = true;
                }
            }
        }
        "getenv" => {
            let myvar = opts.first();
            let envvar = opts.get(1);
            match (myvar, envvar) {
                (Some(myvar), Some(envvar)) => {
                    if let Ok(val) = std::env::var(envvar) {
                        if !set_variable_checked(&mut st.vars, myvar, Some(val)) {
                            st.last_error = true;
                        }
                    }
                    warn_extra_args(cmd, opts, 2);
                }
                _ => {
                    eprintln!("\\{cmd}: missing required argument");
                    st.last_error = true;
                }
            }
        }
        "setenv" => match opts.first() {
            None => {
                eprintln!("\\{cmd}: missing required argument");
                st.last_error = true;
            }
            Some(name) if name.contains('=') => {
                eprintln!("\\{cmd}: environment variable name must not contain \"=\"");
                st.last_error = true;
            }
            Some(name) => {
                match opts.get(1) {
                    Some(val) => std::env::set_var(name, val),
                    None => std::env::remove_var(name),
                }
                warn_extra_args(cmd, opts, 2);
            }
        },
        "!" => {
            let command = raw_rest.trim_start();
            let _ = std::io::stdout().flush();
            let _ = std::io::stderr().flush();
            let status = if command.is_empty() {
                let shell = std::env::var("SHELL").unwrap_or_else(|_| "/bin/sh".to_string());
                Command::new(shell).status()
            } else {
                Command::new("/bin/sh").arg("-c").arg(command).status()
            };
            match status {
                Ok(s) => record_shell_status(st, Some(s)),
                Err(e) => {
                    let _ = e;
                    eprintln!("\\!: failed");
                    st.last_error = true;
                }
            }
        }
        // Deliberately-unsupported psql features (documented in README):
        // clean message, no half implementation.
        "crosstabview" | "lo_import" | "lo_export" | "lo_list" | "lo_unlink" => {
            eprintln!("\\{cmd}: not supported by this psql port yet");
            st.last_error = true;
        }
        _ => {
            eprintln!("invalid command \\{cmd}");
            if st.interactive {
                eprintln!("Try \\? for help.");
            }
            st.last_error = true;
        }
    }
    let _ = scan;
}

fn do_connect_meta(st: &mut PsqlState, opts: &[String]) {
    // \c [dbname [user [host [port]]]]; '-' keeps the current value.
    let cur = &st.cparams;
    let pick = |i: usize, cur: &str| -> String {
        match opts.get(i).map(|s| s.as_str()) {
            None | Some("-") => cur.to_string(),
            Some(v) => v.trim_matches('"').to_string(),
        }
    };
    let newp = ConnParams {
        dbname: pick(0, &cur.dbname),
        user: pick(1, &cur.user),
        host: pick(2, &cur.host),
        port: pick(3, &cur.port),
        password: cur.password.clone(),
        progname: cur.progname.clone(),
    };
    let host_changed = newp.host != cur.host || newp.port != cur.port;
    // Raw-fd (wasm) transport: there is only ONE pipe pair to the server, so
    // the old session must Terminate BEFORE the new startup goes out (the
    // host respawns a server instance on the same VFS). psql's native order
    // (connect first, keep old on failure) is impossible there; on failure
    // the connection is simply gone — documented divergence.
    if st.fd_transport.is_some() {
        if let Some(mut old) = st.conn.take() {
            old.terminate();
        }
    }
    match do_connect(st, &newp) {
        Ok(conn) => {
            if let Some(mut old) = st.conn.take() {
                old.terminate();
            }
            st.conn = Some(conn);
            st.cparams = newp;
            if !st.quiet {
                if host_changed {
                    if st.cparams.host.starts_with('/') {
                        println!(
                            "You are now connected to database \"{}\" as user \"{}\" via socket in \"{}\" at port \"{}\".",
                            st.cparams.dbname, st.cparams.user, st.cparams.host, st.cparams.port
                        );
                    } else {
                        println!(
                            "You are now connected to database \"{}\" as user \"{}\" on host \"{}\" at port \"{}\".",
                            st.cparams.dbname, st.cparams.user, st.cparams.host, st.cparams.port
                        );
                    }
                } else {
                    println!(
                        "You are now connected to database \"{}\" as user \"{}\".",
                        st.cparams.dbname, st.cparams.user
                    );
                }
            }
        }
        Err(e) => {
            eprintln!("\\connect: {e}");
            st.last_error = true;
            if !st.interactive {
                // Non-interactive \connect failure is fatal, exit status 2
                // (psql do_connect).
                st.quit = true;
                st.exit_code = 2;
                if let Some(mut old) = st.conn.take() {
                    old.terminate();
                }
            } else if st.fd_transport.is_some() {
                // The single pipe pair means the old session is already
                // gone; emulate "previous connection kept" by reconnecting
                // to the previous parameters (fresh session, same server
                // state on the shared VFS).
                let orig = ConnParams {
                    host: st.cparams.host.clone(),
                    port: st.cparams.port.clone(),
                    user: st.cparams.user.clone(),
                    dbname: st.cparams.dbname.clone(),
                    password: st.cparams.password.clone(),
                    progname: st.cparams.progname.clone(),
                };
                match do_connect(st, &orig) {
                    Ok(conn) => {
                        st.conn = Some(conn);
                        eprintln!("Previous connection kept");
                    }
                    Err(e2) => eprintln!("\\connect: {e2}"),
                }
            } else {
                eprintln!("Previous connection kept");
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::print::PrintOptions;

    #[test]
    fn parse_bool_matches_parse_variable_bool_prefixes() {
        for (v, want) in [
            ("on", true),
            ("ON", true),
            ("oN", true),
            ("true", true),
            ("tr", true),
            ("t", true),
            ("yes", true),
            ("ye", true),
            ("1", true),
            ("off", false),
            ("of", false),
            ("f", false),
            ("false", false),
            ("no", false),
            ("n", false),
            ("0", false),
        ] {
            assert_eq!(parse_bool(v, None), Some(want), "{v}");
        }
        for bad in ["o", "onx", "truex", "2", "", "auto"] {
            assert_eq!(parse_bool(bad, None), None, "{bad}");
        }
    }

    #[test]
    fn do_pset_core_options() {
        let mut p = PrintOptions::default();
        assert!(do_pset(&mut p, "null", Some("(null)"), true));
        assert_eq!(p.null_string, "(null)");
        assert!(do_pset(&mut p, "format", Some("unaligned"), true));
        assert_eq!(p.format, print::FORMAT_UNALIGNED);
        assert!(do_pset(&mut p, "format", Some("csv"), true));
        assert_eq!(p.format, print::FORMAT_CSV);
        assert_eq!(pset_value_string("format", &p), "csv");
        assert!(do_pset(&mut p, "format", Some("wrap"), true));
        assert_eq!(p.format, print::FORMAT_WRAPPED);
        assert_eq!(pset_value_string("format", &p), "wrapped");
        assert!(do_pset(&mut p, "format", Some("AL"), true));
        assert_eq!(p.format, print::FORMAT_ALIGNED);
        assert!(do_pset(&mut p, "tuples_only", Some("on"), true));
        assert!(p.tuples_only);
        assert!(do_pset(&mut p, "t", None, true));
        assert!(!p.tuples_only);
        assert!(do_pset(&mut p, "expanded", Some("auto"), true));
        assert_eq!(p.expanded, 2);
        assert!(do_pset(&mut p, "x", Some("off"), true));
        assert_eq!(p.expanded, 0);
        assert!(do_pset(&mut p, "fieldsep", Some(","), true));
        assert_eq!(p.fieldsep, ",");
        assert!(do_pset(&mut p, "fieldsep_zero", None, true));
        assert!(p.fieldsep_zero);
        assert_eq!(p.field_sep(), "\0");
        assert!(do_pset(&mut p, "fieldsep", Some(":"), true));
        assert!(!p.fieldsep_zero);
        assert!(do_pset(&mut p, "recordsep", Some(";"), true));
        assert_eq!(p.recordsep, ";");
        assert!(do_pset(&mut p, "recordsep_zero", None, true));
        assert!(p.recordsep_zero);
        assert_eq!(p.record_sep(), "\0");
        assert!(do_pset(&mut p, "border", Some("2"), true));
        assert_eq!(p.border, 2);
        assert!(do_pset(&mut p, "columns", Some("40"), true));
        assert_eq!(p.columns, 40);
        assert!(do_pset(&mut p, "linestyle", Some("ascii"), true));
        assert!(do_pset(&mut p, "linestyle", Some("old"), true));
        assert_eq!(p.linestyle, "old-ascii");
        assert_eq!(pset_value_string("linestyle", &p), "old-ascii");
        assert!(do_pset(&mut p, "linestyle", Some("uni"), true));
        assert_eq!(p.linestyle, "unicode");
        assert!(do_pset(&mut p, "xheader_width", Some("column"), true));
        assert_eq!(p.xheader_width, "column");
        assert!(do_pset(&mut p, "xheader_width", Some("PAGE"), true));
        assert_eq!(p.xheader_width, "page");
        assert!(do_pset(&mut p, "xheader_width", Some("17"), true));
        assert_eq!(p.xheader_width, "17");
        assert_eq!(pset_value_string("xheader_width", &p), "17");
        assert!(do_pset(&mut p, "xheader_width", Some("full"), true));
        assert_eq!(p.xheader_width, "full");
        assert!(do_pset(&mut p, "csv_fieldsep", Some(";"), true));
        assert_eq!(p.csv_fieldsep, ";");
        assert!(do_pset(&mut p, "numericlocale", Some("off"), true));
        assert!(do_pset(&mut p, "footer", Some("off"), true));
        assert!(!p.default_footer);
        assert!(do_pset(&mut p, "pager", Some("always"), true));
        assert_eq!(p.pager, 2);
        assert!(do_pset(&mut p, "pager_min_lines", Some("10"), true));
        assert_eq!(p.pager_min_lines, 10);
        assert!(do_pset(&mut p, "title", Some("hello"), true));
        assert_eq!(p.title.as_deref(), Some("hello"));
        assert!(do_pset(&mut p, "tableattr", Some("border=1"), true));
        assert_eq!(p.tableattr.as_deref(), Some("border=1"));
        assert!(do_pset(
            &mut p,
            "unicode_border_linestyle",
            Some("double"),
            true
        ));
        assert_eq!(p.unicode_border_linestyle, "double");
    }

    #[test]
    fn do_pset_accepts_all_c_formats_and_rejects_invalid_values() {
        let mut p = PrintOptions::default();
        for (value, format, name) in [
            ("aligned", print::FORMAT_ALIGNED, "aligned"),
            ("asciidoc", print::FORMAT_ASCIIDOC, "asciidoc"),
            ("csv", print::FORMAT_CSV, "csv"),
            ("html", print::FORMAT_HTML, "html"),
            ("latex", print::FORMAT_LATEX, "latex"),
            (
                "latex-longtable",
                print::FORMAT_LATEX_LONGTABLE,
                "latex-longtable",
            ),
            ("troff-ms", print::FORMAT_TROFF_MS, "troff-ms"),
            ("unaligned", print::FORMAT_UNALIGNED, "unaligned"),
            ("wrapped", print::FORMAT_WRAPPED, "wrapped"),
        ] {
            assert!(do_pset(&mut p, "format", Some(value), true), "{value}");
            assert_eq!(p.format, format, "{value}");
            assert_eq!(pset_value_string("format", &p), name);
            assert_eq!(print::format_name(format), name);
        }
        // C prefix matching: "l" is latex; latex-longtable is special-cased.
        assert!(do_pset(&mut p, "format", Some("l"), true));
        assert_eq!(p.format, print::FORMAT_LATEX);
        assert!(do_pset(&mut p, "format", Some("latex-l"), true));
        assert_eq!(p.format, print::FORMAT_LATEX_LONGTABLE);
        assert!(do_pset(&mut p, "format", Some("T"), true));
        assert_eq!(p.format, print::FORMAT_TROFF_MS);
        // "a" is ambiguous between aligned and asciidoc; state is unchanged.
        let before = p.format;
        assert!(!do_pset(&mut p, "format", Some("a"), true));
        assert_eq!(p.format, before);
        assert!(!do_pset(&mut p, "format", Some("bogus"), true));
        assert_eq!(p.format, before);
        assert!(!do_pset(&mut p, "linestyle", Some("bogus"), true));
        assert_eq!(p.linestyle, "ascii");
        assert!(!do_pset(&mut p, "xheader_width", Some("0"), true));
        assert!(!do_pset(&mut p, "xheader_width", Some("foo"), true));
        assert_eq!(p.xheader_width, "full");
        assert!(!do_pset(&mut p, "csv_fieldsep", Some("::"), true));
        assert!(!do_pset(&mut p, "csv_fieldsep", Some("\""), true));
        assert!(!do_pset(&mut p, "bogus", None, true));
        assert!(!do_pset(&mut p, "tuples_only", Some("maybe"), true));
        assert!(!do_pset(&mut p, "pager", Some("sometimes"), true));
        assert!(!do_pset(&mut p, "pager_min_lines", Some("abc"), true));
        assert!(!do_pset(&mut p, "expanded", Some("maybe"), true));
    }

    #[test]
    fn scan_option_trailing_semicolon_matches_c() {
        let vars = std::collections::HashMap::new();
        let mut rest = "foo;;";
        assert_eq!(scan_option(&mut rest, &vars, true).as_deref(), Some("foo"));
        let mut rest = "foo;bar;";
        assert_eq!(
            scan_option(&mut rest, &vars, true).as_deref(),
            Some("foo;bar")
        );
        let mut rest = "'foo;';";
        assert_eq!(scan_option(&mut rest, &vars, true).as_deref(), Some("foo;"));
        let mut rest = "'foo;'";
        assert_eq!(scan_option(&mut rest, &vars, true).as_deref(), Some("foo;"));
        let mut rest = ";";
        assert_eq!(scan_option(&mut rest, &vars, true), None);
        let mut rest = "''";
        assert_eq!(scan_option(&mut rest, &vars, true).as_deref(), Some(""));
        // Without the flag (\T, \pset, ...), semicolons are kept verbatim.
        let mut rest = "foo;";
        assert_eq!(
            scan_option(&mut rest, &vars, false).as_deref(),
            Some("foo;")
        );
    }

    #[test]
    fn fieldsep_zero_clears_separator_like_c_pset_value_string() {
        let mut p = PrintOptions::default();
        assert!(do_pset(&mut p, "fieldsep_zero", None, true));
        assert_eq!(pset_value_string("fieldsep", &p), "''");
        assert!(do_pset(&mut p, "recordsep_zero", None, true));
        assert_eq!(pset_value_string("recordsep", &p), "''");
    }

    #[test]
    fn cli_pset_splits_at_first_equals_and_supports_no_value_toggle() {
        let mut p = PrintOptions::default();
        // -P null=a=b: value is everything after the first '='.
        assert!(do_pset_cli(&mut p, "null=a=b"));
        assert_eq!(p.null_string, "a=b");
        // -P tuples_only (no '=') toggles the boolean.
        assert!(do_pset_cli(&mut p, "t"));
        assert!(p.tuples_only);
        assert!(do_pset_cli(&mut p, "t"));
        assert!(!p.tuples_only);
        // -P format=csv is now a supported format.
        assert!(do_pset_cli(&mut p, "format=csv"));
        assert_eq!(p.format, print::FORMAT_CSV);
        // Invalid values fail and leave state unchanged.
        assert!(!do_pset_cli(&mut p, "format=bogus"));
        assert_eq!(p.format, print::FORMAT_CSV);
        assert!(!do_pset_cli(&mut p, "bogus=1"));
    }

    #[test]
    fn pset_value_strings_reflect_wrapped_linestyle_and_xheader_width() {
        let mut p = PrintOptions::default();
        assert!(do_pset(&mut p, "format", Some("wrapped"), true));
        assert!(do_pset(&mut p, "linestyle", Some("old-ascii"), true));
        assert!(do_pset(&mut p, "xheader_width", Some("column"), true));
        assert_eq!(pset_value_string("format", &p), "wrapped");
        assert_eq!(pset_value_string("linestyle", &p), "old-ascii");
        assert_eq!(pset_value_string("xheader_width", &p), "column");
        assert!(do_pset(&mut p, "xheader_width", Some("9"), true));
        assert_eq!(pset_value_string("xheader_width", &p), "9");
        assert!(do_pset(&mut p, "linestyle", Some("unicode"), true));
        assert_eq!(pset_value_string("linestyle", &p), "unicode");
    }

    #[test]
    fn scan_option_quote_flag_and_filepipe_match_lexer_rules() {
        let vars = std::collections::HashMap::new();
        let mut rest = "'-n' plain";
        assert_eq!(
            scan_option_q(&mut rest, &vars, false, false),
            Some(("-n".to_string(), true))
        );
        assert_eq!(
            scan_option_q(&mut rest, &vars, false, false),
            Some(("plain".to_string(), false))
        );
        // OT_FILEPIPE consumes the whole rest of line, including spaces and
        // backslashes, without quote/variable processing.
        let mut rest = "|cat > out file \\x";
        assert_eq!(
            scan_option_q(&mut rest, &vars, false, true),
            Some(("|cat > out file \\x".to_string(), false))
        );
        assert_eq!(rest, "");
        // Trailing semicolons/whitespace are stripped for \o-style wholeline.
        let mut rest = "|cat > out;  ";
        assert_eq!(
            scan_option_q(&mut rest, &vars, true, true),
            Some(("|cat > out".to_string(), false))
        );
        // Quoted semicolons are not part of the unquoted tail.
        let mut rest = "'foo;';";
        assert_eq!(
            scan_option_q(&mut rest, &vars, true, false),
            Some(("foo;".to_string(), true))
        );
    }

    #[test]
    fn variable_name_validation_and_special_variables_match_c() {
        assert!(valid_variable_name("abc_123"));
        assert!(valid_variable_name("é"));
        assert!(!valid_variable_name(""));
        assert!(!valid_variable_name("-a"));
        assert!(!valid_variable_name("a b"));
        let mut vars = std::collections::HashMap::new();
        assert!(set_variable_checked(&mut vars, "x", Some("1".to_string())));
        assert_eq!(vars.get("x").map(String::as_str), Some("1"));
        assert!(set_variable_checked(&mut vars, "x", None));
        assert!(!vars.contains_key("x"));
        assert!(!set_variable_checked(
            &mut vars,
            "-bad",
            Some("v".to_string())
        ));
        // Deleting an invalid name is a silent no-op like C.
        assert!(set_variable_checked(&mut vars, "-bad", None));
        assert!(is_special_variable("ON_ERROR_STOP"));
        assert!(is_special_variable("PROMPT1"));
        assert!(!is_special_variable("foo"));
    }

    #[test]
    fn pset_value_strings_match_c_defaults() {
        let p = PrintOptions::default();
        let cases = [
            ("border", "1"),
            ("columns", "0"),
            ("csv_fieldsep", "','"),
            ("expanded", "off"),
            ("fieldsep", "'|'"),
            ("fieldsep_zero", "off"),
            ("footer", "on"),
            ("format", "aligned"),
            ("linestyle", "ascii"),
            ("null", "''"),
            ("numericlocale", "off"),
            ("pager", "1"),
            ("pager_min_lines", "0"),
            ("recordsep", "'\\n'"),
            ("recordsep_zero", "off"),
            ("tableattr", ""),
            ("title", ""),
            ("tuples_only", "off"),
            ("unicode_border_linestyle", "single"),
            ("unicode_column_linestyle", "single"),
            ("unicode_header_linestyle", "single"),
            ("xheader_width", "full"),
        ];
        for (param, want) in cases {
            assert_eq!(pset_value_string(param, &p), want, "{param}");
        }
    }

    #[test]
    fn parse_copy_builds_c_shaped_before_after_and_targets() {
        let o = parse_slash_copy(Some("t from 'f'")).expect("parse");
        assert_eq!(o.before_tofrom, " t");
        assert_eq!(o.after_tofrom, None);
        assert_eq!(o.file.as_deref(), Some("f"));
        assert!(o.from && !o.program && !o.psql_inout);

        let o = parse_slash_copy(Some("( select 1 ) to stdout with (format csv)")).unwrap();
        assert_eq!(o.before_tofrom, " ( select 1 )");
        assert_eq!(o.after_tofrom.as_deref(), Some("with (format csv)"));
        assert_eq!(o.file, None);
        assert!(!o.from && !o.psql_inout);

        let o = parse_slash_copy(Some("public.t (a, \"B\") from stdin with (format csv)")).unwrap();
        assert_eq!(o.before_tofrom, " public.t ( a, \"B\" )");
        assert_eq!(o.after_tofrom.as_deref(), Some("with (format csv)"));
        assert_eq!(o.file, None);
        assert!(o.from);

        let o = parse_slash_copy(Some("binary t from pstdin")).unwrap();
        assert_eq!(o.before_tofrom, "binary t");
        assert!(o.from && o.psql_inout);

        let o = parse_slash_copy(Some("schema.t to program 'cat > f'")).unwrap();
        assert_eq!(o.before_tofrom, " schema.t");
        assert_eq!(o.file.as_deref(), Some("cat > f"));
        assert!(o.program && !o.from);

        let o = parse_slash_copy(Some("t from 'f'   with (format text)")).unwrap();
        assert_eq!(o.before_tofrom, " t");
        // Only one whitespace char is consumed after the filename token, so
        // the extra spaces stay in the remainder like strtokx.
        assert_eq!(o.after_tofrom.as_deref(), Some("  with (format text)"));
    }

    #[test]
    fn parse_copy_tokenizer_and_strip_quotes_match_stringutils() {
        let mut tk = CopyTok::new("a.b(c, \"D\")");
        assert_eq!(
            tk.next(" \t\n\r", Some(".,()"), Some("\""), None, false, false)
                .as_deref(),
            Some("a")
        );
        assert_eq!(
            tk.next(" \t\n\r", Some(".,()"), Some("\""), None, false, false)
                .as_deref(),
            Some(".")
        );
        assert_eq!(
            tk.next(" \t\n\r", Some(".,()"), Some("\""), None, false, false)
                .as_deref(),
            Some("b")
        );
        assert_eq!(
            tk.next(" \t\n\r", Some(".,()"), Some("\""), None, false, false)
                .as_deref(),
            Some("(")
        );
        // Inside a column list C tokenizes with delim "()", so commas stay
        // part of the token.
        assert_eq!(
            tk.next(" \t\n\r", Some("()"), Some("\""), None, false, false)
                .as_deref(),
            Some("c,")
        );
        assert_eq!(
            tk.next(" \t\n\r", Some("()"), Some("\""), None, false, false)
                .as_deref(),
            Some("\"D\"")
        );
        assert_eq!(
            tk.next(" \t\n\r", Some("()"), Some("\""), None, false, false)
                .as_deref(),
            Some(")")
        );
        assert_eq!(strip_quotes("'a''b'", '\'', None), "a'b");
        assert_eq!(strip_quotes("'plain'", '\'', None), "plain");
        assert_eq!(strip_quotes("unquoted", '\'', None), "unquoted");
    }

    #[test]
    fn watch_number_and_title_helpers_match_c_parsing() {
        assert_eq!(parse_watch_double("0.25"), Some(0.25));
        assert_eq!(parse_watch_double("1e2"), Some(100.0));
        assert_eq!(parse_watch_double("abc"), None);
        assert_eq!(parse_watch_double(""), None);
        assert_eq!(parse_watch_int("10"), Some(10));
        assert_eq!(parse_watch_int("0"), Some(0));
        assert_eq!(parse_watch_int("1x"), None);
        assert_eq!(parse_watch_int(""), None);
        assert_eq!(c_format_g(0.0), "0");
        assert_eq!(c_format_g(2.0), "2");
        assert_eq!(c_format_g(0.25), "0.25");
        assert_eq!(c_format_g(1.234_567_89), "1.23457");
        let t = watch_title(None, 250);
        assert!(t.ends_with(" (every 0.25s)\n"), "{t}");
        let t = watch_title(Some("My Title"), 0);
        assert!(t.starts_with("My Title\t"), "{t}");
        assert!(t.ends_with(" (every 0s)\n"), "{t}");
        assert!(watch_interval_valid("2"));
        assert!(watch_interval_valid("0"));
        assert!(watch_interval_valid("1000000"));
        assert!(!watch_interval_valid("-1"));
        assert!(!watch_interval_valid("1000001"));
        assert!(!watch_interval_valid("abc"));
        assert!(!watch_interval_valid(""));
        assert!(!watch_interval_valid("1e500"));
    }

    #[test]
    fn help_topic_trailing_strip_matches_whole_line_semicolon_rule() {
        assert_eq!(strip_help_trailing("copy;  "), "copy");
        assert_eq!(strip_help_trailing("select ; ;"), "select");
        assert_eq!(strip_help_trailing("create table"), "create table");
    }

    #[test]
    fn getresults_requested_count_uses_atoi_and_rejects_negative() {
        assert_eq!(getresults_requested(None), Ok(0));
        assert_eq!(getresults_requested(Some("")), Ok(0));
        assert_eq!(getresults_requested(Some("0")), Ok(0));
        assert_eq!(getresults_requested(Some("1")), Ok(1));
        assert_eq!(getresults_requested(Some(" 12")), Ok(12));
        assert_eq!(getresults_requested(Some("3junk")), Ok(3));
        assert_eq!(getresults_requested(Some("+2")), Ok(2));
        assert_eq!(getresults_requested(Some("-0")), Ok(0));
        assert_eq!(getresults_requested(Some("-1")), Err(()));
        assert_eq!(getresults_requested(Some("  -5")), Err(()));
    }
}
