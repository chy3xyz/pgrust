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
mod passfile;
mod print;
mod prompt;
mod proto;
#[cfg(not(target_family = "wasm"))]
mod secure;

use std::collections::HashMap;
use std::io::{IsTerminal, Read, Write};
use std::net::ToSocketAddrs;
use std::process::{Child, ChildStdout, Command, Stdio};
use std::time::{Duration, Instant};

use lexer::{ScanItem, ScanSnapshot, ScanState};
use pg_prng::PgPrng;
use print::PrintOptions;
use proto::{Conn, ExecStatus, PipelineStatus, QueryResult};

/// The psql version whose behavior this port tracks.
pub const PSQL_VERSION: &str = "18.6";

#[derive(Clone, Debug)]
pub struct HostTarget {
    /// host slot (verbatim, or DEFAULT_PGSOCKET_DIR when both host and
    /// hostaddr were empty for this slot).
    pub host: String,
    pub hostaddr: String,
    pub port: String,
}

#[derive(Clone)]
pub struct ConnParams {
    /// Active/display host: first slot's host, or hostaddr when host is
    /// absent (updated after a multi-host connect picks a target).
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
    /// Parsed host/hostaddr/port list (connectOptions2's connhost[]).
    pub hosts: Vec<HostTarget>,
}

/// psql's getPassword trivalue: default prompts only when the server asks,
/// -W forces a pre-connect prompt, -w never prompts.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum GetPassword {
    Default,
    Yes,
    No,
}

#[derive(Debug)]
pub struct ConnectError {
    pub message: String,
    pub needs_password: bool,
}

impl ConnectError {
    fn new(message: String) -> Self {
        ConnectError {
            message,
            needs_password: false,
        }
    }
}

impl std::fmt::Display for ConnectError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.message)
    }
}

struct HostAttemptError {
    message: String,
    needs_password: bool,
}

impl HostAttemptError {
    fn msg(message: String) -> Self {
        HostAttemptError {
            message,
            needs_password: false,
        }
    }
}

struct KeepAliveCfg {
    enable: bool,
    idle: Option<i32>,
    interval: Option<i32>,
    count: Option<i32>,
    user_timeout: Option<i32>,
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
    /// getPassword trivalue (-w = No, -W = Yes, default prompts on demand).
    pub get_password: GetPassword,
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

/// Parse host/hostaddr/port comma lists into libpq connhost[] slots.
fn build_hosts(opts: &[(String, String)]) -> Result<Vec<HostTarget>, String> {
    let host_raw = conninfo::opt(opts, "host").unwrap_or("").to_string();
    let hostaddr_raw = conninfo::opt(opts, "hostaddr").unwrap_or("").to_string();
    let n = if !hostaddr_raw.is_empty() {
        hostaddr_raw.split(',').count()
    } else if !host_raw.is_empty() {
        host_raw.split(',').count()
    } else {
        1
    };
    let mut hosts = vec![
        HostTarget {
            host: String::new(),
            hostaddr: String::new(),
            port: String::new(),
        };
        n
    ];
    if !hostaddr_raw.is_empty() {
        for (i, part) in hostaddr_raw.split(',').enumerate() {
            hosts[i].hostaddr = part.to_string();
        }
    }
    if !host_raw.is_empty() {
        let parts: Vec<&str> = host_raw.split(',').collect();
        if parts.len() != n {
            return Err(format!(
                "could not match {} host names to {} hostaddr values",
                parts.len(),
                n
            ));
        }
        for (i, part) in parts.into_iter().enumerate() {
            hosts[i].host = part.to_string();
        }
    }
    for h in &mut hosts {
        if h.hostaddr.is_empty() && h.host.is_empty() {
            h.host = DEFAULT_PGSOCKET_DIR.to_string();
        }
    }
    let port_raw = conninfo::opt(opts, "port").unwrap_or("").to_string();
    let ports: Vec<String> = if port_raw.is_empty() {
        vec![String::new(); n]
    } else {
        let parts: Vec<&str> = port_raw.split(',').collect();
        if parts.len() == 1 && n > 1 {
            vec![parts[0].to_string(); n]
        } else if parts.len() == n {
            parts.iter().map(|s| s.to_string()).collect()
        } else {
            return Err(format!(
                "could not match {} port numbers to {} hosts",
                parts.len(),
                n
            ));
        }
    };
    for (h, p) in hosts.iter_mut().zip(ports) {
        h.port = if p.is_empty() { "5432".to_string() } else { p };
    }
    for h in &hosts {
        let v: i32 = conninfo::parse_int_param(&h.port, "port")?;
        if !(1..=65535).contains(&v) {
            return Err(format!("invalid port number: \"{}\"", h.port));
        }
    }
    Ok(hosts)
}

/// libpq `load_balance_hosts=random` (connectOptions2): seed a connection
/// PRNG from the OS entropy source (with libpq's time/pid/address fallback)
/// and shuffle the host list with the inside-out Fisher-Yates variant.
fn connection_prng() -> PgPrng {
    let mut seed = [0u8; 8];
    if pg_strong_random::pg_strong_random(&mut seed) {
        return PgPrng::seeded(u64::from_le_bytes(seed));
    }
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_nanos() as u64)
        .unwrap_or(0);
    let addr = std::ptr::addr_of!(seed) as usize as u64;
    PgPrng::seeded(now ^ ((std::process::id() as u64) << 32) ^ addr)
}

