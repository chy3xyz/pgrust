//! psql, ported to Rust for pgrust. Increment 1 scope (see README.md):
//! v3-protocol client (startup/auth/simple/extended/COPY), the interactive
//! REPL with psql's prompt rules, statement extraction, the core
//! meta-commands, and print.c-fidelity result rendering.

#![allow(clippy::too_many_lines)]

mod args;
mod auth;
mod commands;
mod conninfo;
mod describe;
mod errmsg;
mod help;
mod input;
mod lexer;
mod print;
mod proto;
#[cfg(not(target_family = "wasm"))]
mod secure;

use std::collections::HashMap;
use std::io::{IsTerminal, Read, Write};
use std::process::{Child, ChildStdout, Command, Stdio};

use lexer::{ScanItem, ScanSnapshot, ScanState};
use print::PrintOptions;
use proto::{Conn, ExecStatus, PipelineStatus, QueryResult};

/// The psql version whose behavior this port tracks.
pub const PSQL_VERSION: &str = "18.6";

pub struct ConnParams {
    pub host: String,
    /// hostaddr= option: dial this address while keeping `host` for SNI /
    /// verify-full name matching (libpq fe-connect.c).
    pub hostaddr: String,
    pub port: String,
    pub user: String,
    pub dbname: String,
    pub password: Option<String>,
    /// get_progname(argv[0]) (startup.c:152), sent as the application name.
    pub progname: String,
    /// Resolved libpq connection options (explicit > service > env >
    /// compiled defaults), including TLS settings for reconnect (\c).
    pub opts: Vec<(String, String)>,
}

/// Query result output stream selected by \o (and closed/swapped on each \o).
pub enum QueryOutput {
    Stdout,
    File(std::fs::File),
    Pipe(Child),
}

impl QueryOutput {
    fn write_bytes(&mut self, data: &[u8]) -> std::io::Result<()> {
        match self {
            QueryOutput::Stdout => std::io::stdout().write_all(data),
            QueryOutput::File(f) => f.write_all(data),
            QueryOutput::Pipe(c) => match c.stdin.as_mut() {
                Some(w) => w.write_all(data),
                None => Ok(()),
            },
        }
    }

    fn flush_out(&mut self) {
        let _ = match self {
            QueryOutput::Stdout => std::io::stdout().flush(),
            QueryOutput::File(f) => f.flush(),
            QueryOutput::Pipe(c) => match c.stdin.as_mut() {
                Some(w) => w.flush(),
                None => Ok(()),
            },
        };
    }

    /// Close the current stream (wait for a pipe if any); returns its exit
    /// status when it was a pipe.
    pub fn close(&mut self) -> Option<std::process::ExitStatus> {
        self.flush_out();
        if let QueryOutput::Pipe(c) = self {
            drop(c.stdin.take());
            return c.wait().ok();
        }
        None
    }
}

impl Write for QueryOutput {
    fn write(&mut self, buf: &[u8]) -> std::io::Result<usize> {
        match self {
            QueryOutput::Stdout => std::io::stdout().write(buf),
            QueryOutput::File(f) => f.write(buf),
            QueryOutput::Pipe(c) => match c.stdin.as_mut() {
                Some(w) => w.write(buf),
                None => Ok(buf.len()),
            },
        }
    }

    fn flush(&mut self) -> std::io::Result<()> {
        match self {
            QueryOutput::Stdout => std::io::stdout().flush(),
            QueryOutput::File(f) => f.flush(),
            QueryOutput::Pipe(c) => match c.stdin.as_mut() {
                Some(w) => w.flush(),
                None => Ok(()),
            },
        }
    }
}

/// Open a \o / \g target exactly like openQueryOutputFile: None or empty is
/// stdout, a leading '|' is a shell pipe, anything else is a created file.
pub fn open_query_output(fname: Option<&str>) -> Result<QueryOutput, String> {
    let Some(fname) = fname else {
        return Ok(QueryOutput::Stdout);
    };
    if fname.is_empty() {
        return Ok(QueryOutput::Stdout);
    }
    if let Some(cmd) = fname.strip_prefix('|') {
        let _ = std::io::stdout().flush();
        let child = Command::new("/bin/sh")
            .arg("-c")
            .arg(cmd)
            .stdin(Stdio::piped())
            .spawn()
            .map_err(|e| format!("{fname}: {}", input::io_errmsg(&e)))?;
        return Ok(QueryOutput::Pipe(child));
    }
    std::fs::File::create(fname)
        .map(QueryOutput::File)
        .map_err(|e| format!("{fname}: {}", input::io_errmsg(&e)))
}