fn shuffle_entries<T>(entries: &mut [T], rng: &mut PgPrng) {
    for i in 1..entries.len() {
        let j = rng.u64_range(0, i as u64) as usize;
        entries.swap(i, j);
    }
}

fn shuffle_hosts(hosts: &mut [HostTarget], rng: &mut PgPrng) {
    shuffle_entries(hosts, rng);
}

fn load_balance_random(opts: &[(String, String)]) -> bool {
    conninfo::opt(opts, "load_balance_hosts") == Some("random")
}

fn shuffle_hosts_for_attempt(opts: &[(String, String)], hosts: &mut [HostTarget]) {
    if hosts.len() > 1 && load_balance_random(opts) {
        let mut rng = connection_prng();
        shuffle_hosts(hosts, &mut rng);
    }
}

/// Host slots for one connection attempt, shuffled once when
/// `load_balance_hosts=random`. The same order is reused by the
/// `prefer-standby` second pass and password-prompt retries.
fn connection_hosts_for_attempt(p: &ConnParams) -> Vec<HostTarget> {
    let mut hosts = if p.hosts.is_empty() {
        vec![HostTarget {
            host: if p.host.is_empty() {
                DEFAULT_PGSOCKET_DIR.to_string()
            } else {
                p.host.clone()
            },
            hostaddr: p.hostaddr.clone(),
            port: if p.port.is_empty() {
                "5432".to_string()
            } else {
                p.port.clone()
            },
        }]
    } else {
        p.hosts.clone()
    };
    shuffle_hosts_for_attempt(&p.opts, &mut hosts);
    hosts
}

/// Build ConnParams from a resolved option array (after validation). Shared
/// by the CLI startup path and \connect so \c keeps TLS options / re-resolves
/// conninfo strings the same way.
pub(crate) fn params_from_resolved(
    opts: Vec<(String, String)>,
    progname: String,
) -> Result<ConnParams, String> {
    conninfo::check_transport_options(&opts)?;
    let hosts = build_hosts(&opts)?;
    let first = &hosts[0];
    let host = if !first.host.is_empty() {
        first.host.clone()
    } else if !first.hostaddr.is_empty() {
        first.hostaddr.clone()
    } else {
        first.host.clone()
    };
    let hostaddr = first.hostaddr.clone();
    let port = first.port.clone();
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
        hosts,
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

fn display_host_for(h: &HostTarget) -> &str {
    if !h.host.is_empty() {
        &h.host
    } else {
        &h.hostaddr
    }
}

/// Connect with psql's getPassword behavior: -W prompts before connecting,
/// and a server password request with no password supplied prompts once
/// (unless -w) and retries. `connect_with_password_prompt` never logs or
/// stores the prompted password in argv/options.
pub(crate) fn connect_with_password_prompt(
    st: &PsqlState,
    p: &ConnParams,
) -> Result<Conn, ConnectError> {
    let mut prompted_password: Option<String> = None;
    if st.get_password == GetPassword::Yes {
        prompted_password = Some(prompt::simple_prompt("Password: ", false));
    }
    let hosts = connection_hosts_for_attempt(p);
    loop {
        let mut attempt = p.clone();
        if let Some(pw) = &prompted_password {
            attempt.password = if pw.is_empty() {
                None
            } else {
                Some(pw.clone())
            };
        }
        match do_connect_with_hosts(st, &attempt, hosts.clone()) {
            Ok(c) => return Ok(c),
            Err(e) => {
                if e.needs_password
                    && prompted_password.is_none()
                    && st.get_password != GetPassword::No
                {
                    let label = if attempt.user.is_empty() {
                        "Password: ".to_string()
                    } else {
                        format!("Password for user {}: ", attempt.user)
                    };
                    prompted_password = Some(prompt::simple_prompt(&label, false));
                    continue;
                }
                return Err(e);
            }
        }
    }
}

/// Open a transport + TLS negotiate (when enabled) + run startup for the
/// given params. Returns the live conn or a libpq-shaped error message.
fn do_connect_with_hosts(
    st: &PsqlState,
    p: &ConnParams,
    hosts: Vec<HostTarget>,
) -> Result<Conn, ConnectError> {
    let channel_binding = conninfo::check_transport_options(&p.opts).map_err(ConnectError::new)?;
    let auth_policy = auth::AuthPolicy::parse(conninfo::opt(&p.opts, "require_auth"))
        .map_err(ConnectError::new)?
        .with_channel_binding(channel_binding)
        .with_sslcertmode_require(conninfo::opt(&p.opts, "sslcertmode") == Some("require"));

    let connect_timeout: Option<Duration> = match conninfo::opt(&p.opts, "connect_timeout") {
        Some(v) => {
            let secs =
                conninfo::parse_int_param(v, "connect_timeout").map_err(ConnectError::new)?;
            if secs > 0 {
                Some(Duration::from_secs(secs as u64))
            } else {
                None
            }
        }
        None => None,
    };
    let target = conninfo::opt(&p.opts, "target_session_attrs")
        .filter(|v| !v.is_empty())
        .unwrap_or("any")
        .to_string();

    // A non-empty explicit password (conninfo/env/service/URI) wins over
    // passfile. Only load/lookup .pgpass when no password was supplied.
    let explicit_pw = p
        .password
        .as_deref()
        .filter(|s| !s.is_empty())
        .map(str::to_string);
    let passfile_path = if explicit_pw.is_none() {
        passfile::resolve_path(&p.opts)
    } else {
        None
    };
    let passfile = passfile_path.as_deref().and_then(passfile::PassFile::load);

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
        return run_startup(conn, p, &auth_policy, &prefix);
    }

    let prefer_standby = target == "prefer-standby";
    let mut errors: Vec<String> = Vec::new();
    let mut any_needs_password = false;
    let mut pass = 0u8;
    loop {
        let effective_target = if pass == 0 { target.as_str() } else { "any" };
        for h in &hosts {
            let host_pw = explicit_pw.clone().or_else(|| {
                passfile
                    .as_ref()
                    .and_then(|pf| pf.lookup(&h.host, &h.hostaddr, &h.port, &p.dbname, &p.user))
            });
            let used_passfile = explicit_pw.is_none() && host_pw.is_some();
            let res = try_host(
                p,
                h,
                host_pw.as_deref(),
                used_passfile,
                passfile_path.as_deref(),
                effective_target,
                connect_timeout,
                &auth_policy,
            );
            match res {
                Ok(mut conn) => {
                    conn.conn_host = display_host_for(h).to_string();
                    conn.conn_hostaddr = h.hostaddr.clone();
                    conn.conn_port = if h.port.is_empty() {
                        "5432".to_string()
                    } else {
                        h.port.clone()
                    };
                    return Ok(conn);
                }
                Err(e) => {
                    if e.needs_password {
                        any_needs_password = true;
                    }
                    errors.push(e.message);
                }
            }
        }
        if prefer_standby && pass == 0 {
            pass = 1;
            continue;
        }
        break;
    }
    let message = if errors.is_empty() {
        "could not establish connection".to_string()
    } else {
        errors.join("\n")
    };
    Err(ConnectError {
        message,
        needs_password: any_needs_password,
    })
}

fn run_startup(
    mut conn: Conn,
    p: &ConnParams,
    policy: &auth::AuthPolicy,
    prefix: &str,
) -> Result<Conn, ConnectError> {
    attach_notice_hook(&mut conn);
    let params = startup_params(p);
    let password = p.password.as_deref().filter(|s| !s.is_empty());
    let pw_absent = password.is_none();
    let res = conn.startup(&params, &p.user, password, policy);
    match res {
        Ok(()) => Ok(conn),
        Err(e) => Err(ConnectError {
            message: format!("{prefix}{e}"),
            needs_password: pw_absent && conn.password_requested,
        }),
    }
}

fn parse_keepalives(opts: &[(String, String)]) -> Result<KeepAliveCfg, String> {
    let enable = match conninfo::opt(opts, "keepalives") {
        Some(v) => conninfo::parse_int_param(v, "keepalives")? != 0,
        None => true,
    };
    if !enable {
        return Ok(KeepAliveCfg {
            enable: false,
            idle: None,
            interval: None,
            count: None,
            user_timeout: None,
        });
    }
    let int_opt = |name: &str| -> Result<Option<i32>, String> {
        match conninfo::opt(opts, name) {
            Some(v) => Ok(Some(conninfo::parse_int_param(v, name)?.max(0))),
            None => Ok(None),
        }
    };
    Ok(KeepAliveCfg {
        enable: true,
        idle: int_opt("keepalives_idle")?,
        interval: int_opt("keepalives_interval")?,
        count: int_opt("keepalives_count")?,
        user_timeout: int_opt("tcp_user_timeout")?,
    })
}