/// pset.send_mode (settings.h PSQL_SEND_MODE).
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum SendMode {
    Query,
    ExtendedClose,
    ExtendedParse,
    ExtendedQueryParams,
    ExtendedQueryPrepared,
    PipelineSync,
    StartPipeline,
    EndPipeline,
    Flush,
    FlushRequest,
    GetResults,
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub enum IfState {
    True,
    False,
    Ignored,
    ElseTrue,
    ElseFalse,
}

pub struct CondFrame {
    pub state: IfState,
    /// Query buffer + lexer state at the start of this branch, restored
    /// when an inactive branch's text is discarded.
    pub saved: Option<ScanSnapshot>,
}

/// Client-side data source for `\copy ... FROM` (C's pset.copyStream).
/// None while a COPY IN is active means the current command source
/// (InputStack, inline `\copy ... from stdin` / SQL COPY FROM STDIN).
pub enum CopyInSource {
    /// Process stdin (`\copy ... from pstdin`).
    Stdin,
    File {
        file: std::fs::File,
        path: String,
    },
    Program {
        child: Child,
        stdout: ChildStdout,
        cmd: String,
    },
}

/// Client-side data sink for `\copy ... TO` (C's pset.copyStream for COPY OUT).
pub enum CopyOutDest {
    /// pset.queryFout (`stdout`, or the `\o` stream).
    QueryOut,
    /// Process stdout (`pstdout`).
    Stdout,
    File {
        file: std::fs::File,
        path: String,
    },
    Program {
        child: Child,
        cmd: String,
    },
}

pub struct PsqlState {
    pub conn: Option<Conn>,
    pub cparams: ConnParams,
    pub vars: HashMap<String, String>,
    pub popt: PrintOptions,
    /// \o query output stream (queryFout).
    pub query_out: QueryOutput,
    /// Active `\copy` input/output streams (opened by do_copy, finalized
    /// after its SendQuery returns).
    pub copy_in: Option<CopyInSource>,
    pub copy_out: Option<CopyOutDest>,
    /// \watch in progress: SetResultVariables is suppressed for its queries.
    pub watch_mode: bool,
    /// Tuple count of the first result of the last query (for \watch m=).
    pub last_query_rows: usize,
    /// \g / \gset / \gexec / \gdesc one-shot triggers (reset by send_query).
    pub gset_prefix: Option<String>,
    pub gexec_flag: bool,
    pub gdesc_flag: bool,
    pub gfname: Option<String>,
    /// Extended-query / pipeline state mirroring pset fields in psql.
    pub send_mode: SendMode,
    pub stmt_name: Option<String>,
    pub bind_params: Vec<String>,
    pub requested_results: i32,
    pub piped_commands: i32,
    pub piped_syncs: i32,
    pub available_results: i32,
    /// \if / \elif / \else nesting stack.
    pub cond_stack: Vec<CondFrame>,
    pub timing: bool,
    pub quiet: bool,
    /// -a / --echo-all: echo every non-interactive input line (and -c action)
    /// to stdout before executing it (mainloop.c, startup.c).
    pub echo_all: bool,
    pub interactive: bool,
    /// stdin is a terminal (PSQL_INTERACTIVE overrides the fd report).
    pub stdin_is_tty: bool,
    pub last_error: bool,
    /// Current client encoding name (pset.encoding / ENCODING variable).
    pub encoding: String,
    /// Last error result saved for \errverbose (pset.last_error_result) and
    /// the query text associated with it (for LINE/caret display).
    pub last_error_diag: Option<proto::ErrorFields>,
    pub last_error_query: Option<String>,
    /// \restrict key while restricted mode is active (None = not restricted).
    pub restricted_key: Option<String>,
    /// wasm raw-fd transport override (fd 3 read / fd 4 write).
    pub fd_transport: Option<(i32, i32)>,
    /// Lines pending from \i etc. are handled by the caller's input stack.
    pub quit: bool,
    pub exit_code: i32,
}

impl PsqlState {
    fn var_bool(&self, name: &str) -> bool {
        matches!(
            self.vars.get(name).map(|s| s.as_str()),
            Some("on") | Some("true") | Some("1") | Some("yes")
        )
    }

    /// clean_extended_state (common.c): drop pending \parse / \bind state
    /// and reset the next-query send mode to a plain query.
    pub fn clean_extended_state(&mut self) {
        self.send_mode = SendMode::Query;
        self.stmt_name = None;
        self.bind_params.clear();
    }

    pub fn pipeline_active(&self) -> bool {
        self.conn
            .as_ref()
            .map(|c| c.pipeline != PipelineStatus::Off)
            .unwrap_or(false)
    }
}

fn env_or(name: &str, def: &str) -> String {
    std::env::var(name)
        .ok()
        .filter(|v| !v.is_empty())
        .unwrap_or_else(|| def.to_string())
}

pub(crate) fn os_user() -> String {
    #[cfg(not(target_family = "wasm"))]
    unsafe {
        let pw = libc::getpwuid(libc::geteuid());
        if !pw.is_null() && !(*pw).pw_name.is_null() {
            return std::ffi::CStr::from_ptr((*pw).pw_name)
                .to_string_lossy()
                .into_owned();
        }
    }
    env_or("USER", "postgres")
}

/// Build ConnParams from a resolved option array (after validation). Shared
/// by the CLI startup path and \connect so \c keeps TLS options / re-resolves
/// conninfo strings the same way.
pub(crate) fn params_from_resolved(
    opts: Vec<(String, String)>,
    progname: String,
) -> Result<ConnParams, String> {
    conninfo::check_transport_options(&opts)?;
    let host_raw = conninfo::opt(&opts, "host").unwrap_or("").to_string();
    let hostaddr = conninfo::opt(&opts, "hostaddr").unwrap_or("").to_string();
    let host = if host_raw.is_empty() && hostaddr.is_empty() {
        DEFAULT_PGSOCKET_DIR.to_string()
    } else {
        host_raw
    };
    let port_raw = conninfo::opt(&opts, "port").unwrap_or("5432");
    let port = if port_raw.is_empty() {
        "5432".to_string()
    } else {
        port_raw.to_string()
    };
    if port.parse::<u16>().is_err() {
        return Err(format!(
            "invalid integer value \"{port}\" for connection option \"port\""
        ));
    }
    let user = conninfo::opt(&opts, "user")
        .filter(|v| !v.is_empty())
        .map(str::to_string)
        .unwrap_or_else(os_user);
    let dbname = conninfo::opt(&opts, "dbname")
        .filter(|v| !v.is_empty())
        .map(str::to_string)
        .unwrap_or_else(|| user.clone());
    let password = conninfo::opt(&opts, "password")
        .filter(|v| !v.is_empty())
        .map(str::to_string);
    Ok(ConnParams {
        host,
        hostaddr,
        port,
        user,
        dbname,
        password,
        progname,
        opts,
    })
}

/// Resolve explicit options through the libpq defaults ladder and build
/// validated connection parameters.
pub(crate) fn resolve_params(
    explicit: Vec<(String, String)>,
    progname: String,
) -> Result<ConnParams, String> {
    let opts = conninfo::resolve_options(explicit)?;
    params_from_resolved(opts, progname)
}

fn startup_params(p: &ConnParams) -> Vec<(&str, &str)> {
    let mut params: Vec<(&str, &str)> =
        vec![("user", p.user.as_str()), ("database", p.dbname.as_str())];
    let app = conninfo::opt(&p.opts, "application_name")
        .filter(|v| !v.is_empty())
        .unwrap_or(&p.progname);
    params.push(("application_name", app));
    if let Some(enc) = conninfo::opt(&p.opts, "client_encoding").filter(|v| !v.is_empty()) {
        params.push(("client_encoding", enc));
    }
    if let Some(opts) = conninfo::opt(&p.opts, "options").filter(|v| !v.is_empty()) {
        params.push(("options", opts));
    }
    params
}

fn attach_notice_hook(conn: &mut Conn) {
    conn.notice_hook = Box::new(|f| {
        let msg = errmsg::build_message(f, None, false);
        eprint!("{msg}");
        let _ = std::io::stderr().flush();
    });
}

fn run_startup(
    mut conn: Conn,
    p: &ConnParams,
    channel_binding: conninfo::ChannelBinding,
    sslcertmode_require: bool,
    prefix: &str,
) -> Result<Conn, String> {
    attach_notice_hook(&mut conn);
    let params = startup_params(p);
    conn.startup(
        &params,
        &p.user,
        p.password.as_deref(),
        channel_binding,
        sslcertmode_require,
    )
    .map_err(|e| format!("{prefix}{e}"))?;
    Ok(conn)
}

/// Open a transport + TLS negotiate (when enabled) + run startup for the
/// given params. Returns the live conn or a libpq-shaped error message.
pub fn do_connect(st: &PsqlState, p: &ConnParams) -> Result<Conn, String> {
    let channel_binding = conninfo::check_transport_options(&p.opts)?;
    let sslcertmode_require = conninfo::opt(&p.opts, "sslcertmode") == Some("require");

    if let Some((rfd, wfd)) = st.fd_transport {
        let conn = Conn::new(Box::new(proto::FdTransport::new(rfd, wfd)));
        let prefix = if p.host.starts_with('/') {
            format!(
                "connection to server on socket \"{}/.s.PGSQL.{}\" failed: ",
                p.host, p.port
            )
        } else {
            format!(
                "connection to server at \"{}\", port {} failed: ",
                p.host, p.port
            )
        };
        return run_startup(conn, p, channel_binding, sslcertmode_require, &prefix);
    }
    if p.host.starts_with('/') {
        #[cfg(unix)]
        {
            let path = format!("{}/.s.PGSQL.{}", p.host, p.port);
            match std::os::unix::net::UnixStream::connect(&path) {
                Ok(s) => {
                    let conn = Conn::new(Box::new(proto::UnixTransport(s)));
                    let prefix = format!("connection to server on socket \"{path}\" failed: ");
                    return run_startup(conn, p, channel_binding, sslcertmode_require, &prefix);
                }
                Err(e) => {
                    return Err(format!(
                        "connection to server on socket \"{path}\" failed: {e}"
                    ))
                }
            }
        }
        #[cfg(not(unix))]
        {
            return Err("unix-domain sockets are not supported on this platform".into());
        }
    }

    let methods = conninfo::encryption_methods(&p.opts, false);
    let port: u16 = p.port.parse().unwrap_or(5432u16);
    let dial_host = if !p.hostaddr.is_empty() {
        p.hostaddr.as_str()
    } else {
        p.host.as_str()
    };
    let display_host = if !p.host.is_empty() {
        p.host.as_str()
    } else {
        p.hostaddr.as_str()
    };
    let prefix = format!(
        "connection to server at \"{display_host}\", port {} failed: ",
        p.port
    );
    let direct = conninfo::opt(&p.opts, "sslnegotiation") == Some("direct");
    let mut errs = String::new();
    let mut idx = 0usize;
    while idx < methods.len() {
        let method = methods[idx];
        idx += 1;
        let mut stream = match std::net::TcpStream::connect((dial_host, port)) {
            Ok(s) => s,
            Err(e) => {
                let msg = format!("{prefix}{e}");
                if errs.is_empty() {
                    return Err(msg);
                }
                errs.push('\n');
                errs.push_str(&msg);
                return Err(errs);
            }
        };
        let _ = stream.set_nodelay(true);
        let mut use_tls = false;
        #[cfg(not(target_family = "wasm"))]
        if method == conninfo::Encryption::Ssl {
            if !direct {
                let req: [u8; 8] = [0, 0, 0, 8, 0x04, 0xd2, 0x16, 0x2f];
                if let Err(e) = stream.write_all(&req) {
                    let msg = format!("{prefix}could not send SSL negotiation packet: {e}");
                    if errs.is_empty() {
                        return Err(msg);
                    }
                    errs.push('\n');
                    errs.push_str(&msg);
                    return Err(errs);
                }
                let mut response = [0u8; 1];
                if let Err(e) = stream.read_exact(&mut response) {
                    let msg = format!("{prefix}{e}");
                    if errs.is_empty() {
                        return Err(msg);
                    }
                    errs.push('\n');
                    errs.push_str(&msg);
                    return Err(errs);
                }
                match response[0] {
                    b'S' => use_tls = true,
                    b'N' => {
                        if methods.get(idx) == Some(&conninfo::Encryption::Plain) {
                            // Fall back to plaintext on the same connection
                            // (prefer: server said no to SSLRequest).
                            idx += 1;
                            use_tls = false;
                        } else {
                            let msg = format!(
                                "{prefix}server does not support SSL, but SSL was required"
                            );
                            if errs.is_empty() {
                                return Err(msg);
                            }
                            errs.push('\n');
                            errs.push_str(&msg);
                            return Err(errs);
                        }
                    }
                    b'E' => {
                        return Err(format!(
                            "{prefix}server sent an error response during SSL exchange"
                        ))
                    }
                    other => {
                        return Err(format!(
                            "{prefix}received invalid response to SSL negotiation: {}",
                            other as char
                        ))
                    }
                }
            } else {
                use_tls = true;
            }
        }
        #[cfg(target_family = "wasm")]
        let _ = method;

        let transport: Box<dyn proto::Transport> = if use_tls {
            #[cfg(not(target_family = "wasm"))]
            {
                match secure::connect(stream, &p.opts, &p.host, direct) {
                    Ok(t) => Box::new(t),
                    Err(e) => {
                        let msg = format!("{prefix}{e}");
                        if idx < methods.len() {
                            if !errs.is_empty() {
                                errs.push('\n');
                            }
                            errs.push_str(&msg);
                            continue;
                        }
                        if errs.is_empty() {
                            return Err(msg);
                        }
                        errs.push('\n');
                        errs.push_str(&msg);
                        return Err(errs);
                    }
                }
            }
            #[cfg(target_family = "wasm")]
            {
                return Err("TLS is not supported on this platform".into());
            }
        } else {
            Box::new(proto::TcpTransport(stream))
        };

        let mut conn = Conn::new(transport);
        attach_notice_hook(&mut conn);
        let params = startup_params(p);
        match conn.startup(
            &params,
            &p.user,
            p.password.as_deref(),
            channel_binding,
            sslcertmode_require,
        ) {
            Ok(()) => return Ok(conn),
            Err(e) => {
                let msg = format!("{prefix}{e}");
                if idx < methods.len() {
                    if !errs.is_empty() {
                        errs.push('\n');
                    }
                    errs.push_str(&msg);
                    continue;
                }
                if errs.is_empty() {
                    return Err(msg);
                }
                errs.push('\n');
                errs.push_str(&msg);
                return Err(errs);
            }
        }
    }
    if errs.is_empty() {
        Err(format!("{prefix}could not establish connection"))
    } else {
        Err(errs)
    }
}

// ------------------------------------------------------------ query results

fn field_align(type_oid: u32) -> char {
    // printquery.c column alignment: numerics are right-aligned.
    match type_oid {
        20 | 21 | 23 | 26 | 28 | 29 | 700 | 701 | 790 | 1700 | 5069 => 'r',
        _ => 'l',
    }
}

pub fn result_to_table(r: &QueryResult) -> print::Table {
    print::Table {
        title: None,
        headers: r.fields.iter().map(|f| f.name.clone()).collect(),
        aligns: r.fields.iter().map(|f| field_align(f.type_oid)).collect(),
        cells: r
            .rows
            .iter()
            .map(|row| {
                row.iter()
                    .map(|c| c.as_ref().map(|b| String::from_utf8_lossy(b).into_owned()))
                    .collect()
            })
            .collect(),
        footers: None,
    }
}

/// PrintTiming (common.c).
fn print_timing(elapsed_ms: f64) {
    if elapsed_ms < 1000.0 {
        println!("Time: {elapsed_ms:.3} ms");
        return;
    }
    let seconds = elapsed_ms / 1000.0;
    if seconds < 60.0 {
        let minutes = (seconds / 60.0) as i64;
        println!(
            "Time: {elapsed_ms:.3} ms ({:02}:{:06.3})",
            minutes,
            seconds - (minutes as f64) * 60.0
        );
        return;
    }
    let minutes = (seconds / 60.0) as i64;
    let seconds = seconds - (minutes as f64) * 60.0;
    if minutes < 60 {
        println!("Time: {elapsed_ms:.3} ms ({minutes:02}:{seconds:06.3})");
        return;
    }
    let hours = minutes / 60;
    let minutes = minutes % 60;
    if hours < 24 {
        println!("Time: {elapsed_ms:.3} ms ({hours:02}:{minutes:02}:{seconds:06.3})");
    } else {
        let days = hours / 24;
        let hours = hours % 24;
        println!("Time: {elapsed_ms:.3} ms ({days:.0} d {hours:02}:{minutes:02}:{seconds:06.3})");
    }
}

fn print_notifications(conn: &mut Conn, out: &mut QueryOutput) {
    while let Some(n) = conn.notifies.pop_front() {
        if n.extra.is_empty() {
            let _ = writeln!(
                out,
                "Asynchronous notification \"{}\" received from server process with PID {}.",
                n.channel, n.be_pid
            );
        } else {
            let _ = writeln!(
                out,
                "Asynchronous notification \"{}\" with payload \"{}\" received from server process with PID {}.",
                n.channel, n.extra, n.be_pid
            );
        }
    }
    out.flush_out();
}

fn print_tuples(r: &QueryResult, opt: &PrintOptions, out: &mut dyn Write) -> std::io::Result<()> {
    let mut t = result_to_table(r);
    print::apply_numeric_locale(&mut t, opt);
    if let Some(title) = &opt.title {
        t.title = Some(title.clone());
    }
    print::print_table(&t, opt, out)?;
    out.flush()
}

fn print_query_status(r: &QueryResult, opt: &PrintOptions, quiet: bool, out: &mut dyn Write) {
    if opt.format == print::FORMAT_HTML {
        let _ = write!(out, "<p>");
        for c in r.cmd_tag.chars() {
            match c {
                '&' => {
                    let _ = out.write_all(b"&amp;");
                }
                '<' => {
                    let _ = out.write_all(b"&lt;");
                }
                '>' => {
                    let _ = out.write_all(b"&gt;");
                }
                '"' => {
                    let _ = out.write_all(b"&quot;");
                }
                _ => {
                    let _ = write!(out, "{c}");
                }
            }
        }
        let _ = writeln!(out, "</p>");
    } else {
        let _ = writeln!(out, "{}", r.cmd_tag);
    }
    let _ = out.flush();
    let _ = quiet;
}

// --------------------------------------------------- result variables (18.x)

/// PQcmdTuples (fe-exec.c): digits from INSERT's count field, or from the
/// single count field of SELECT/UPDATE/DELETE/MERGE/FETCH/MOVE/COPY.
fn cmd_tuples(tag: &str) -> String {
    let all_digits = |s: &str| !s.is_empty() && s.bytes().all(|b| b.is_ascii_digit());
    if let Some(rest) = tag.strip_prefix("INSERT ") {
        if let Some((oid, cnt)) = rest.split_once(' ') {
            if all_digits(oid) && all_digits(cnt) {
                return cnt.to_string();
            }
        }
        return String::new();
    }
    let rest = tag
        .strip_prefix("SELECT ")
        .or_else(|| tag.strip_prefix("DELETE "))
        .or_else(|| tag.strip_prefix("UPDATE "))
        .or_else(|| tag.strip_prefix("FETCH "))
        .or_else(|| tag.strip_prefix("MERGE "))
        .or_else(|| tag.strip_prefix("MOVE "))
        .or_else(|| tag.strip_prefix("COPY "));
    match rest {
        Some(r) if all_digits(r) => r.to_string(),
        _ => String::new(),
    }
}

/// PQoidValue (fe-exec.c): INSERT's OID field, else InvalidOid (0).
fn oid_value(tag: &str) -> u32 {
    let Some(rest) = tag.strip_prefix("INSERT ") else {
        return 0;
    };
    let bytes = rest.as_bytes();
    if bytes.first().map_or(true, |b| !b.is_ascii_digit()) {
        return 0;
    }
    let end = bytes
        .iter()
        .position(|&b| !b.is_ascii_digit())
        .unwrap_or(bytes.len());
    if end != bytes.len() && bytes[end] != b' ' {
        return 0;
    }
    rest[..end].parse::<u64>().map(|v| v as u32).unwrap_or(0)
}

/// SetResultVariables(result, true): ERROR/SQLSTATE/ROW_COUNT from a result.
fn set_result_variables_ok(st: &mut PsqlState, r: &QueryResult, suppressed: bool) {
    let nt = if suppressed {
        String::new()
    } else {
        cmd_tuples(&r.cmd_tag)
    };
    st.vars.insert("ERROR".to_string(), "false".to_string());
    st.vars.insert("SQLSTATE".to_string(), "00000".to_string());
    st.vars.insert(
        "ROW_COUNT".to_string(),
        if nt.is_empty() { "0".to_string() } else { nt },
    );
}

/// Sync pset.encoding / the ENCODING variable from the connection's
/// client_encoding ParameterStatus (SyncVariables / common.c's
/// PQclientEncoding check after each query).
pub fn sync_connection_encoding(st: &mut PsqlState) {
    let enc = st
        .conn
        .as_ref()
        .and_then(|c| c.parameter_status("client_encoding").map(str::to_string))
        .filter(|e| !e.is_empty())
        .or_else(|| (!st.encoding.is_empty()).then(|| st.encoding.clone()))
        .or_else(|| {
            std::env::var("PGCLIENTENCODING")
                .ok()
                .filter(|e| !e.is_empty())
        })
        .unwrap_or_else(|| "SQL_ASCII".to_string());
    st.encoding = enc.clone();
    st.vars.insert("ENCODING".to_string(), enc);
}

/// Remember an error result for \errverbose (pset.last_error_result).
pub fn save_last_error(st: &mut PsqlState, diag: Option<&proto::ErrorFields>, query: Option<&str>) {
    if let Some(d) = diag {
        st.last_error_diag = Some(d.clone());
        st.last_error_query = query.map(|q| q.to_string());
    }
}

/// SetResultVariables(result, false): ERROR/SQLSTATE/ROW_COUNT and the
/// sticky LAST_ERROR_* variables from the error diagnostic.
fn set_result_variables_error(st: &mut PsqlState, diag: Option<&proto::ErrorFields>) {
    let code = diag.map(|d| d.sqlstate.clone()).unwrap_or_default();
    let mesg = diag.map(|d| d.primary.clone()).unwrap_or_default();
    st.vars.insert("ERROR".to_string(), "true".to_string());
    st.vars.insert("SQLSTATE".to_string(), code.clone());
    st.vars.insert("ROW_COUNT".to_string(), "0".to_string());
    st.vars.insert("LAST_ERROR_SQLSTATE".to_string(), code);
    st.vars.insert("LAST_ERROR_MESSAGE".to_string(), mesg);
}

fn set_lastoid(st: &mut PsqlState, tag: &str) {
    st.vars
        .insert("LASTOID".to_string(), oid_value(tag).to_string());
}

fn is_dml_returning(tag: &str) -> bool {
    ["INSERT ", "UPDATE ", "DELETE ", "MERGE "]
        .iter()
        .any(|p| tag.starts_with(p))
}

pub(crate) fn wait_result_reason(status: &std::process::ExitStatus) -> String {
    if let Some(code) = status.code() {
        match code {
            126 => "command not executable".to_string(),
            127 => "command not found".to_string(),
            _ => format!("child process exited with exit code {code}"),
        }
    } else {
        #[cfg(unix)]
        {
            use std::os::unix::process::ExitStatusExt;
            if let Some(sig) = status.signal() {
                return format!("child process was terminated by signal {sig}");
            }
        }
        "child process exited with unrecognized status".to_string()
    }
}

/// Finish one `\copy` input source (close file, wait for PROGRAM and set
/// SHELL_ERROR/SHELL_EXIT_CODE), mirroring do_copy's post-SendQuery cleanup.
fn finish_copy_in(st: &mut PsqlState, src: CopyInSource) -> bool {
    match src {
        CopyInSource::Stdin => true,
        CopyInSource::File { file, .. } => {
            drop(file);
            true
        }
        CopyInSource::Program {
            mut child,
            stdout,
            cmd,
        } => {
            drop(stdout);
            match child.wait() {
                Ok(status) => {
                    commands::record_shell_status(st, Some(status));
                    if status.success() {
                        true
                    } else {
                        eprintln!("{cmd}: {}", wait_result_reason(&status));
                        false
                    }
                }
                Err(e) => {
                    eprintln!(
                        "could not close pipe to external command: {}",
                        input::io_errmsg(&e)
                    );
                    false
                }
            }
        }
    }
}

/// Finish one `\copy` output destination.
fn finish_copy_out(st: &mut PsqlState, dest: CopyOutDest) -> bool {
    match dest {
        CopyOutDest::QueryOut | CopyOutDest::Stdout => true,
        CopyOutDest::File { mut file, path } => {
            if let Err(e) = file.flush() {
                eprintln!("{path}: {}", input::io_errmsg(&e));
                return false;
            }
            true
        }
        CopyOutDest::Program { mut child, cmd } => {
            drop(child.stdin.take());
            match child.wait() {
                Ok(status) => {
                    commands::record_shell_status(st, Some(status));
                    if status.success() {
                        true
                    } else {
                        eprintln!("{cmd}: {}", wait_result_reason(&status));
                        false
                    }
                }
                Err(e) => {
                    eprintln!(
                        "could not close pipe to external command: {}",
                        input::io_errmsg(&e)
                    );
                    false
                }
            }
        }
    }
}

/// Close any \copy streams left after send_query (opened before a query
/// error that prevented COPY_IN/COPY_OUT). Returns false on close failure.
pub fn finalize_copy_streams(st: &mut PsqlState) -> bool {
    let mut ok = true;
    if let Some(src) = st.copy_in.take() {
        if !finish_copy_in(st, src) {
            ok = false;
        }
    }
    if let Some(dest) = st.copy_out.take() {
        if !finish_copy_out(st, dest) {
            ok = false;
        }
    }
    ok
}

/// StoreQueryTuple (common.c): \gset on the last result.
fn store_query_tuple(st: &mut PsqlState, r: &QueryResult, prefix: &str) -> bool {
    if r.rows.is_empty() {
        eprintln!("no rows returned for \\gset");
        return false;
    }
    if r.rows.len() > 1 {
        eprintln!("more than one row returned for \\gset");
        return false;
    }
    let mut ok = true;
    for (i, field) in r.fields.iter().enumerate() {
        let varname = format!("{prefix}{}", field.name);
        if commands::is_special_variable(&varname) {
            eprintln!("attempt to \\gset into specially treated variable \"{varname}\" ignored");
            continue;
        }
        match r.rows[0].get(i).and_then(|c| c.as_ref()) {
            Some(bytes) => {
                let value = String::from_utf8_lossy(bytes).into_owned();
                if !commands::set_variable_checked(&mut st.vars, &varname, Some(value)) {
                    ok = false;
                    break;
                }
            }
            None => {
                if !commands::set_variable_checked(&mut st.vars, &varname, None) {
                    ok = false;
                    break;
                }
            }
        }
    }
    ok
}

/// ExecQueryTuples (common.c): \gexec runs each non-NULL field as a query.
fn exec_query_tuples(st: &mut PsqlState, r: &QueryResult, input: &mut input::InputStack) -> bool {
    let mut ok = true;
    for row in &r.rows {
        for cell in row {
            let Some(bytes) = cell else { continue };
            let query = String::from_utf8_lossy(bytes).into_owned();
            if st.echo_all {
                println!("{query}");
                let _ = std::io::stdout().flush();
            }
            if !send_query(st, &query, input, -1) {
                ok = false;
                if st.var_bool("ON_ERROR_STOP") {
                    return false;
                }
            }
        }
    }
    ok
}

/// DescribeQuery (common.c) for \gdesc: prepare/describe, then run the
/// VALUES query that maps type OIDs/typmods to formatted type names.
fn send_query_gdesc(st: &mut PsqlState, query: &str, input: &mut input::InputStack) -> bool {
    if st.conn.is_none() {
        eprintln!("You are currently not connected to a database.");
        return false;
    }
    if st
        .conn
        .as_ref()
        .map(|c| c.pipeline != PipelineStatus::Off)
        .unwrap_or(false)
    {
        // PQprepare/PQdescribePrepared are synchronous libpq entry points:
        // rejected in pipeline mode. PQerrorMessage accumulates until the
        // queued commands drain.
        let msg = st.conn.as_mut().unwrap().sync_exec_error();
        eprint!("{msg}");
        let _ = std::io::stderr().flush();
        if !st.watch_mode {
            set_result_variables_error(st, None);
        }
        return false;
    }
    let Some(conn) = st.conn.as_mut() else {
        eprintln!("You are currently not connected to a database.");
        return false;
    };
    let fields = match conn.prepare_and_describe(query) {
        Ok(f) => f,
        Err(r) => {
            let msg = match r.diag.as_ref() {
                Some(f) => errmsg::build_message(f, Some(query), true),
                None => format!("{}\n", r.conn_err),
            };
            eprint!("{msg}");
            let _ = std::io::stderr().flush();
            save_last_error(st, r.diag.as_ref(), Some(query));
            if !st.watch_mode {
                set_result_variables_error(st, r.diag.as_ref());
            }
            return false;
        }
    };
    if fields.is_empty() {
        let _ = writeln!(
            st.query_out,
            "The command has no result, or the result has no columns."
        );
        st.query_out.flush_out();
        if !st.watch_mode {
            st.vars.insert("ERROR".to_string(), "false".to_string());
            st.vars.insert("SQLSTATE".to_string(), "00000".to_string());
            st.vars.insert("ROW_COUNT".to_string(), "0".to_string());
        }
        return true;
    }
    let mut sql = String::from(
        "SELECT name AS \"Column\", pg_catalog.format_type(tp, tpm) AS \"Type\"\nFROM (VALUES ",
    );
    for (i, f) in fields.iter().enumerate() {
        if i > 0 {
            sql.push(',');
        }
        // PQescapeLiteral: quote a literal; if it contains backslashes use
        // " E'...'" (leading space guards against identifier adjacency) with
        // both quote and backslash doubled.
        let has_backslash = f.name.contains('\\');
        let mut escaped = String::new();
        if has_backslash {
            escaped.push_str(" E");
        }
        escaped.push('\'');
        for c in f.name.chars() {
            if c == '\'' || c == '\\' {
                escaped.push(c);
            }
            escaped.push(c);
        }
        escaped.push('\'');
        sql.push_str(&format!(
            "({}, '{}'::pg_catalog.oid, {})",
            escaped, f.type_oid, f.typmod
        ));
    }
    sql.push_str(") s(name, tp, tpm)");
    send_query_inner(st, &sql, input, -1, None, false, None)
}

/// Send one SQL statement (simple protocol) and render every result, as
/// psql's SendQuery/SendQueryAndProcessResults does. Returns success.
/// `num_copy_from_stdin`: COPY ... FROM STDIN commands in `query`, or -1.
pub fn send_query(
    st: &mut PsqlState,
    query: &str,
    input: &mut input::InputStack,
    num_copy_from_stdin: i32,
) -> bool {
    let ok = send_query_dispatch(st, query, input, num_copy_from_stdin);
    // sendquery_cleanup: clean up after extended-protocol queries.
    st.clean_extended_state();
    st.last_error = !ok;
    ok
}

fn send_query_dispatch(
    st: &mut PsqlState,
    query: &str,
    input: &mut input::InputStack,
    num_copy_from_stdin: i32,
) -> bool {
    // One-shot \g-family triggers are consumed by this query (sendquery_cleanup).
    let gset_prefix = st.gset_prefix.take();
    let gexec_flag = std::mem::take(&mut st.gexec_flag);
    let gdesc_flag = std::mem::take(&mut st.gdesc_flag);
    let gfname = st.gfname.take();
    if gdesc_flag {
        return send_query_gdesc(st, query, input);
    }
    let mode = st.send_mode;
    let pipeline_mode = matches!(
        mode,
        SendMode::StartPipeline
            | SendMode::EndPipeline
            | SendMode::PipelineSync
            | SendMode::Flush
            | SendMode::FlushRequest
            | SendMode::GetResults
    );
    if st.pipeline_active() || pipeline_mode {
        send_query_pipeline(st, query, input, gset_prefix, gexec_flag, gfname)
    } else {
        send_query_inner(
            st,
            query,
            input,
            num_copy_from_stdin,
            gset_prefix,
            gexec_flag,
            gfname,
        )
    }
}

#[allow(clippy::too_many_arguments)]
fn send_query_inner(
    st: &mut PsqlState,
    query: &str,
    input: &mut input::InputStack,
    num_copy_from_stdin: i32,
    gset_prefix: Option<String>,
    gexec_flag: bool,
    mut gfname: Option<String>,
) -> bool {
    let standard_strings = st
        .conn
        .as_ref()
        .map(|c| {
            c.parameter_status("standard_conforming_strings")
                .map(|v| v == "on")
                .unwrap_or(true)
        })
        .unwrap_or(true);
    // upstream 29921259e83b (18.6): Teach psql to skip in-line COPY ... FROM STDIN data after a failure.
    let mut num_copy_from_stdin = if num_copy_from_stdin < 0 {
        ScanState::count_copy_from_stdin_in_string(query, standard_strings)
    } else {
        num_copy_from_stdin
    };
    let is_watch = st.watch_mode;
    let start = std::time::Instant::now();
    if st.conn.is_none() {
        eprintln!("You are currently not connected to a database.");
        return false;
    }
    let send_mode = st.send_mode;
    let stmt_name = st.stmt_name.clone().unwrap_or_default();
    let bind_params = st.bind_params.clone();
    let send_res = match st.conn.as_mut() {
        Some(conn) => match send_mode {
            SendMode::ExtendedParse => conn.send_prepare(&stmt_name, query),
            SendMode::ExtendedClose => conn.send_close_prepared(&stmt_name),
            SendMode::ExtendedQueryParams => {
                let ps: Vec<Option<&str>> = bind_params.iter().map(|s| Some(s.as_str())).collect();
                conn.send_query_params(query, &ps)
            }
            SendMode::ExtendedQueryPrepared => {
                let ps: Vec<Option<&str>> = bind_params.iter().map(|s| Some(s.as_str())).collect();
                conn.send_query_prepared(&stmt_name, &ps)
            }
            _ => conn.send_query(query),
        },
        None => Ok(()),
    };
    if let Err(e) = send_res {
        eprintln!("{e}");
        st.conn = None;
        return false;
    }
    enum Outcome {
        Ok(usize, bool),
        Err(Option<proto::ErrorFields>),
    }
    let mut ok = true;
    let mut suppress_next_tag = false;
    let mut results: Vec<QueryResult> = Vec::new();
    let mut suppressed_results: Vec<bool> = Vec::new();
    let mut outcomes: Vec<Outcome> = Vec::new();
    loop {
        let res = match st.conn.as_mut() {
            Some(conn) => conn.get_result(),
            None => Ok(None),
        };
        match res {
            Err(e) => {
                // Connection-level failure.
                eprintln!("{e}");
                outcomes.push(Outcome::Err(None));
                let dead = st.conn.as_ref().map(|c| c.is_dead()).unwrap_or(true);
                if dead {
                    st.conn = None;
                    if !st.interactive {
                        st.quit = true;
                        st.exit_code = 2;
                    } else {
                        eprintln!(
                            "The connection to the server was lost. Attempting reset: Failed."
                        );
                    }
                }
                ok = false;
                break;
            }
            Ok(None) => break,
            Ok(Some(r)) => match r.status {
                ExecStatus::TuplesOk
                | ExecStatus::CommandOk
                | ExecStatus::Empty
                | ExecStatus::PipelineSync
                | ExecStatus::PipelineAborted => {
                    let idx = results.len();
                    let suppressed = suppress_next_tag;
                    suppress_next_tag = false;
                    results.push(r);
                    suppressed_results.push(suppressed);
                    outcomes.push(Outcome::Ok(idx, suppressed));
                }
                ExecStatus::Error => {
                    let diag = r.diag.as_ref();
                    let msg = match diag {
                        Some(f) => errmsg::build_message(f, Some(query), true),
                        None => format!("{}\n", r.conn_err),
                    };
                    eprint!("{msg}");
                    let _ = std::io::stderr().flush();
                    outcomes.push(Outcome::Err(r.diag.clone()));
                    ok = false;
                }
                ExecStatus::CopyIn => {
                    // upstream 29921259e83b (18.6): an unrequested COPY_IN
                    // is a broken or malicious server; C exits EXIT_BADCONN.
                    if num_copy_from_stdin <= 0 {
                        eprintln!("unexpected COPY_IN result, aborting connection");
                        let _ = std::io::stderr().flush();
                        std::process::exit(2);
                    }
                    num_copy_from_stdin -= 1;
                    if !handle_copy_in(st, input, true) {
                        ok = false;
                    }
                }
                ExecStatus::CopyOut => {
                    let is_query_stdout = matches!(st.query_out, QueryOutput::Stdout);
                    if let Some(dest) = st.copy_out.take() {
                        let (copy_ok, suppress) = match dest {
                            CopyOutDest::QueryOut => {
                                let r = match st.conn.as_mut() {
                                    Some(conn) => pump_copy_out(conn, Some(&mut st.query_out)),
                                    None => true,
                                };
                                st.copy_out = Some(CopyOutDest::QueryOut);
                                (r, true)
                            }
                            CopyOutDest::Stdout => {
                                let mut so = std::io::stdout();
                                let r = match st.conn.as_mut() {
                                    Some(conn) => pump_copy_out(conn, Some(&mut so)),
                                    None => true,
                                };
                                st.copy_out = Some(CopyOutDest::Stdout);
                                (r, is_query_stdout)
                            }
                            CopyOutDest::File { mut file, path } => {
                                let r = match st.conn.as_mut() {
                                    Some(conn) => pump_copy_out(conn, Some(&mut file)),
                                    None => true,
                                };
                                st.copy_out = Some(CopyOutDest::File { file, path });
                                (r, false)
                            }
                            CopyOutDest::Program { mut child, cmd } => {
                                let r = if let Some(stdin) = child.stdin.as_mut() {
                                    match st.conn.as_mut() {
                                        Some(conn) => pump_copy_out(conn, Some(stdin)),
                                        None => true,
                                    }
                                } else {
                                    match st.conn.as_mut() {
                                        Some(conn) => pump_copy_out(conn, None),
                                        None => true,
                                    }
                                };
                                st.copy_out = Some(CopyOutDest::Program { child, cmd });
                                (r, false)
                            }
                        };
                        if !copy_ok {
                            ok = false;
                        }
                        suppress_next_tag = suppress;
                    } else if let Some(fname) = gfname.as_deref() {
                        // COPY TO STDOUT with \g FILE/|pipe.
                        match open_query_output(Some(fname)) {
                            Ok(mut f) => {
                                let suppress = matches!(&f, QueryOutput::Stdout) && is_query_stdout;
                                let copy_ok = match st.conn.as_mut() {
                                    Some(conn) => pump_copy_out(conn, Some(&mut f)),
                                    None => true,
                                };
                                if !copy_ok {
                                    ok = false;
                                }
                                let status = f.close();
                                if status.is_some() {
                                    commands::record_shell_status(st, status);
                                }
                                suppress_next_tag = suppress;
                            }
                            Err(e) => {
                                // Report the open failure, drain the COPY data,
                                // and keep the status.
                                eprintln!("{e}");
                                let _ = match st.conn.as_mut() {
                                    Some(conn) => pump_copy_out(conn, None),
                                    None => true,
                                };
                                ok = false;
                                suppress_next_tag = false;
                            }
                        }
                        gfname = None;
                    } else {
                        let copy_ok = match st.conn.as_mut() {
                            Some(conn) => pump_copy_out(conn, Some(&mut st.query_out)),
                            None => true,
                        };
                        if !copy_ok {
                            ok = false;
                        }
                        suppress_next_tag = true;
                    }
                }
            },
        }
    }
    // Tuple count of the first result (used by \watch m=MIN).
    st.last_query_rows = results
        .first()
        .map(|r| {
            if r.status == ExecStatus::TuplesOk {
                r.rows.len()
            } else {
                0
            }
        })
        .unwrap_or(0);
    // Process collected results now that we know which one is last.
    let last_idx = results.len().saturating_sub(1);
    let mut gfile: Option<QueryOutput> = None;
    let mut gfile_failed = false;
    for (i, r) in results.iter().enumerate() {
        let last = i == last_idx;
        let suppressed = suppressed_results.get(i).copied().unwrap_or(false);
        match r.status {
            ExecStatus::TuplesOk => {
                if last && gset_prefix.is_some() {
                    if !store_query_tuple(st, r, gset_prefix.as_deref().unwrap_or("")) {
                        ok = false;
                    }
                    if is_dml_returning(&r.cmd_tag) {
                        set_lastoid(st, &r.cmd_tag);
                        if !st.quiet {
                            print_query_status(r, &st.popt, st.quiet, &mut st.query_out);
                        }
                    }
                    continue;
                }
                if last && gexec_flag {
                    if !exec_query_tuples(st, r, input) {
                        ok = false;
                    }
                    if is_dml_returning(&r.cmd_tag) {
                        set_lastoid(st, &r.cmd_tag);
                        if !st.quiet {
                            print_query_status(r, &st.popt, st.quiet, &mut st.query_out);
                        }
                    }
                    continue;
                }
                if let Some(fname) = gfname.as_deref() {
                    if gfile.is_none() && !gfile_failed {
                        match open_query_output(Some(fname)) {
                            Ok(f) => gfile = Some(f),
                            Err(e) => {
                                eprintln!("{e}");
                                gfile_failed = true;
                                ok = false;
                            }
                        }
                    }
                    if let Some(f) = gfile.as_mut() {
                        if print_tuples(r, &st.popt, f).is_err() {
                            ok = false;
                        }
                    }
                } else if print_tuples(r, &st.popt, &mut st.query_out).is_err() {
                    ok = false;
                }
                // psql also prints the command tag after RETURNING
                // result sets (PrintQueryResult, common.c).
                if is_dml_returning(&r.cmd_tag) {
                    set_lastoid(st, &r.cmd_tag);
                    if !st.quiet {
                        print_query_status(r, &st.popt, st.quiet, &mut st.query_out);
                    }
                }
            }
            ExecStatus::CommandOk => {
                let show_tag = r.force_status || !r.cmd_tag.is_empty();
                if !suppressed && show_tag {
                    set_lastoid(st, &r.cmd_tag);
                }
                // PrintQueryStatus prints the command tag even under
                // tuples_only (including the empty Parse/Close result tag).
                if !st.quiet && show_tag && !suppressed {
                    print_query_status(r, &st.popt, st.quiet, &mut st.query_out);
                }
            }
            ExecStatus::Empty => {}
            _ => {}
        }
    }
    if let Some(mut f) = gfile {
        let status = f.close();
        if status.is_some() {
            commands::record_shell_status(st, status);
        }
    }
    // Result variables reflect the last result/error of this query; the
    // LAST_ERROR_* values are sticky across later successful queries.
    // \errverbose's saved error result is updated for backdoor/watch queries
    // too (ClearOrSaveResult applies to all results).
    for o in &outcomes {
        match o {
            Outcome::Ok(idx, suppressed) => {
                if !is_watch {
                    set_result_variables_ok(st, &results[*idx], *suppressed)
                }
            }
            Outcome::Err(diag) => {
                save_last_error(st, diag.as_ref(), Some(query));
                if !is_watch {
                    set_result_variables_error(st, diag.as_ref());
                }
            }
        }
    }
    // upstream 29921259e83b (18.6): eat the in-line data of COPY FROM STDIN
    // command(s) that failed before COPY_IN (text assumed); not from a tty.
    let discard_from_tty = input.current_is_stdin() && st.stdin_is_tty;
    while num_copy_from_stdin > 0 {
        if st.copy_in.is_none() && !discard_from_tty {
            handle_copy_in(st, input, false);
        }
        num_copy_from_stdin -= 1;
    }
    if st.timing {
        print_timing(start.elapsed().as_secs_f64() * 1000.0);
    }
    match st.conn.as_mut() {
        Some(conn) => print_notifications(conn, &mut st.query_out),
        None => {}
    }
    // Track effects of SET CLIENT_ENCODING (common.c after each query).
    sync_connection_encoding(st);
    st.last_error = !ok;
    ok
}

// ------------------------------------------------- extended/pipeline mode

fn set_pipeline_variables(st: &mut PsqlState) {
    st.vars.insert(
        "PIPELINE_SYNC_COUNT".to_string(),
        st.piped_syncs.to_string(),
    );
    st.vars.insert(
        "PIPELINE_COMMAND_COUNT".to_string(),
        st.piped_commands.to_string(),
    );
    st.vars.insert(
        "PIPELINE_RESULT_COUNT".to_string(),
        st.available_results.to_string(),
    );
}

fn handle_conn_failure(st: &mut PsqlState, e: &str) {
    eprintln!("{e}");
    let _ = std::io::stderr().flush();
    let dead = st.conn.as_ref().map(|c| c.is_dead()).unwrap_or(true);
    if dead {
        st.conn = None;
        if !st.interactive {
            st.quit = true;
            st.exit_code = 2;
        } else {
            eprintln!("The connection to the server was lost. Attempting reset: Failed.");
        }
    }
}

fn pipeline_get_or_fail(st: &mut PsqlState) -> Result<Option<QueryResult>, ()> {
    let res = match st.conn.as_mut() {
        Some(conn) => conn.pipeline_get_result(),
        None => Ok(None),
    };
    match res {
        Ok(v) => Ok(v),
        Err(e) => {
            handle_conn_failure(st, &e);
            Err(())
        }
    }
}

/// discardAbortedPipelineResults (common.c): drain an aborted pipeline until
/// the next sync point (or until the known result budget is used up).
fn discard_aborted_pipeline_results(st: &mut PsqlState) -> Result<Option<QueryResult>, ()> {
    loop {
        let res = pipeline_get_or_fail(st)?;
        let status = res.as_ref().map(|r| r.status);
        if status == Some(ExecStatus::PipelineSync) {
            return Ok(res);
        }
        if let Some(r) = res.as_ref() {
            if r.status == ExecStatus::Error {
                // Fatal server error: consume the end-of-query NULL and let
                // the caller's error path handle it.
                let _ = pipeline_get_or_fail(st)?;
                return Ok(res);
            }
        } else {
            let up = st.conn.as_ref().map(|c| !c.is_dead()).unwrap_or(false);
            if !up {
                return Ok(None);
            }
            if st.available_results > 0 {
                st.available_results -= 1;
            }
            if st.requested_results > 0 {
                st.requested_results -= 1;
            }
        }
        if st.requested_results == 0 {
            return Ok(res);
        }
        if st.available_results == 0 && st.piped_syncs == 0 {
            return Ok(res);
        }
    }
}

fn print_pipeline_result(st: &mut PsqlState, r: &QueryResult) -> bool {
    match r.status {
        ExecStatus::TuplesOk => {
            if print_tuples(r, &st.popt, &mut st.query_out).is_err() {
                return false;
            }
            if is_dml_returning(&r.cmd_tag) {
                set_lastoid(st, &r.cmd_tag);
                if !st.quiet {
                    print_query_status(r, &st.popt, st.quiet, &mut st.query_out);
                }
            }
            true
        }
        ExecStatus::CommandOk => {
            let show_tag = r.force_status || !r.cmd_tag.is_empty();
            if show_tag {
                set_lastoid(st, &r.cmd_tag);
            }
            if !st.quiet && show_tag {
                print_query_status(r, &st.popt, st.quiet, &mut st.query_out);
            }
            true
        }
        ExecStatus::Empty | ExecStatus::PipelineSync => true,
        _ => false,
    }
}

/// ExecQueryAndProcessResults (common.c) specialized for psql's extended
/// query / pipeline meta-commands.
fn send_query_pipeline(
    st: &mut PsqlState,
    query: &str,
    _input: &mut input::InputStack,
    _gset_prefix: Option<String>,
    _gexec_flag: bool,
    _gfname: Option<String>,
) -> bool {
    let start = std::time::Instant::now();
    let ok = send_query_pipeline_body(st, query);
    if st.timing {
        print_timing(start.elapsed().as_secs_f64() * 1000.0);
    }
    if st.conn.is_some() {
        print_notifications(st.conn.as_mut().unwrap(), &mut st.query_out);
    }
    ok
}

fn send_query_pipeline_body(st: &mut PsqlState, query: &str) -> bool {
    let is_watch = st.watch_mode;
    let mode = st.send_mode;
    let stmt_name = st.stmt_name.clone().unwrap_or_default();
    let bind_params = st.bind_params.clone();
    let mut success = true;
    let mut end_pipeline = false;
    let mut send_err: Option<String> = None;

    if st.conn.is_none() {
        eprintln!("You are currently not connected to a database.");
        return false;
    }
    match mode {
        SendMode::Query => {
            let ps: Vec<Option<&str>> = Vec::new();
            let r = st.conn.as_mut().unwrap().send_query_params(query, &ps);
            match r {
                Ok(()) => st.piped_commands += 1,
                Err(e) => send_err = Some(e),
            }
        }
        SendMode::ExtendedClose => {
            let r = st.conn.as_mut().unwrap().send_close_prepared(&stmt_name);
            match r {
                Ok(()) => {
                    if st.conn.as_ref().unwrap().pipeline != PipelineStatus::Off {
                        st.piped_commands += 1;
                    }
                }
                Err(e) => send_err = Some(e),
            }
        }
        SendMode::ExtendedParse => {
            let r = st.conn.as_mut().unwrap().send_prepare(&stmt_name, query);
            match r {
                Ok(()) => {
                    if st.conn.as_ref().unwrap().pipeline != PipelineStatus::Off {
                        st.piped_commands += 1;
                    }
                }
                Err(e) => send_err = Some(e),
            }
        }
        SendMode::ExtendedQueryParams => {
            let ps: Vec<Option<&str>> = bind_params.iter().map(|s| Some(s.as_str())).collect();
            let r = st.conn.as_mut().unwrap().send_query_params(query, &ps);
            match r {
                Ok(()) => {
                    if st.conn.as_ref().unwrap().pipeline != PipelineStatus::Off {
                        st.piped_commands += 1;
                    }
                }
                Err(e) => send_err = Some(e),
            }
        }
        SendMode::ExtendedQueryPrepared => {
            let ps: Vec<Option<&str>> = bind_params.iter().map(|s| Some(s.as_str())).collect();
            let r = st
                .conn
                .as_mut()
                .unwrap()
                .send_query_prepared(&stmt_name, &ps);
            match r {
                Ok(()) => {
                    if st.conn.as_ref().unwrap().pipeline != PipelineStatus::Off {
                        st.piped_commands += 1;
                    }
                }
                Err(e) => send_err = Some(e),
            }
        }
        SendMode::StartPipeline => {
            if let Err(e) = st.conn.as_mut().unwrap().enter_pipeline() {
                send_err = Some(e);
            }
        }
        SendMode::EndPipeline => {
            let r = st.conn.as_mut().unwrap().send_pipeline_sync();
            match r {
                Ok(()) => {
                    if st.conn.as_ref().unwrap().pipeline != PipelineStatus::Off {
                        end_pipeline = true;
                        st.piped_syncs += 1;
                        st.available_results += st.piped_commands;
                        st.piped_commands = 0;
                        st.requested_results = st.available_results + st.piped_syncs;
                    }
                }
                Err(e) => send_err = Some(e),
            }
        }
        SendMode::PipelineSync => {
            let r = st.conn.as_mut().unwrap().send_pipeline_sync();
            match r {
                Ok(()) => {
                    if st.conn.as_ref().unwrap().pipeline != PipelineStatus::Off {
                        st.piped_syncs += 1;
                        st.available_results += st.piped_commands;
                        st.piped_commands = 0;
                    }
                }
                Err(e) => send_err = Some(e),
            }
        }
        SendMode::Flush => {
            // ExecQueryAndProcessResults does `success = PQflush(...)`, and
            // PQflush returns 0 on success; psql's bool therefore becomes
            // false and takes the error path (which prints the accumulated
            // connection error, if any).
            if let Err(e) = st.conn.as_mut().unwrap().flush_wire() {
                send_err = Some(e);
            } else {
                success = false;
            }
        }
        SendMode::FlushRequest => {
            let r = st.conn.as_mut().unwrap().send_flush_request();
            match r {
                Ok(()) => {
                    if st.conn.as_ref().unwrap().pipeline != PipelineStatus::Off {
                        st.available_results += st.piped_commands;
                        st.piped_commands = 0;
                    }
                }
                Err(e) => send_err = Some(e),
            }
        }
        SendMode::GetResults => {
            if st.available_results == 0 && st.piped_syncs == 0 {
                eprintln!("No pending results to get");
                let _ = std::io::stderr().flush();
                success = false;
                st.requested_results = 0;
            } else {
                success = true;
                let total = st.available_results + st.piped_syncs;
                if st.requested_results == 0 || st.requested_results > total {
                    st.requested_results = total;
                }
            }
        }
    }

    if let Some(e) = send_err {
        if !e.is_empty() {
            eprintln!("{e}");
            let _ = std::io::stderr().flush();
        }
        let dead = st.conn.as_ref().map(|c| c.is_dead()).unwrap_or(true);
        if dead {
            st.conn = None;
            if !st.interactive {
                st.quit = true;
                st.exit_code = 2;
            } else {
                eprintln!("The connection to the server was lost. Attempting reset: Failed.");
            }
        }
        set_pipeline_variables(st);
        return false;
    }
    if !success {
        let errmsg = st
            .conn
            .as_ref()
            .map(|c| c.error_message().to_string())
            .unwrap_or_default();
        if !errmsg.is_empty() {
            eprint!("{errmsg}");
            let _ = std::io::stderr().flush();
        }
        let dead = st.conn.as_ref().map(|c| c.is_dead()).unwrap_or(true);
        if dead {
            st.conn = None;
        }
        set_pipeline_variables(st);
        return false;
    }
    if st.requested_results == 0 && !end_pipeline {
        set_pipeline_variables(st);
        return true;
    }

    let mut result = match pipeline_get_or_fail(st) {
        Ok(v) => v,
        Err(()) => {
            set_pipeline_variables(st);
            return false;
        }
    };
    loop {
        let Some(res) = result else { break };
        let status = res.status;
        let acceptable = matches!(
            status,
            ExecStatus::TuplesOk
                | ExecStatus::CommandOk
                | ExecStatus::Empty
                | ExecStatus::CopyIn
                | ExecStatus::CopyOut
                | ExecStatus::PipelineSync
        );
        if !acceptable {
            // AcceptResult(result, false) + the Exec loop's error printing.
            if status == ExecStatus::Error {
                let msg = match res.diag.as_ref() {
                    Some(f) => errmsg::build_message(f, Some(query), true),
                    None => {
                        if res.conn_err.is_empty() {
                            String::new()
                        } else {
                            format!("{}\n", res.conn_err)
                        }
                    }
                };
                if !msg.is_empty() {
                    eprint!("{msg}");
                    let _ = std::io::stderr().flush();
                }
            }
            save_last_error(st, res.diag.as_ref(), Some(query));
            if !is_watch {
                set_result_variables_error(st, res.diag.as_ref());
            }
            success = false;
            if status == ExecStatus::PipelineAborted {
                eprintln!("Pipeline aborted, command did not run");
            }
            let pipe_on = st
                .conn
                .as_ref()
                .map(|c| c.pipeline != PipelineStatus::Off)
                .unwrap_or(false);
            let next = if (end_pipeline || st.requested_results > 0) && pipe_on {
                discard_aborted_pipeline_results(st)
            } else {
                pipeline_get_or_fail(st)
            };
            match next {
                Ok(v) => {
                    result = v;
                    continue;
                }
                Err(()) => {
                    set_pipeline_variables(st);
                    return false;
                }
            }
        }
        match status {
            ExecStatus::CopyIn | ExecStatus::CopyOut => {
                eprintln!("COPY in a pipeline is not supported, aborting connection");
                let _ = std::io::stderr().flush();
                std::process::exit(2);
            }
            ExecStatus::PipelineSync => {
                if st.piped_syncs > 0 {
                    st.piped_syncs -= 1;
                }
                if st.requested_results > 0 {
                    st.requested_results -= 1;
                }
                success = true;
                if end_pipeline && st.piped_syncs == 0 {
                    if let Some(c) = st.conn.as_mut() {
                        c.exit_pipeline();
                    }
                }
            }
            _ => {
                let pipe_on = st
                    .conn
                    .as_ref()
                    .map(|c| c.pipeline != PipelineStatus::Off)
                    .unwrap_or(false);
                if pipe_on {
                    if st.available_results > 0 {
                        st.available_results -= 1;
                    }
                    if st.requested_results > 0 {
                        st.requested_results -= 1;
                    }
                }
            }
        }
        let pipe_on = st
            .conn
            .as_ref()
            .map(|c| c.pipeline != PipelineStatus::Off)
            .unwrap_or(false);
        let mut next_result: Option<QueryResult> = None;
        if pipe_on {
            if status != ExecStatus::PipelineSync {
                // Consume the NULL that terminates the current pipeline query.
                match pipeline_get_or_fail(st) {
                    Ok(_) => {}
                    Err(()) => {
                        set_pipeline_variables(st);
                        return false;
                    }
                }
            }
            if st.requested_results > 0 {
                match pipeline_get_or_fail(st) {
                    Ok(v) => next_result = v,
                    Err(()) => {
                        set_pipeline_variables(st);
                        return false;
                    }
                }
            }
        }
        let last = next_result.is_none();
        if status != ExecStatus::PipelineSync && !print_pipeline_result(st, &res) {
            success = false;
        }
        if last && !is_watch {
            if success {
                set_result_variables_ok(st, &res, false);
            } else {
                save_last_error(st, res.diag.as_ref(), Some(query));
                set_result_variables_error(st, res.diag.as_ref());
            }
        }
        result = next_result;
    }

    if end_pipeline {
        while st.piped_syncs > 0 {
            match pipeline_get_or_fail(st) {
                Ok(Some(r)) => {
                    if r.status == ExecStatus::PipelineSync {
                        st.piped_syncs -= 1;
                    }
                }
                Ok(None) => {
                    let up = st.conn.as_ref().map(|c| !c.is_dead()).unwrap_or(false);
                    if !up {
                        break;
                    }
                }
                Err(()) => {
                    set_pipeline_variables(st);
                    return false;
                }
            }
        }
        st.piped_syncs = 0;
        st.piped_commands = 0;
        st.available_results = 0;
        st.requested_results = 0;
        if let Some(c) = st.conn.as_mut() {
            if c.pipeline != PipelineStatus::Off {
                c.exit_pipeline();
            }
        }
    }
    set_pipeline_variables(st);
    success
}

/// Pump COPY OUT data from the server to `out` (None = drain/discard).
fn pump_copy_out(conn: &mut Conn, mut out: Option<&mut dyn Write>) -> bool {
    let mut ok = true;
    let mut reported = false;
    loop {
        match conn.copy_get_data() {
            Ok(proto::CopyMsg::Data(d)) => {
                if let Some(w) = out.as_deref_mut() {
                    if let Err(e) = w.write_all(&d) {
                        if !reported {
                            eprintln!("could not write COPY data: {}", input::io_errmsg(&e));
                            reported = true;
                        }
                        ok = false;
                    }
                }
            }
            Ok(proto::CopyMsg::Done) => {
                if let Some(w) = out.as_deref_mut() {
                    if let Err(e) = w.flush() {
                        if !reported {
                            eprintln!("could not write COPY data: {}", input::io_errmsg(&e));
                        }
                        ok = false;
                    }
                }
                break;
            }
            Ok(proto::CopyMsg::Error(f)) => {
                let msg = errmsg::build_message(&f, None, true);
                eprint!("{msg}");
                let _ = std::io::stderr().flush();
                ok = false;
                break;
            }
            Err(e) => {
                eprintln!("{e}");
                ok = false;
                break;
            }
        }
    }
    ok
}

/// handleCopyIn: data from pset.copyStream (a `\copy` file/PROGRAM/pstdin)
/// or, when none is set, lines of the current input source up to "\." or
/// its EOF go to the server; with `active` false inline data is read and
/// discarded (upstream 29921259e83b, 18.6: the COPY failed before COPY_IN).
fn handle_copy_in(st: &mut PsqlState, input: &mut input::InputStack, active: bool) -> bool {
    if !active && st.copy_in.is_some() {
        // Non-inline \copy stream: do_copy closes it after SendQuery rather
        // than consuming more of the command source.
        return true;
    }
    if active {
        if let Some(mut src) = st.copy_in.take() {
            let mut buf = [0u8; 8192];
            let mut xfer_ok = true;
            loop {
                let n = match &mut src {
                    CopyInSource::Stdin => input.read_stdin_raw(&mut buf),
                    CopyInSource::File { file, .. } => file.read(&mut buf),
                    CopyInSource::Program { stdout, .. } => stdout.read(&mut buf),
                };
                match n {
                    Ok(0) => break,
                    Ok(k) => {
                        if let Some(c) = st.conn.as_mut() {
                            if let Err(e) = c.copy_put_data(&buf[..k]) {
                                eprintln!("{e}");
                                xfer_ok = false;
                                break;
                            }
                        }
                    }
                    Err(_) => {
                        xfer_ok = false;
                        break;
                    }
                }
            }
            if let Some(c) = st.conn.as_mut() {
                if xfer_ok {
                    let _ = c.copy_put_done();
                } else {
                    let _ = c.copy_put_fail("aborted because of read failure");
                }
            }
            // Kept until do_copy closes it after SendQuery returns (matches C).
            st.copy_in = Some(src);
            return xfer_ok;
        }
    }
    let mut xfer_ok = true;
    loop {
        match input.read_line_current() {
            None => {
                if active {
                    if let Some(c) = st.conn.as_mut() {
                        let _ = c.copy_put_done();
                    }
                }
                break;
            }
            Some(line) => {
                if line == "\\." {
                    if active {
                        if let Some(c) = st.conn.as_mut() {
                            let _ = c.copy_put_done();
                        }
                    }
                    break;
                }
                if active {
                    let mut data = line.into_bytes();
                    data.push(b'\n');
                    if let Some(c) = st.conn.as_mut() {
                        if let Err(e) = c.copy_put_data(&data) {
                            eprintln!("{e}");
                            xfer_ok = false;
                            break;
                        }
                    }
                }
            }
        }
    }
    if active && !xfer_ok {
        if let Some(c) = st.conn.as_mut() {
            let _ = c.copy_put_fail("trying to exit copy mode");
        }
    }
    xfer_ok
}

// ------------------------------------------------------------------ prompts

fn prompt(st: &PsqlState, scan: &ScanState, first: bool) -> String {
    let db = st.cparams.dbname.clone();
    let txn = match st.conn.as_ref().map(|c| c.txn_status).unwrap_or(b'I') {
        b'T' => "*",
        b'E' => "!",
        _ => "",
    };
    let superuser = st
        .conn
        .as_ref()
        .and_then(|c| c.parameter_status("is_superuser"))
        .map(|v| v == "on")
        .unwrap_or(false);
    let mark = if superuser { "#" } else { ">" };
    if first {
        format!("{db}={txn}{mark} ")
    } else {
        format!("{db}{}{txn}{mark} ", scan.prompt2_char())
    }
}

// --------------------------------------------------------------------- main

const DEFAULT_PGSOCKET_DIR: &str = match option_env!("PGRUST_DEFAULT_PGSOCKET_DIR") {
    Some(d) => d,
    None => "/tmp",
};

fn main() {
    // C psql runs with SIGPIPE at its default: writing to a closed stdout pipe
    // (`psql -f script.sql | head -1`) kills the process, so the rest of the
    // script never executes. It ignores SIGPIPE only while writing to a pipe it
    // opened itself (\o |cmd and the pager: disable_sigpipe_trap in
    // fe_utils/print.c, common.c setQFout); this port has neither yet. Rust's
    // runtime sets SIGPIPE to SIG_IGN before main, which made the port get
    // EPIPE, keep running the script, then panic in println!. Restore the
    // default before anything is written.
    #[cfg(unix)]
    // SAFETY: single-threaded at this point; SIG_DFL is a valid disposition.
    unsafe {
        libc::signal(libc::SIGPIPE, libc::SIG_DFL);
    }
    let mut args = std::env::args();
    let progname = pg_path::get_progname(&args.next().unwrap_or_default()).to_string();
    // Explicit CLI values are merged after any conninfo/URI operand; unset
    // fields then fall through to environment defaults in conninfo.rs.
    let mut cli_host: Option<String> = None;
    let mut cli_port: Option<String> = None;
    let mut cli_user: Option<String> = None;
    let mut cli_dbname: Option<String> = None;
    let mut commands: Vec<String> = Vec::new();
    let mut files: Vec<String> = Vec::new();
    let mut quiet = false;
    let mut echo_all = false;
    let mut set_vars: Vec<(String, String)> = Vec::new();
    let mut popt = PrintOptions::default();
    let mut password_prompt = false;
    let mut fd_transport: Option<(i32, i32)> = None;
    let mut positional: Vec<String> = Vec::new();
    let mut cli_output: Option<QueryOutput> = None;

    // startup.c:536 getopt_long: bundled short options, attached or next-word arguments, `--`.
    let argv: Vec<String> = args.collect();
    let parsed = args::getopt_long(&argv).unwrap_or_else(|m| {
        eprintln!("psql: {m}");
        eprintln!("psql: hint: Try \"psql --help\" for more information.");
        std::process::exit(1);
    });
    for tok in parsed {
        let (a, mut val) = match tok {
            args::Arg::Operand(p) => {
                positional.push(p);
                continue;
            }
            args::Arg::Opt(name, val) => (name, val),
        };
        // getopt_long hands every argument-taking option its argument.
        let mut need = || val.take().unwrap_or_default();
        match a.as_str() {
            "-h" | "--host" => cli_host = Some(need()),
            "-p" | "--port" => cli_port = Some(need()),
            "-U" | "--username" => cli_user = Some(need()),
            "-d" | "--dbname" => cli_dbname = Some(need()),
            "-c" | "--command" => commands.push(need()),
            "-f" | "--file" => files.push(need()),
            "-X" | "--no-psqlrc" => {}
            "-q" | "--quiet" => quiet = true,
            "-a" | "--echo-all" => echo_all = true,
            "-E" | "--echo-hidden" => set_vars.push(("ECHO_HIDDEN".to_string(), "on".to_string())),
            "-t" | "--tuples-only" => popt.tuples_only = true,
            "-A" | "--no-align" => popt.format = print::FORMAT_UNALIGNED,
            "-x" | "--expanded" => popt.expanded = 1,
            "--csv" => popt.format = print::FORMAT_CSV,
            "-H" | "--html" => popt.format = print::FORMAT_HTML,
            "-T" | "--table-attr" => popt.tableattr = Some(need()),
            "-F" | "--field-separator" => {
                popt.fieldsep = need();
                popt.fieldsep_zero = false;
            }
            "-R" | "--record-separator" => {
                popt.recordsep = need();
                popt.recordsep_zero = false;
            }
            "-z" | "--field-separator-zero" => {
                popt.fieldsep.clear();
                popt.fieldsep_zero = true;
            }
            "-0" | "--record-separator-zero" => {
                popt.recordsep.clear();
                popt.recordsep_zero = true;
            }
            "-P" | "--pset" => {
                let arg = need();
                if !commands::do_pset_cli(&mut popt, &arg) {
                    std::process::exit(1);
                }
            }
            "-o" | "--output" => {
                // startup.c setQFout(): opens during argv parsing (before
                // connecting); failure is "psql: error: <file>: <strerror>".
                let arg = need();
                match open_query_output(Some(&arg)) {
                    Ok(new_out) => {
                        if let Some(mut old) = cli_output.replace(new_out) {
                            old.close();
                        }
                    }
                    Err(e) => {
                        eprintln!("psql: error: {e}");
                        std::process::exit(1);
                    }
                }
            }
            "-w" | "--no-password" => {
                // C sets getPassword = TRI_NO; this port never prompts.
                password_prompt = false;
            }
            "-W" | "--password" => {
                // C sets getPassword = TRI_YES and prompts before connecting;
                // evaluated after all options so a later -w can override it.
                password_prompt = true;
            }
            "-v" | "--set" | "--variable" => {
                let kv = need();
                match kv.split_once('=') {
                    Some((k, v)) => set_vars.push((k.to_string(), v.to_string())),
                    None => set_vars.push((kv, String::new())),
                }
            }
            "--fd-wire" => {
                // Raw-fd/pipe transport: "R,W" fd numbers. Default 4,5 —
                // NOT 3: in the wasm host (tools/wasm-web/pgrust-wasi.js)
                // fd 3 is the WASI "/" preopen directory.
                let v = need();
                let (r, w) = v.split_once(',').unwrap_or(("4", "5"));
                fd_transport = Some((r.parse().unwrap_or(4), w.parse().unwrap_or(5)));
            }
            "--version" | "-V" => {
                println!("psql (PostgreSQL) {PSQL_VERSION} (pgrust)");
                return;
            }
            "--help" | "-?" => {
                println!(
                    "psql is the PostgreSQL interactive terminal (pgrust port).\n\n\
Usage:\n  psql [OPTION]... [DBNAME [USERNAME]]\n\n\
Run \\? inside psql for meta-command help.\n\n\
Output format options:\n\
  -A, --no-align           unaligned table output mode\n\
  -H, --html               HTML table output mode\n\
      --csv                CSV (Comma-Separated Values) table output mode\n\
  -F, --field-separator=STRING\n\
                           field separator for unaligned output (default: \"|\")\n\
  -o, --output=FILENAME    send query results to file (or |pipe)\n\
  -P, --pset=VAR[=ARG]     set printing option VAR to ARG (see \\pset command)\n\
  -R, --record-separator=STRING\n\
                           record separator for unaligned output (default: newline)\n\
  -t, --tuples-only        print rows only\n\
  -T, --table-attr=TEXT    set HTML table tag attributes\n\
  -x, --expanded           turn on expanded table output\n\
  -z, --field-separator-zero\n\
                           set field separator for unaligned output to zero byte\n\
  -0, --record-separator-zero\n\
                           set record separator for unaligned output to zero byte\n\n\
Connection options:\n\
  -h, --host=HOSTNAME      database server host or socket directory\n\
  -p, --port=PORT          database server port\n\
  -U, --username=USERNAME  database user name\n\
  -w, --no-password        never prompt for password\n\
  -W, --password           force password prompt (unsupported; use PGPASSWORD)\n\n\
\\pset supported options: border (0-2), columns, csv_fieldsep, expanded\n\
(on|off|auto), fieldsep, fieldsep_zero, footer, format (aligned|asciidoc|csv|html|\n\
latex|latex-longtable|troff-ms|unaligned|wrapped), linestyle (ascii|old-ascii|unicode),\n\
null, numericlocale, pager, pager_min_lines, recordsep, recordsep_zero, tableattr,\n\
title, tuples_only, unicode_*_linestyle, xheader_width (full|column|page|N)."
                );
                return;
            }
            _ => {
                eprintln!("psql: error: unrecognized option \"{a}\"");
                std::process::exit(1);
            }
        }
    }
    if let Some(p) = positional.first() {
        if cli_dbname.is_none() {
            cli_dbname = Some(p.clone());
        }
    }
    if let Some(p) = positional.get(1) {
        cli_user = Some(p.clone());
    }

    if password_prompt {
        eprintln!(
            "psql: error: -W/--password prompting is not supported by this psql port (set PGPASSWORD instead)"
        );
        std::process::exit(1);
    }

    // wasm32-wasip1 has no sockets: default to the raw-fd transport on
    // fd 4 (read from server) / fd 5 (write to server); the host
    // cross-connects these to the server instance's stdout/stdin.
    #[cfg(target_family = "wasm")]
    let fd_transport = Some(fd_transport.unwrap_or((4, 5)));

    let mut explicit: Vec<(String, String)> = Vec::new();
    if let Some(db) = cli_dbname.as_deref() {
        if conninfo::is_conninfo_string(db) {
            match conninfo::parse_conninfo(db) {
                Ok(opts) => explicit = opts,
                Err(e) => {
                    eprintln!("psql: error: {e}");
                    std::process::exit(2);
                }
            }
        } else {
            explicit.push(("dbname".to_string(), db.to_string()));
        }
    }
    let has_opt = |opts: &[(String, String)], key: &str| conninfo::opt(opts, key).is_some();
    if let Some(h) = cli_host {
        if !has_opt(&explicit, "host") {
            explicit.push(("host".to_string(), h));
        }
    }
    if let Some(p) = cli_port {
        if !has_opt(&explicit, "port") {
            explicit.push(("port".to_string(), p));
        }
    }
    if let Some(u) = cli_user {
        if !has_opt(&explicit, "user") {
            explicit.push(("user".to_string(), u));
        }
    }
    let cparams = match resolve_params(explicit, progname) {
        Ok(p) => p,
        Err(e) => {
            eprintln!("psql: error: {e}");
            std::process::exit(2);
        }
    };

    // PSQL_INTERACTIVE overrides isatty where the host's fd report is absent
    // or wrong (wasm hosts report stdin as a character device even when the
    // input is a piped script): "1" forces interactive (prompts, banner),
    // "0" forces script mode; unset defers to isatty.
    let tty = match std::env::var("PSQL_INTERACTIVE").as_deref() {
        Ok("1") => true,
        Ok("0") => false,
        _ => std::io::stdin().is_terminal(),
    };
    let interactive = commands.is_empty() && files.is_empty() && tty;

    let mut st = PsqlState {
        conn: None,
        cparams,
        vars: HashMap::new(),
        popt,
        query_out: cli_output.unwrap_or(QueryOutput::Stdout),
        copy_in: None,
        copy_out: None,
        watch_mode: false,
        last_query_rows: 0,
        gset_prefix: None,
        gexec_flag: false,
        gdesc_flag: false,
        gfname: None,
        send_mode: SendMode::Query,
        stmt_name: None,
        bind_params: Vec::new(),
        requested_results: 0,
        piped_commands: 0,
        piped_syncs: 0,
        available_results: 0,
        cond_stack: Vec::new(),
        timing: false,
        quiet,
        echo_all,
        interactive,
        stdin_is_tty: tty,
        last_error: false,
        encoding: String::new(),
        last_error_diag: None,
        last_error_query: None,
        restricted_key: None,
        fd_transport,
        quit: false,
        exit_code: 0,
    };
    // startup.c initializes the last-error and WATCH_INTERVAL variables
    // before -v options (WATCH_INTERVAL's substitute hook defaults to "2").
    st.vars
        .insert("LAST_ERROR_MESSAGE".to_string(), String::new());
    st.vars
        .insert("LAST_ERROR_SQLSTATE".to_string(), "00000".to_string());
    st.vars
        .insert("WATCH_INTERVAL".to_string(), "2".to_string());
    st.vars
        .insert("PIPELINE_SYNC_COUNT".to_string(), "0".to_string());
    st.vars
        .insert("PIPELINE_COMMAND_COUNT".to_string(), "0".to_string());
    st.vars
        .insert("PIPELINE_RESULT_COUNT".to_string(), "0".to_string());
    for (k, v) in set_vars {
        st.vars.insert(k, v);
    }

    match do_connect(&st, &st.cparams) {
        Ok(c) => {
            st.conn = Some(c);
            sync_connection_encoding(&mut st);
        }
        Err(e) => {
            eprintln!("psql: error: {e}");
            std::process::exit(2);
        }
    }

    if st.interactive && !st.quiet {
        let sv = st
            .conn
            .as_ref()
            .and_then(|c| c.parameter_status("server_version"))
            .unwrap_or("");
        if server_major(sv) == client_major() {
            println!("psql ({PSQL_VERSION})");
        } else {
            println!("psql ({PSQL_VERSION}, server {sv})");
        }
        println!("Type \"help\" for help.");
        println!();
    }

    // -c commands: each is sent as ONE simple query (psql -c semantics).
    if !commands.is_empty() {
        let mut input = input::InputStack::empty();
        let mut rc = 0;
        for c in &commands {
            if st.echo_all {
                println!("{c}");
                let _ = std::io::stdout().flush();
            }
            if let Some(rest) = c.trim_start().strip_prefix('\\') {
                let mut scan = ScanState::new();
                commands::exec_meta(&mut st, rest, &mut input, &mut scan);
            } else if !send_query(&mut st, c, &mut input, -1) {
                rc = 1;
            }
            if st.quit {
                break;
            }
        }
        let _ = st.query_out.close();
        if let Some(mut c) = st.conn.take() {
            c.terminate();
        }
        std::process::exit(if st.exit_code != 0 { st.exit_code } else { rc });
    }

    // -f files then stdin.
    let mut input = if files.is_empty() {
        input::InputStack::stdin()
    } else {
        match input::InputStack::files(&files) {
            Ok(i) => i,
            Err(e) => {
                eprintln!("psql: error: {e}");
                std::process::exit(1);
            }
        }
    };

    main_loop(&mut st, &mut input);
    let _ = st.query_out.close();

    if let Some(mut c) = st.conn.take() {
        c.terminate();
    }
    std::process::exit(st.exit_code);
}

fn server_major(v: &str) -> i32 {
    v.split(|c: char| !c.is_ascii_digit())
        .next()
        .and_then(|s| s.parse().ok())
        .unwrap_or(0)
}

fn client_major() -> i32 {
    PSQL_VERSION
        .split('.')
        .next()
        .and_then(|s| s.parse().ok())
        .unwrap_or(0)
}

fn main_loop(st: &mut PsqlState, input: &mut input::InputStack) {
    let mut scan = ScanState::new();
    loop {
        if st.quit {
            break;
        }
        // Track standard_conforming_strings from the server.
        if let Some(c) = st.conn.as_ref() {
            scan.standard_strings = c
                .parameter_status("standard_conforming_strings")
                .map(|v| v == "on")
                .unwrap_or(true);
        }
        let line = if st.interactive {
            let p = prompt(st, &scan, scan.buffer_empty() && scan.buf.is_empty());
            input.read_line_interactive(&p)
        } else {
            input.read_line_raw()
        };
        let Some(line) = line else {
            // EOF: a non-empty query buffer is executed even without its
            // terminating semicolon (psql MainLoop's EOF arm), unless the
            // text accumulated inside an inactive \if branch.
            if !scan.buffer_empty() {
                let q = std::mem::take(&mut scan.buf);
                if commands::conditional_active(st) {
                    // upstream 29921259e83b (18.6): a trailing COPY counts too.
                    let ncopy = scan.count_copy_from_stdin();
                    send_query(st, &q, input, ncopy);
                }
            }
            scan.reset_buffer();
            if input.pop() {
                continue;
            }
            if !st.cond_stack.is_empty() && !st.quit {
                eprintln!("reached EOF without finding closing \\endif(s)");
                if st.var_bool("ON_ERROR_STOP") {
                    st.exit_code = 3;
                }
            }
            break;
        };

        // mainloop.c: empty lines are skipped before echoing unless we are
        // inside a quoted literal or block comment.
        if line.is_empty() && !scan.in_quote() {
            continue;
        }

        // Interactive convenience words (psql: only when buffer is empty).
        if st.interactive && scan.buf.is_empty() {
            let t = line.trim();
            if t == "quit" || t == "exit" {
                break;
            }
            if t == "help" {
                println!("You are using psql, the command-line interface to PostgreSQL.");
                println!("Type:  \\copyright for distribution terms");
                println!("       \\h for help with SQL commands");
                println!("       \\? for help with psql commands");
                println!("       \\g or terminate with semicolon to execute query");
                println!("       \\q to quit");
                continue;
            }
        }

        // mainloop.c: echo-all writes each non-interactive input line (SQL,
        // comments, blank-inside-quote lines, and meta-commands) to stdout
        // before parsing it. Quiet only suppresses result tags/banners.
        if st.echo_all && !(st.interactive && input.current_is_stdin()) {
            println!("{line}");
            let _ = std::io::stdout().flush();
        }

        // Variable substitution is suppressed in inactive \if branches
        // (psql_get_variable returns NULL when conditional_active is false).
        let vars = if commands::conditional_active(st) {
            st.vars.clone()
        } else {
            HashMap::new()
        };
        for item in scan.scan_line(&line, &vars) {
            match item {
                ScanItem::Statement(s, ncopy) => {
                    if commands::conditional_active(st) {
                        send_query(st, &s, input, ncopy);
                        scan.set_previous_query(s);
                        if st.var_bool("ON_ERROR_STOP") && st.last_error {
                            st.quit = true;
                            st.exit_code = 3;
                        }
                    }
                }
                ScanItem::Backslash(rest) => {
                    commands::exec_meta(st, &rest, input, &mut scan);
                    if st.var_bool("ON_ERROR_STOP") && st.last_error {
                        st.quit = true;
                        st.exit_code = 3;
                    }
                }
            }
            if st.quit {
                break;
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn cmd_tuples_matches_pqcmdtuples() {
        assert_eq!(cmd_tuples("SELECT 5"), "5");
        assert_eq!(cmd_tuples("UPDATE 3"), "3");
        assert_eq!(cmd_tuples("DELETE 0"), "0");
        assert_eq!(cmd_tuples("MERGE 7"), "7");
        assert_eq!(cmd_tuples("FETCH 4"), "4");
        assert_eq!(cmd_tuples("MOVE 2"), "2");
        assert_eq!(cmd_tuples("COPY 9"), "9");
        assert_eq!(cmd_tuples("INSERT 0 12"), "12");
        assert_eq!(cmd_tuples("INSERT 16385 2"), "2");
        // Non-count tags and malformed count fields yield "".
        assert_eq!(cmd_tuples("CREATE TABLE"), "");
        assert_eq!(cmd_tuples("BEGIN"), "");
        assert_eq!(cmd_tuples("SELECT x"), "");
        assert_eq!(cmd_tuples("INSERT 0"), "");
        assert_eq!(cmd_tuples(""), "");
    }

    #[test]
    fn oid_value_matches_pqoidvalue() {
        assert_eq!(oid_value("INSERT 0 3"), 0);
        assert_eq!(oid_value("INSERT 16385 2"), 16385);
        assert_eq!(oid_value("INSERT 42"), 42);
        assert_eq!(oid_value("INSERT x 2"), 0);
        assert_eq!(oid_value("SELECT 1"), 0);
        assert_eq!(oid_value("UPDATE 1"), 0);
        assert_eq!(oid_value(""), 0);
    }
}