#[cfg(unix)]
fn setsockopt_int(fd: i32, level: i32, opt: i32, val: i32, name: &str) -> Result<(), String> {
    // SAFETY: fd is a live TCP socket borrowed from the caller; &val is a
    // valid c_int for the duration of the setsockopt call.
    let rc = unsafe {
        libc::setsockopt(
            fd,
            level,
            opt,
            (&val as *const libc::c_int).cast(),
            std::mem::size_of::<libc::c_int>() as libc::socklen_t,
        )
    };
    if rc != 0 {
        Err(format!(
            "setsockopt({name}) failed: {}",
            std::io::Error::last_os_error()
        ))
    } else {
        Ok(())
    }
}

fn apply_keepalives(stream: &std::net::TcpStream, cfg: &KeepAliveCfg) -> Result<(), String> {
    if !cfg.enable {
        return Ok(());
    }
    #[cfg(unix)]
    {
        use std::os::fd::AsRawFd;
        let fd = stream.as_raw_fd();
        setsockopt_int(fd, libc::SOL_SOCKET, libc::SO_KEEPALIVE, 1, "SO_KEEPALIVE")?;
        if let Some(v) = cfg.idle {
            #[cfg(any(target_os = "linux", target_os = "android"))]
            setsockopt_int(fd, libc::IPPROTO_TCP, libc::TCP_KEEPIDLE, v, "TCP_KEEPIDLE")?;
            #[cfg(any(target_os = "macos", target_os = "ios"))]
            setsockopt_int(
                fd,
                libc::IPPROTO_TCP,
                libc::TCP_KEEPALIVE,
                v,
                "TCP_KEEPALIVE",
            )?;
        }
        if let Some(v) = cfg.interval {
            #[cfg(any(
                target_os = "linux",
                target_os = "android",
                target_os = "macos",
                target_os = "ios"
            ))]
            setsockopt_int(
                fd,
                libc::IPPROTO_TCP,
                libc::TCP_KEEPINTVL,
                v,
                "TCP_KEEPINTVL",
            )?;
        }
        if let Some(v) = cfg.count {
            #[cfg(any(
                target_os = "linux",
                target_os = "android",
                target_os = "macos",
                target_os = "ios"
            ))]
            setsockopt_int(fd, libc::IPPROTO_TCP, libc::TCP_KEEPCNT, v, "TCP_KEEPCNT")?;
        }
        if let Some(v) = cfg.user_timeout {
            #[cfg(any(target_os = "linux", target_os = "android"))]
            setsockopt_int(
                fd,
                libc::IPPROTO_TCP,
                libc::TCP_USER_TIMEOUT,
                v,
                "TCP_USER_TIMEOUT",
            )?;
            #[cfg(not(any(target_os = "linux", target_os = "android")))]
            let _ = v;
        }
    }
    #[cfg(not(unix))]
    let _ = (stream, cfg);
    Ok(())
}

fn tcp_connect(
    dial_host: &str,
    port: &str,
    timeout: Option<Duration>,
    randomize_order: bool,
) -> Result<std::net::TcpStream, String> {
    let port_num: u16 = port
        .parse()
        .map_err(|_| format!("invalid port number: \"{port}\""))?;
    let mut addrs: Vec<std::net::SocketAddr> = (dial_host, port_num)
        .to_socket_addrs()
        .map_err(|e| e.to_string())?
        .collect();
    if addrs.is_empty() {
        return Err(format!(
            "could not translate host name \"{dial_host}\" to address: no addresses"
        ));
    }
    if randomize_order && addrs.len() > 1 {
        let mut rng = connection_prng();
        shuffle_entries(&mut addrs, &mut rng);
    }
    let mut last: Option<std::io::Error> = None;
    match timeout {
        Some(t) if !t.is_zero() => {
            for addr in addrs {
                match std::net::TcpStream::connect_timeout(&addr, t) {
                    Ok(s) => return Ok(s),
                    Err(e)
                        if e.kind() == std::io::ErrorKind::TimedOut
                            || e.kind() == std::io::ErrorKind::WouldBlock =>
                    {
                        return Err("timeout expired".into())
                    }
                    Err(e) => last = Some(e),
                }
            }
        }
        _ => {
            for addr in addrs {
                match std::net::TcpStream::connect(addr) {
                    Ok(s) => return Ok(s),
                    Err(e) => last = Some(e),
                }
            }
        }
    }
    Err(last
        .map(|e| e.to_string())
        .unwrap_or_else(|| "could not connect".to_string()))
}

fn set_tcp_timeout(stream: &std::net::TcpStream, timeout: Option<Duration>) {
    let _ = stream.set_read_timeout(timeout);
    let _ = stream.set_write_timeout(timeout);
}

fn remaining_time(deadline: Option<Instant>) -> Option<Duration> {
    deadline.map(|d| d.saturating_duration_since(Instant::now()))
}

fn add_method_error(errs: &mut String, msg: &str, more: bool) -> bool {
    if !errs.is_empty() {
        errs.push('\n');
    }
    errs.push_str(msg);
    more
}

fn verify_target_session_attrs(conn: &mut Conn, target: &str) -> Result<(), String> {
    if target.is_empty() || target == "any" {
        return Ok(());
    }
    if target == "read-write" || target == "read-only" {
        let val = query_single_value(conn, "SHOW transaction_read_only")?;
        let read_only = val.eq_ignore_ascii_case("on");
        if target == "read-write" && read_only {
            return Err("session is read-only".into());
        }
        if target == "read-only" && !read_only {
            return Err("session is not read-only".into());
        }
        return Ok(());
    }
    let val = query_single_value(conn, "SELECT pg_catalog.pg_is_in_recovery()")?;
    let in_recovery = val.starts_with('t') || val.starts_with('T');
    match target {
        "primary" => {
            if in_recovery {
                return Err("server is in hot standby mode".into());
            }
        }
        "standby" | "prefer-standby" if !in_recovery => {
            return Err("server is not in hot standby mode".into());
        }
        _ => {}
    }
    Ok(())
}

fn query_single_value(conn: &mut Conn, sql: &str) -> Result<String, String> {
    conn.send_query(sql)
        .map_err(|_| format!("\"{sql}\" failed"))?;
    let mut value: Option<String> = None;
    loop {
        match conn.get_result() {
            Ok(Some(r)) => {
                if r.status == ExecStatus::Error {
                    let failed = format!("\"{sql}\" failed");
                    while matches!(conn.get_result(), Ok(Some(_))) {}
                    return Err(failed);
                }
                if r.status == ExecStatus::TuplesOk && r.rows.len() == 1 {
                    if let Some(Some(cell)) = r.rows[0].first() {
                        value = Some(String::from_utf8_lossy(cell).into_owned());
                    }
                }
            }
            Ok(None) => break,
            Err(_) => return Err(format!("\"{sql}\" failed")),
        }
    }
    value.ok_or_else(|| format!("\"{sql}\" failed"))
}

#[allow(clippy::too_many_arguments)]
fn try_host(
    p: &ConnParams,
    h: &HostTarget,
    password: Option<&str>,
    used_passfile: bool,
    passfile_path: Option<&str>,
    target: &str,
    connect_timeout: Option<Duration>,
    policy: &auth::AuthPolicy,
) -> Result<Conn, HostAttemptError> {
    let disp_port = if h.port.is_empty() { "5432" } else { &h.port };
    let params = startup_params(p);
    let pw_absent = password.is_none();

    if h.hostaddr.is_empty() && h.host.starts_with('/') {
        #[cfg(unix)]
        {
            let path = format!("{}/.s.PGSQL.{}", h.host, disp_port);
            let prefix = format!("connection to server on socket \"{path}\" failed: ");
            let deadline = connect_timeout.map(|t| Instant::now() + t);
            let stream = match std::os::unix::net::UnixStream::connect(&path) {
                Ok(s) => s,
                Err(e) => return Err(HostAttemptError::msg(format!("{prefix}{e}"))),
            };
            if let Some(want) = conninfo::opt(&p.opts, "requirepeer").filter(|s| !s.is_empty()) {
                use std::os::fd::AsRawFd;
                if let Err(e) = pgclient::check_requirepeer_fd(stream.as_raw_fd(), want) {
                    return Err(HostAttemptError::msg(format!("{prefix}{e}")));
                }
            }
            if let Some(rem) = remaining_time(deadline) {
                if rem.is_zero() {
                    return Err(HostAttemptError::msg(format!("{prefix}timeout expired")));
                }
                let _ = stream.set_read_timeout(Some(rem));
                let _ = stream.set_write_timeout(Some(rem));
            }
            let mut conn = Conn::new(Box::new(proto::UnixTransport(stream)));
            attach_notice_hook(&mut conn);
            if let Some(rem) = remaining_time(deadline) {
                conn.set_timeouts(Some(rem));
            }
            match conn.startup(&params, &p.user, password, policy) {
                Ok(()) => {}
                Err(e) => {
                    if deadline.is_some_and(|d| Instant::now() >= d) {
                        return Err(HostAttemptError::msg(format!("{prefix}timeout expired")));
                    }
                    let mut msg = format!("{prefix}{e}");
                    if used_passfile && e.contains("password authentication failed") {
                        if let Some(pf) = passfile_path {
                            msg.push_str(&format!("\npassword retrieved from file \"{pf}\""));
                        }
                    }
                    return Err(HostAttemptError {
                        message: msg,
                        needs_password: pw_absent && conn.password_requested,
                    });
                }
            }
            if let Err(e) = verify_target_session_attrs(&mut conn, target) {
                conn.terminate();
                if deadline.is_some_and(|d| Instant::now() >= d) {
                    return Err(HostAttemptError::msg(format!("{prefix}timeout expired")));
                }
                return Err(HostAttemptError::msg(format!("{prefix}{e}")));
            }
            conn.clear_timeouts();
            return Ok(conn);
        }
        #[cfg(not(unix))]
        {
            return Err(HostAttemptError::msg(
                "unix-domain sockets are not supported on this platform".into(),
            ));
        }
    }

    let display_host = if !h.host.is_empty() {
        &h.host
    } else {
        &h.hostaddr
    };
    let prefix = format!("connection to server at \"{display_host}\", port {disp_port} failed: ");
    let keepalive =
        parse_keepalives(&p.opts).map_err(|e| HostAttemptError::msg(format!("{prefix}{e}")))?;
    let methods = conninfo::encryption_methods(&p.opts, false);
    let dial_host = if !h.hostaddr.is_empty() {
        h.hostaddr.as_str()
    } else {
        h.host.as_str()
    };
    let direct = conninfo::opt(&p.opts, "sslnegotiation") == Some("direct");
    let randomize_order = load_balance_random(&p.opts);
    let deadline = connect_timeout.map(|t| Instant::now() + t);
    let mut errs = String::new();
    let mut any_password_missing = false;
    let mut idx = 0usize;
    while idx < methods.len() {
        let method = methods[idx];
        idx += 1;
        let rem = remaining_time(deadline);
        if rem.is_some_and(|t| t.is_zero()) || (connect_timeout.is_some() && rem.is_none()) {
            return Err(HostAttemptError::msg(format!("{prefix}timeout expired")));
        }
        let mut stream = match tcp_connect(dial_host, disp_port, rem, randomize_order) {
            Ok(s) => s,
            Err(e) => {
                let msg = format!("{prefix}{e}");
                add_method_error(&mut errs, &msg, false);
                return Err(HostAttemptError {
                    message: errs,
                    needs_password: any_password_missing,
                });
            }
        };
        let _ = stream.set_nodelay(true);
        if let Err(e) = apply_keepalives(&stream, &keepalive) {
            let msg = format!("{prefix}{e}");
            return Err(HostAttemptError::msg(msg));
        }
        set_tcp_timeout(&stream, remaining_time(deadline));
        let mut use_tls = false;
        #[cfg(not(target_family = "wasm"))]
        if method == conninfo::Encryption::Ssl {
            if !direct {
                let req: [u8; 8] = [0, 0, 0, 8, 0x04, 0xd2, 0x16, 0x2f];
                if let Err(e) = stream.write_all(&req) {
                    if deadline.is_some_and(|d| Instant::now() >= d) {
                        return Err(HostAttemptError::msg(format!("{prefix}timeout expired")));
                    }
                    let msg = format!("{prefix}could not send SSL negotiation packet: {e}");
                    let more = add_method_error(&mut errs, &msg, idx < methods.len());
                    if more {
                        continue;
                    }
                    return Err(HostAttemptError {
                        message: errs,
                        needs_password: any_password_missing,
                    });
                }
                let mut response = [0u8; 1];
                if let Err(e) = stream.read_exact(&mut response) {
                    if deadline.is_some_and(|d| Instant::now() >= d) {
                        return Err(HostAttemptError::msg(format!("{prefix}timeout expired")));
                    }
                    let msg = format!("{prefix}{e}");
                    let more = add_method_error(&mut errs, &msg, idx < methods.len());
                    if more {
                        continue;
                    }
                    return Err(HostAttemptError {
                        message: errs,
                        needs_password: any_password_missing,
                    });
                }
                match response[0] {
                    b'S' => use_tls = true,
                    b'N' => {
                        if methods.get(idx) == Some(&conninfo::Encryption::Plain) {
                            idx += 1;
                            use_tls = false;
                        } else {
                            let msg = format!(
                                "{prefix}server does not support SSL, but SSL was required"
                            );
                            let more = add_method_error(&mut errs, &msg, idx < methods.len());
                            if more {
                                continue;
                            }
                            return Err(HostAttemptError {
                                message: errs,
                                needs_password: any_password_missing,
                            });
                        }
                    }
                    b'E' => {
                        return Err(HostAttemptError::msg(format!(
                            "{prefix}server sent an error response during SSL exchange"
                        )))
                    }
                    other => {
                        return Err(HostAttemptError::msg(format!(
                            "{prefix}received invalid response to SSL negotiation: {}",
                            other as char
                        )))
                    }
                }
            } else {
                use_tls = true;
            }
        }
        #[cfg(target_family = "wasm")]
        let _ = method;
        set_tcp_timeout(&stream, remaining_time(deadline));

        let transport: Box<dyn proto::Transport> = if use_tls {
            #[cfg(not(target_family = "wasm"))]
            {
                match secure::connect(stream, &p.opts, &h.host, direct) {
                    Ok(t) => Box::new(t),
                    Err(e) => {
                        if deadline.is_some_and(|d| Instant::now() >= d) {
                            return Err(HostAttemptError::msg(format!("{prefix}timeout expired")));
                        }
                        let msg = format!("{prefix}{e}");
                        let more = add_method_error(&mut errs, &msg, idx < methods.len());
                        if more {
                            continue;
                        }
                        return Err(HostAttemptError {
                            message: errs,
                            needs_password: any_password_missing,
                        });
                    }
                }
            }
            #[cfg(target_family = "wasm")]
            {
                return Err(HostAttemptError::msg(
                    "TLS is not supported on this platform".into(),
                ));
            }
        } else {
            Box::new(proto::TcpTransport(stream))
        };

        let mut conn = Conn::new(transport);
        attach_notice_hook(&mut conn);
        if let Some(rem) = remaining_time(deadline) {
            conn.set_timeouts(Some(rem));
        }
        match conn.startup(&params, &p.user, password, policy) {
            Ok(()) => {
                if let Some(rem) = remaining_time(deadline) {
                    conn.set_timeouts(Some(rem));
                }
                if let Err(e) = verify_target_session_attrs(&mut conn, target) {
                    conn.terminate();
                    if deadline.is_some_and(|d| Instant::now() >= d) {
                        return Err(HostAttemptError::msg(format!("{prefix}timeout expired")));
                    }
                    return Err(HostAttemptError::msg(format!("{prefix}{e}")));
                }
                conn.clear_timeouts();
                return Ok(conn);
            }
            Err(e) => {
                let needs = pw_absent && conn.password_requested;
                if needs {
                    any_password_missing = true;
                }
                if deadline.is_some_and(|d| Instant::now() >= d) {
                    return Err(HostAttemptError::msg(format!("{prefix}timeout expired")));
                }
                let mut msg = format!("{prefix}{e}");
                if used_passfile && e.contains("password authentication failed") {
                    if let Some(pf) = passfile_path {
                        msg.push_str(&format!("\npassword retrieved from file \"{pf}\""));
                    }
                }
                let more = add_method_error(&mut errs, &msg, idx < methods.len());
                if more {
                    continue;
                }
                return Err(HostAttemptError {
                    message: errs,
                    needs_password: any_password_missing,
                });
            }
        }
    }
    if errs.is_empty() {
        Err(HostAttemptError::msg(format!(
            "{prefix}could not establish connection"
        )))
    } else {
        Err(HostAttemptError {
            message: errs,
            needs_password: any_password_missing,
        })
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
    let mut get_password = GetPassword::Default;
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
                // C sets getPassword = TRI_NO; a later -W overrides it.
                get_password = GetPassword::No;
            }
            "-W" | "--password" => {
                // C sets getPassword = TRI_YES and prompts before connecting;
                // a later -w overrides it in argv order.
                get_password = GetPassword::Yes;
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
  -W, --password           force password prompt (before connecting)\n\n\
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
        get_password,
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

    match connect_with_password_prompt(&st, &st.cparams) {
        Ok(c) => {
            st.cparams.host = c.conn_host.clone();
            st.cparams.hostaddr = c.conn_hostaddr.clone();
            st.cparams.port = c.conn_port.clone();
            st.conn = Some(c);
            sync_connection_encoding(&mut st);
        }
        Err(e) => {
            eprintln!("psql: error: {}", e.message);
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

    fn test_host(host: &str, hostaddr: &str, port: &str) -> HostTarget {
        HostTarget {
            host: host.to_string(),
            hostaddr: hostaddr.to_string(),
            port: port.to_string(),
        }
    }

    fn host_tuples(hosts: &[HostTarget]) -> Vec<(String, String, String)> {
        hosts
            .iter()
            .map(|h| (h.host.clone(), h.hostaddr.clone(), h.port.clone()))
            .collect()
    }

    #[test]
    fn load_balance_random_shuffle_is_seeded_bijection() {
        let original = vec![
            test_host("h0", "a0", "1"),
            test_host("h1", "a1", "2"),
            test_host("h2", "a2", "3"),
            test_host("h3", "a3", "4"),
        ];
        let mut expected = host_tuples(&original);
        expected.sort();
        let mut seen: std::collections::BTreeSet<Vec<(String, String, String)>> =
            std::collections::BTreeSet::new();
        for seed in 0..200u64 {
            let mut hosts = original.clone();
            let mut rng = PgPrng::seeded(seed);
            shuffle_hosts(&mut hosts, &mut rng);
            let got = host_tuples(&hosts);
            // Every host/hostaddr/port tuple stays paired and the mapping is
            // a bijection over the input slots.
            let mut sorted = got.clone();
            sorted.sort();
            assert_eq!(sorted, expected, "seed {seed}");
            // Same seed reproduces the same order.
            let mut again = original.clone();
            let mut rng2 = PgPrng::seeded(seed);
            shuffle_hosts(&mut again, &mut rng2);
            assert_eq!(host_tuples(&again), got, "seed {seed}");
            seen.insert(got);
        }
        assert!(seen.len() > 1, "shuffle never changed order");
    }

    #[test]
    fn load_balance_disable_keeps_host_order_and_pairs() {
        let opts = vec![
            ("host", "127.0.0.1,localhost,db.example"),
            ("hostaddr", "127.0.0.1,127.0.0.2,127.0.0.3"),
            ("port", "1111,2222,3333"),
            ("load_balance_hosts", "disable"),
        ];
        let opts: Vec<(String, String)> = opts
            .into_iter()
            .map(|(k, v)| (k.to_string(), v.to_string()))
            .collect();
        let hosts = build_hosts(&opts).unwrap();
        assert_eq!(
            host_tuples(&hosts),
            vec![
                ("127.0.0.1".into(), "127.0.0.1".into(), "1111".into()),
                ("localhost".into(), "127.0.0.2".into(), "2222".into()),
                ("db.example".into(), "127.0.0.3".into(), "3333".into()),
            ]
        );
        let params = |opts: Vec<(String, String)>, hosts: Vec<HostTarget>| {
            let first = hosts[0].clone();
            ConnParams {
                host: first.host,
                hostaddr: first.hostaddr,
                port: first.port,
                user: "alice".into(),
                dbname: "postgres".into(),
                password: None,
                progname: "psql".into(),
                opts,
                hosts,
            }
        };
        assert!(!load_balance_random(&opts));
        let mut disable_opts = opts.clone();
        disable_opts.retain(|(k, _)| k != "load_balance_hosts");
        disable_opts.push(("load_balance_hosts".into(), "disable".into()));
        let p = params(disable_opts, hosts.clone());
        let got = connection_hosts_for_attempt(&p);
        assert_eq!(host_tuples(&got), host_tuples(&hosts));
        let mut random_opts = opts.clone();
        random_opts.retain(|(k, _)| k != "load_balance_hosts");
        random_opts.push(("load_balance_hosts".into(), "random".into()));
        assert!(load_balance_random(&random_opts));
        let p = params(random_opts, hosts.clone());
        let got = connection_hosts_for_attempt(&p);
        let mut got_sorted = host_tuples(&got);
        got_sorted.sort();
        let mut want_sorted = host_tuples(&hosts);
        want_sorted.sort();
        assert_eq!(got_sorted, want_sorted);

        // Parsed/resolved random is accepted; bogus is rejected before dial.
        assert!(params_from_resolved(
            vec![
                ("host".into(), "a,b".into()),
                ("load_balance_hosts".into(), "random".into()),
            ],
            "psql".into()
        )
        .is_ok());
        for bad in ["bogus", ""] {
            assert_eq!(
                params_from_resolved(
                    vec![
                        ("host".into(), "a,b".into()),
                        ("load_balance_hosts".into(), bad.into()),
                    ],
                    "psql".into()
                )
                .err()
                .unwrap(),
                format!("invalid load_balance_hosts value: \"{bad}\"")
            );
        }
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
