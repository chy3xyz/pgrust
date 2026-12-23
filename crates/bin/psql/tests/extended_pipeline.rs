//! End-to-end tests for the extended-query and pipeline meta-commands
//! (`\bind`, `\bind_named`, `\parse`, `\close_prepared`, `\startpipeline`,
//! `\sendpipeline`, `\syncpipeline`, `\endpipeline`, `\flush`,
//! `\flushrequest`, `\getresults`) against a fake PG v3 server that buffers
//! extended-protocol responses until Sync/Flush like the real backend and
//! records every client message for byte-level sequence assertions.

use std::collections::HashMap;
use std::io::{Read, Write};
use std::net::{TcpListener, TcpStream};
use std::process::{Command, Stdio};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

fn send_msg(stream: &mut TcpStream, t: u8, body: &[u8]) -> std::io::Result<()> {
    let mut m = vec![t];
    m.extend_from_slice(&((body.len() as u32 + 4).to_be_bytes()));
    m.extend_from_slice(body);
    stream.write_all(&m)
}

fn row_description(cols: &[(String, u32, i16)]) -> Vec<u8> {
    let mut b = (cols.len() as u16).to_be_bytes().to_vec();
    for (name, oid, typlen) in cols {
        b.extend_from_slice(name.as_bytes());
        b.push(0);
        b.extend_from_slice(&0i32.to_be_bytes());
        b.extend_from_slice(&0i16.to_be_bytes());
        b.extend_from_slice(&oid.to_be_bytes());
        b.extend_from_slice(&typlen.to_be_bytes());
        b.extend_from_slice(&(-1i32).to_be_bytes());
        b.extend_from_slice(&0i16.to_be_bytes());
    }
    b
}

fn data_row(vals: &[Option<Vec<u8>>]) -> Vec<u8> {
    let mut b = (vals.len() as u16).to_be_bytes().to_vec();
    for v in vals {
        match v {
            Some(v) => {
                b.extend_from_slice(&(v.len() as i32).to_be_bytes());
                b.extend_from_slice(v);
            }
            None => b.extend_from_slice(&(-1i32).to_be_bytes()),
        }
    }
    b
}

fn error_body(code: &str, primary: &str) -> Vec<u8> {
    let mut b = b"SERROR\0C".to_vec();
    b.extend_from_slice(code.as_bytes());
    b.push(0);
    b.push(b'M');
    b.extend_from_slice(primary.as_bytes());
    b.extend_from_slice(b"\0\0");
    b
}

fn cstr(bytes: &[u8]) -> String {
    let end = bytes.iter().position(|&b| b == 0).unwrap_or(bytes.len());
    String::from_utf8_lossy(&bytes[..end]).into_owned()
}

/// Split a comma-separated SELECT list at top level (outside quotes/parens).
fn split_top(s: &str) -> Vec<String> {
    let mut out = Vec::new();
    let mut cur = String::new();
    let mut depth = 0i32;
    let mut quote: Option<char> = None;
    let chars: Vec<char> = s.chars().collect();
    let mut i = 0;
    while i < chars.len() {
        let c = chars[i];
        if let Some(q) = quote {
            cur.push(c);
            if c == q {
                if i + 1 < chars.len() && chars[i + 1] == q {
                    cur.push(chars[i + 1]);
                    i += 1;
                } else {
                    quote = None;
                }
            } else if c == '\\' && i + 1 < chars.len() {
                cur.push(chars[i + 1]);
                i += 1;
            }
            i += 1;
            continue;
        }
        match c {
            '\'' | '"' => {
                quote = Some(c);
                cur.push(c);
            }
            '(' => {
                depth += 1;
                cur.push(c);
            }
            ')' => {
                depth -= 1;
                cur.push(c);
            }
            ',' if depth == 0 => {
                out.push(cur.trim().to_string());
                cur.clear();
            }
            _ => cur.push(c),
        }
        i += 1;
    }
    out.push(cur.trim().to_string());
    out
}

/// (column list, expressions for each column). None for non-SELECT.
fn select_shape(query: &str) -> Option<(Vec<(String, u32, i16)>, Vec<String>)> {
    let t = query.trim().trim_end_matches(';').trim();
    let lower = t.to_ascii_lowercase();
    if !lower.starts_with("select") {
        return None;
    }
    let body = t[6..].trim();
    let mut cols = Vec::new();
    let mut exprs = Vec::new();
    for item in split_top(body) {
        let mut expr = item.as_str();
        let mut alias: Option<String> = None;
        let low = expr.to_ascii_lowercase();
        if let Some(pos) = low.rfind(" as ") {
            let a = expr[pos + 4..].trim();
            alias = Some(a.trim_matches('"').to_string());
            expr = expr[..pos].trim();
        }
        let base = match expr.to_ascii_lowercase().rfind("::") {
            Some(pos) => expr[..pos].trim(),
            None => expr.trim(),
        };
        let oid = if expr.to_ascii_lowercase().contains("::int") {
            23
        } else {
            25
        };
        let typlen = if oid == 23 { 4 } else { -1 };
        cols.push((alias.unwrap_or_else(|| "?column?".to_string()), oid, typlen));
        exprs.push(base.to_string());
    }
    Some((cols, exprs))
}

fn params_needed(query: &str) -> usize {
    let mut max = 0usize;
    let bytes: Vec<char> = query.chars().collect();
    let mut i = 0;
    while i + 1 < bytes.len() {
        if bytes[i] == '$' && bytes[i + 1].is_ascii_digit() {
            let mut j = i + 1;
            let mut n = 0usize;
            while j < bytes.len() && bytes[j].is_ascii_digit() {
                n = n * 10 + (bytes[j] as u8 - b'0') as usize;
                j += 1;
            }
            max = max.max(n);
            i = j;
        } else {
            i += 1;
        }
    }
    max
}

fn execute_response(query: &str, params: &[Option<Vec<u8>>]) -> Vec<u8> {
    let t = query.trim().trim_end_matches(';').trim();
    let first = t
        .split_whitespace()
        .next()
        .unwrap_or("")
        .to_ascii_uppercase();
    if let Some((cols, exprs)) = select_shape(t) {
        let mut vals = Vec::new();
        for base in &exprs {
            let b = base.trim();
            let v = if b.starts_with('\'') && b.ends_with('\'') && b.len() >= 2 {
                b[1..b.len() - 1].replace("''", "'").into_bytes()
            } else if let Some(rest) = b.strip_prefix('$') {
                let n: usize = rest.parse().unwrap_or(0);
                params
                    .get(n.saturating_sub(1))
                    .cloned()
                    .unwrap_or(None)
                    .unwrap_or_default()
            } else if b.eq_ignore_ascii_case("null") {
                Vec::new()
            } else {
                b.as_bytes().to_vec()
            };
            vals.push(Some(v));
        }
        // Response order: RowDescription (only on Describe), DataRow,
        // CommandComplete. Execute strips the leading T because Describe
        // already sent the RowDescription.
        let mut out = send_msg_bytes(b'T', &row_description(&cols));
        out.extend_from_slice(&send_msg_bytes(b'D', &data_row(&vals)));
        out.extend_from_slice(&send_msg_bytes(b'C', b"SELECT 1\0"));
        out
    } else {
        let tag = match first.as_str() {
            "BEGIN" => "BEGIN".to_string(),
            "COMMIT" => "COMMIT".to_string(),
            "ROLLBACK" => "ROLLBACK".to_string(),
            "INSERT" => "INSERT 0 1".to_string(),
            "UPDATE" => "UPDATE 1".to_string(),
            "DELETE" => "DELETE 1".to_string(),
            "SET" => "SET".to_string(),
            "SHOW" => "SHOW".to_string(),
            "VACUUM" => "VACUUM".to_string(),
            "SAVEPOINT" => "SAVEPOINT".to_string(),
            "LOCK" => "LOCK TABLE".to_string(),
            "REINDEX" => "REINDEX".to_string(),
            "" => String::new(),
            other => other.to_string(),
        };
        let mut body = tag.into_bytes();
        body.push(0);
        send_msg_bytes(b'C', &body)
    }
}

fn send_msg_bytes(t: u8, body: &[u8]) -> Vec<u8> {
    let mut m = vec![t];
    m.extend_from_slice(&((body.len() as u32 + 4).to_be_bytes()));
    m.extend_from_slice(body);
    m
}

struct ServerState {
    stmts: HashMap<String, String>,
    portals: HashMap<String, (String, Vec<Option<Vec<u8>>>)>,
    pending: Vec<u8>,
    aborted: bool,
}

impl ServerState {
    fn new() -> Self {
        ServerState {
            stmts: HashMap::new(),
            portals: HashMap::new(),
            pending: Vec::new(),
            aborted: false,
        }
    }

    fn queue_error(
        &mut self,
        stream: &mut TcpStream,
        code: &str,
        primary: &str,
    ) -> std::io::Result<()> {
        stream.write_all(&self.pending)?;
        self.pending.clear();
        send_msg(stream, b'E', &error_body(code, primary))?;
        self.aborted = true;
        Ok(())
    }
}

fn start_fake_pg() -> (
    String,
    Arc<Mutex<Vec<String>>>,
    std::thread::JoinHandle<std::io::Result<()>>,
) {
    let listener = TcpListener::bind("127.0.0.1:0").expect("bind fake server");
    let port = listener.local_addr().unwrap().port().to_string();
    listener.set_nonblocking(true).expect("nonblocking");
    let log: Arc<Mutex<Vec<String>>> = Arc::new(Mutex::new(Vec::new()));
    let log2 = Arc::clone(&log);
    let handle = std::thread::spawn(move || {
        let deadline = Instant::now() + Duration::from_secs(10);
        let mut stream = loop {
            match listener.accept() {
                Ok((s, _)) => break s,
                Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => {
                    if Instant::now() >= deadline {
                        return Err(std::io::Error::new(
                            std::io::ErrorKind::TimedOut,
                            "psql never connected",
                        ));
                    }
                    std::thread::sleep(Duration::from_millis(5));
                }
                Err(e) => return Err(e),
            }
        };
        stream.set_nonblocking(false)?;
        // Plain fake server: refuse the optional SSLRequest so psql's
        // default sslmode=prefer falls back to plaintext on the same socket.
        let len = loop {
            let mut len_buf = [0u8; 4];
            stream.read_exact(&mut len_buf)?;
            let len = u32::from_be_bytes(len_buf) as usize;
            if len == 8 {
                let mut code = [0u8; 4];
                stream.read_exact(&mut code)?;
                if u32::from_be_bytes(code) == 80_877_103 {
                    stream.write_all(b"N")?;
                    stream.flush()?;
                    continue;
                }
            }
            break len;
        };
        let mut startup = vec![0u8; len - 4];
        stream.read_exact(&mut startup)?;

        send_msg(&mut stream, b'R', &0i32.to_be_bytes())?;
        let mut ps = b"server_version\0".to_vec();
        ps.extend_from_slice(b"18.6\0");
        send_msg(&mut stream, b'S', &ps)?;
        ps = b"standard_conforming_strings\0".to_vec();
        ps.extend_from_slice(b"on\0");
        send_msg(&mut stream, b'S', &ps)?;
        let mut bk = 4242i32.to_be_bytes().to_vec();
        bk.extend_from_slice(&0i32.to_be_bytes());
        send_msg(&mut stream, b'K', &bk)?;
        send_msg(&mut stream, b'Z', b"I")?;

        let mut st = ServerState::new();
        loop {
            let mut t = [0u8; 1];
            match stream.read_exact(&mut t) {
                Ok(()) => {}
                Err(e) if e.kind() == std::io::ErrorKind::UnexpectedEof => return Ok(()),
                Err(e) => return Err(e),
            }
            let mut hdr = [0u8; 4];
            stream.read_exact(&mut hdr)?;
            let mlen = u32::from_be_bytes(hdr) as usize;
            let mut body = vec![0u8; mlen.saturating_sub(4)];
            stream.read_exact(&mut body)?;
            match t[0] {
                b'Q' => {
                    let q = cstr(&body);
                    log2.lock().unwrap().push(format!("Q {q}"));
                    let resp = simple_response(&q);
                    stream.write_all(&resp)?;
                    stream.write_all(&send_msg_bytes(b'Z', b"I"))?;
                }
                b'P' => {
                    let i = body.iter().position(|&b| b == 0).unwrap_or(0);
                    let name = cstr(&body);
                    let rest = &body[i + 1..];
                    let j = rest.iter().position(|&b| b == 0).unwrap_or(rest.len());
                    let q = String::from_utf8_lossy(&rest[..j]).into_owned();
                    let ntypes = if rest.len() >= j + 3 {
                        u16::from_be_bytes([rest[j + 1], rest[j + 2]])
                    } else {
                        0
                    };
                    log2.lock().unwrap().push(format!("P {name}|{q}|{ntypes}"));
                    if st.aborted {
                        continue;
                    }
                    if q.contains("bad sql") {
                        st.queue_error(&mut stream, "42601", "syntax error at or near \"bad\"")?;
                    } else {
                        st.stmts.insert(name, q);
                        st.pending.extend_from_slice(&send_msg_bytes(b'1', &[]));
                    }
                }
                b'B' => {
                    let i = body.iter().position(|&b| b == 0).unwrap_or(0);
                    let portal = String::from_utf8_lossy(&body[..i]).into_owned();
                    let rest = &body[i + 1..];
                    let j = rest.iter().position(|&b| b == 0).unwrap_or(rest.len());
                    let stmt = String::from_utf8_lossy(&rest[..j]).into_owned();
                    let mut p = &rest[j + 1..];
                    let nfmt = u16::from_be_bytes([p[0], p[1]]) as usize;
                    p = &p[2 + 2 * nfmt..];
                    let npar = u16::from_be_bytes([p[0], p[1]]) as usize;
                    p = &p[2..];
                    let mut params: Vec<Option<Vec<u8>>> = Vec::new();
                    for _ in 0..npar {
                        let ln = i32::from_be_bytes([p[0], p[1], p[2], p[3]]);
                        p = &p[4..];
                        if ln < 0 {
                            params.push(None);
                        } else {
                            params.push(Some(p[..ln as usize].to_vec()));
                            p = &p[ln as usize..];
                        }
                    }
                    let plain: Vec<String> = params
                        .iter()
                        .map(|v| match v {
                            Some(b) => String::from_utf8_lossy(b).into_owned(),
                            None => "<null>".to_string(),
                        })
                        .collect();
                    log2.lock()
                        .unwrap()
                        .push(format!("B {portal}|{stmt}|{}", plain.join(",")));
                    if st.aborted {
                        continue;
                    }
                    let Some(q) = st.stmts.get(&stmt).cloned() else {
                        let msg = format!("prepared statement \"{stmt}\" does not exist");
                        st.queue_error(&mut stream, "26000", &msg)?;
                        continue;
                    };
                    let need = params_needed(&q);
                    if need != params.len() {
                        let msg = format!(
                            "bind message supplies {} parameters, but prepared statement \"{stmt}\" requires {need}",
                            params.len()
                        );
                        st.queue_error(&mut stream, "08P01", &msg)?;
                        continue;
                    }
                    st.portals.insert(portal, (stmt, params));
                    st.pending.extend_from_slice(&send_msg_bytes(b'2', &[]));
                }
                b'D' => {
                    let kind = body.first().copied().unwrap_or(b'P') as char;
                    let name = String::from_utf8_lossy(body.get(1..).unwrap_or(&[]))
                        .trim_end_matches('\0')
                        .to_string();
                    log2.lock().unwrap().push(format!("D {kind}:{name}"));
                    if st.aborted {
                        continue;
                    }
                    let q = if kind == 'S' {
                        st.stmts.get(&name).cloned()
                    } else {
                        st.portals
                            .get(&name)
                            .map(|(s, _)| st.stmts.get(s).cloned().unwrap_or_default())
                    };
                    let Some(q) = q else {
                        st.queue_error(
                            &mut stream,
                            "26000",
                            &format!("prepared statement \"{name}\" does not exist"),
                        )?;
                        continue;
                    };
                    if kind == 'S' {
                        let np = params_needed(&q) as u16;
                        let mut pd = np.to_be_bytes().to_vec();
                        for _ in 0..np {
                            pd.extend_from_slice(&25u32.to_be_bytes());
                        }
                        st.pending.extend_from_slice(&send_msg_bytes(b't', &pd));
                    }
                    if let Some((cols, _)) = select_shape(&q) {
                        st.pending
                            .extend_from_slice(&send_msg_bytes(b'T', &row_description(&cols)));
                    } else {
                        st.pending.extend_from_slice(&send_msg_bytes(b'n', &[]));
                    }
                }
                b'E' => {
                    let portal = cstr(&body);
                    log2.lock().unwrap().push(format!("E {portal}"));
                    if st.aborted {
                        continue;
                    }
                    let Some((stmt, params)) = st.portals.get(&portal).cloned() else {
                        st.queue_error(
                            &mut stream,
                            "34000",
                            &format!("portal \"{portal}\" does not exist"),
                        )?;
                        continue;
                    };
                    let q = st.stmts.get(&stmt).cloned().unwrap_or_default();
                    if q.to_ascii_lowercase().contains("select error") {
                        st.queue_error(&mut stream, "42601", "boom")?;
                        continue;
                    }
                    let full = execute_response(&q, &params);
                    // execute_response returns T + D + C; Execute omits T
                    // because Describe already sent RowDescription.
                    let mut rest = extract_after_rowdesc(&full);
                    st.pending.append(&mut rest);
                }
                b'C' => {
                    let kind = body.first().copied().unwrap_or(b'S') as char;
                    let name = String::from_utf8_lossy(body.get(1..).unwrap_or(&[]))
                        .trim_end_matches('\0')
                        .to_string();
                    log2.lock().unwrap().push(format!("C {kind}:{name}"));
                    if st.aborted {
                        continue;
                    }
                    if kind == 'S' {
                        if st.stmts.remove(&name).is_none() {
                            let msg = format!("prepared statement \"{name}\" does not exist");
                            st.queue_error(&mut stream, "26000", &msg)?;
                            continue;
                        }
                    } else {
                        st.portals.remove(&name);
                    }
                    st.pending.extend_from_slice(&send_msg_bytes(b'3', &[]));
                }
                b'S' => {
                    log2.lock().unwrap().push("S".to_string());
                    stream.write_all(&st.pending)?;
                    st.pending.clear();
                    stream.write_all(&send_msg_bytes(b'Z', b"I"))?;
                    st.aborted = false;
                }
                b'H' => {
                    log2.lock().unwrap().push("H".to_string());
                    stream.write_all(&st.pending)?;
                    st.pending.clear();
                }
                b'X' => {
                    log2.lock().unwrap().push("X".to_string());
                    return Ok(());
                }
                _ => {}
            }
        }
    });
    (port, log, handle)
}

/// execute_response returns RowDescription + DataRow + CommandComplete; for
/// Execute (after Describe) drop the leading RowDescription message.
fn extract_after_rowdesc(full: &[u8]) -> Vec<u8> {
    if full.first() != Some(&b'T') {
        return full.to_vec();
    }
    let len = u32::from_be_bytes([full[1], full[2], full[3], full[4]]) as usize;
    full[1 + len..].to_vec()
}

fn simple_response(q: &str) -> Vec<u8> {
    let mut out = execute_response(q, &[]);
    // For simple query we want T + D + C; execute_response already has T
    // first but with D before C ordering issue: rebuild in proper order.
    if let Some((cols, exprs)) = select_shape(q) {
        let mut vals = Vec::new();
        for base in &exprs {
            let b = base.trim();
            let v = if b.starts_with('\'') && b.ends_with('\'') && b.len() >= 2 {
                b[1..b.len() - 1].replace("''", "'").into_bytes()
            } else if b.eq_ignore_ascii_case("null") {
                Vec::new()
            } else {
                b.as_bytes().to_vec()
            };
            vals.push(Some(v));
        }
        out = send_msg_bytes(b'T', &row_description(&cols));
        out.extend_from_slice(&send_msg_bytes(b'D', &data_row(&vals)));
        out.extend_from_slice(&send_msg_bytes(b'C', b"SELECT 1\0"));
    }
    out
}

#[derive(Debug)]
struct RunResult {
    rc: i32,
    out: String,
    err: String,
    log: Vec<String>,
}

fn run_script(script: &str, args: &[&str]) -> RunResult {
    let (port, log, server) = start_fake_pg();
    let mut cmd = Command::new(env!("CARGO_BIN_EXE_psql"));
    cmd.arg("-X").args(args).args([
        "-h",
        "127.0.0.1",
        "-p",
        &port,
        "-U",
        "postgres",
        "-d",
        "postgres",
    ]);
    cmd.env_remove("PGPASSWORD")
        .env("PSQL_INTERACTIVE", "0")
        .env("LC_ALL", "C")
        .env("TZ", "UTC");
    cmd.stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    let mut child = cmd.spawn().expect("spawn psql");
    child
        .stdin
        .take()
        .unwrap()
        .write_all(script.as_bytes())
        .expect("write script");
    let out = child.wait_with_output().expect("wait psql");
    server
        .join()
        .expect("fake server thread")
        .expect("fake server");
    let log = log.lock().unwrap().clone();
    RunResult {
        rc: out.status.code().unwrap_or(-1),
        out: String::from_utf8_lossy(&out.stdout).into_owned(),
        err: String::from_utf8_lossy(&out.stderr).into_owned(),
        log,
    }
}

const ROW_FOO_BAR: &str =
    " ?column? | ?column? \n----------+----------\n foo      | bar\n(1 row)\n\n";
const ROW_1: &str = " ?column? \n----------\n 1\n(1 row)\n\n";
const ROW_2: &str = " ?column? \n----------\n 2\n(1 row)\n\n";

#[test]
fn bind_g_sends_extended_query_sequence_and_params() {
    let r = run_script("SELECT $1, $2 \\bind 'foo' 'bar' \\g\n", &["-q"]);
    assert_eq!((r.rc, r.err.as_str()), (0, ""), "{r:?}");
    assert_eq!(r.out, ROW_FOO_BAR);
    assert_eq!(
        r.log,
        vec!["P |SELECT $1, $2 |0", "B ||foo,bar", "D P:", "E ", "S", "X",]
    );
}

#[test]
fn bind_params_preserve_quotes_empty_and_semicolons() {
    let r = run_script(
        "SELECT $1, $2, $3, $4 \\bind '' 'a b' 'x''y' 'a;b' \\g\n",
        &["-q"],
    );
    assert_eq!((r.rc, r.err.as_str()), (0, ""), "{:?}", r);
    assert_eq!(
        r.log[0], "P |SELECT $1, $2, $3, $4 |0",
        "Parse declares 0 param types like PQsendQueryParams"
    );
    assert_eq!(r.log[1], "B ||,a b,x'y,a;b");
}

#[test]
fn parse_bind_named_and_close_outside_pipeline() {
    let script = concat!(
        "\\parse\n",
        "SELECT 1 \\parse ''\n",
        "SELECT 2 \\parse stmt1\n",
        "SELECT $1 \\parse stmt2\n",
        "SELECT $1, $2 \\parse stmt3\n",
        "\\bind_named\n",
        "\\bind_named '' \\g\n",
        "\\bind_named stmt1 \\g\n",
        "\\bind_named stmt2 'foo' \\g\n",
        "\\bind_named stmt3 'foo' 'bar' \\g\n",
        "SELECT $1 \\parse stmt4\n",
        "\\bind_named stmt4\n",
        "\\bind_named\n",
        "\\close_prepared stmt2\n",
        "\\close_prepared stmt2\n",
        "\\close_prepared\n",
    );
    let r = run_script(script, &["-q"]);
    assert_eq!(r.rc, 0, "{r:?}");
    let row_foo = " ?column? \n----------\n foo\n(1 row)\n\n";
    assert_eq!(r.out, format!("{ROW_1}{ROW_2}{row_foo}{ROW_FOO_BAR}"));
    assert_eq!(
        r.err,
        concat!(
            "\\parse: missing required argument\n",
            "\\bind_named: missing required argument\n",
            "\\bind_named: missing required argument\n",
            "ERROR:  prepared statement \"stmt2\" does not exist\n",
            "\\close_prepared: missing required argument\n",
        )
    );
    assert_eq!(
        r.log,
        vec![
            "P |SELECT 1 |0",
            "S",
            "P stmt1|SELECT 2 |0",
            "S",
            "P stmt2|SELECT $1 |0",
            "S",
            "P stmt3|SELECT $1, $2 |0",
            "S",
            "B ||",
            "D P:",
            "E ",
            "S",
            "B |stmt1|",
            "D P:",
            "E ",
            "S",
            "B |stmt2|foo",
            "D P:",
            "E ",
            "S",
            "B |stmt3|foo,bar",
            "D P:",
            "E ",
            "S",
            "P stmt4|SELECT $1 |0",
            "S",
            "C S:stmt2",
            "S",
            "C S:stmt2",
            "S",
            "X",
        ]
    );
}

#[test]
fn parse_close_nonquiet_prints_empty_command_status() {
    let r = run_script("SELECT 1 \\parse s1\n\\close_prepared s1\n", &[]);
    assert_eq!((r.rc, r.err.as_str()), (0, ""), "{:?}", r);
    assert_eq!(r.out, "\n\n");
    // The same commands under -q print no status lines.
    let r = run_script("SELECT 1 \\parse s1\n\\close_prepared s1\n", &["-q"]);
    assert_eq!((r.rc, r.out.as_str(), r.err.as_str()), (0, "", ""));

    // -t still prints Parse/Close command status (PrintQueryStatus does not
    // honor tuples_only), while SELECT rows lose headers/footers.
    let r = run_script("SELECT $1 \\parse '' \\bind 1 \\g\n", &["-t"]);
    assert_eq!((r.rc, r.err.as_str()), (0, ""), "{:?}", r);
    assert_eq!(r.out, "\n 1\n\n");
}

#[test]
fn bind_error_parse_error_and_last_bind_wins() {
    let r = run_script("SELECT $1, $2 \\bind 'foo' \\g\nSELECT 1;\n", &["-q"]);
    assert_eq!(r.rc, 0, "{:?}", r);
    assert_eq!(r.out, ROW_1);
    assert_eq!(
        r.err,
        "ERROR:  bind message supplies 1 parameters, but prepared statement \"\" requires 2\n"
    );
    // Cleanup after the bind error restores simple-query mode for SELECT 1.
    assert_eq!(
        r.log,
        vec![
            "P |SELECT $1, $2 |0",
            "B ||foo",
            "D P:",
            "E ",
            "S",
            "Q SELECT 1;",
            "X",
        ]
    );

    let r = run_script("bad sql \\parse s1\n", &["-q"]);
    assert_eq!(r.rc, 0, "{:?}", r);
    assert_eq!(r.err, "ERROR:  syntax error at or near \"bad\"\n");
    assert_eq!(r.log, vec!["P s1|bad sql |0", "S", "X"]);

    // Last \bind wins; each \g runs the most recent bind state.
    let r = run_script(
        "select $1::int as col \\bind 'foo' \\bind 2 \\g\nselect $1::int as col \\bind 1 \\g \\bind 2 \\g\n",
        &["-q"],
    );
    assert_eq!((r.rc, r.err.as_str()), (0, ""), "{:?}", r);
    assert_eq!(
        r.out,
        " col \n-----\n   2\n(1 row)\n\n col \n-----\n   1\n(1 row)\n\n col \n-----\n   2\n(1 row)\n\n"
    );
    assert_eq!(
        r.log,
        vec![
            "P |select $1::int as col |0",
            "B ||2",
            "D P:",
            "E ",
            "S",
            "P |select $1::int as col |0",
            "B ||1",
            "D P:",
            "E ",
            "S",
            "P |select $1::int as col |0",
            "B ||2",
            "D P:",
            "E ",
            "S",
            "X",
        ]
    );
}

#[test]
fn pipeline_send_sync_end_wire_and_variables() {
    let script = concat!(
        "\\startpipeline\n",
        "\\echo :PIPELINE_COMMAND_COUNT :PIPELINE_SYNC_COUNT :PIPELINE_RESULT_COUNT\n",
        "SELECT $1 \\bind 'val1' \\sendpipeline\n",
        "\\syncpipeline\n",
        "\\syncpipeline\n",
        "SELECT $1, $2 \\bind 'val2' 'val3' \\sendpipeline\n",
        "\\syncpipeline\n",
        "SELECT $1, $2 \\bind 'val4' 'val5' \\sendpipeline\n",
        "\\echo :PIPELINE_COMMAND_COUNT :PIPELINE_SYNC_COUNT :PIPELINE_RESULT_COUNT\n",
        "SELECT 'val7';\n",
        "\\syncpipeline\n",
        "SELECT 'val8';\n",
        "\\syncpipeline\n",
        "\\echo :PIPELINE_COMMAND_COUNT :PIPELINE_SYNC_COUNT :PIPELINE_RESULT_COUNT\n",
        "\\endpipeline\n",
        "\\echo :PIPELINE_COMMAND_COUNT :PIPELINE_SYNC_COUNT :PIPELINE_RESULT_COUNT\n",
    );
    let r = run_script(script, &["-q"]);
    assert_eq!((r.rc, r.err.as_str()), (0, ""), "{:?}", r);
    let table_row = |a: &str, b: &str| {
        format!(" ?column? | ?column? \n----------+----------\n {a:<8} | {b}\n(1 row)\n\n")
    };
    let one = |a: &str| format!(" ?column? \n----------\n {a}\n(1 row)\n\n");
    assert_eq!(
        r.out,
        format!(
            "0 0 0\n1 3 2\n0 5 5\n{}{}{}{}{}0 0 0\n",
            one("val1"),
            table_row("val2", "val3"),
            table_row("val4", "val5"),
            one("val7"),
            one("val8"),
        )
    );
    assert_eq!(
        r.log,
        vec![
            "P |SELECT $1 |0",
            "B ||val1",
            "D P:",
            "E ",
            "S",
            "S",
            "P |SELECT $1, $2 |0",
            "B ||val2,val3",
            "D P:",
            "E ",
            "S",
            "P |SELECT $1, $2 |0",
            "B ||val4,val5",
            "D P:",
            "E ",
            "P |SELECT 'val7';|0",
            "B ||",
            "D P:",
            "E ",
            "S",
            "P |SELECT 'val8';|0",
            "B ||",
            "D P:",
            "E ",
            "S",
            "S",
            "X",
        ]
    );
}
#[test]
fn pipeline_flushrequest_getresults_and_no_pending() {
    let script = concat!(
        "\\startpipeline\n",
        "SELECT $1 \\bind 1 \\sendpipeline\n",
        "SELECT $1 \\bind 2 \\sendpipeline\n",
        "\\flush\n",
        "\\getresults\n",
        "\\flushrequest\n",
        "\\getresults\n",
        "\\echo :PIPELINE_RESULT_COUNT :PIPELINE_COMMAND_COUNT\n",
        "\\getresults\n",
        "\\endpipeline\n",
    );
    let r = run_script(script, &["-q"]);
    assert_eq!(r.rc, 0, "{:?}", r);
    assert_eq!(
        r.out,
        format!("{ROW_1}{ROW_2}0 0\n"),
        "rows from results flushed by \\flushrequest"
    );
    assert_eq!(
        r.err,
        "No pending results to get\nNo pending results to get\n"
    );
    assert_eq!(
        r.log,
        vec![
            "P |SELECT $1 |0",
            "B ||1",
            "D P:",
            "E ",
            "P |SELECT $1 |0",
            "B ||2",
            "D P:",
            "E ",
            "H",
            "S",
            "X",
        ]
    );
}

#[test]
fn pipeline_getresults_partial_result_counts() {
    let script = concat!(
        "\\startpipeline\n",
        "SELECT $1 \\bind 1 \\sendpipeline\n",
        "SELECT $1 \\bind 2 \\sendpipeline\n",
        "SELECT $1 \\bind 3 \\sendpipeline\n",
        "\\echo :PIPELINE_SYNC_COUNT\n",
        "\\syncpipeline\n",
        "\\echo :PIPELINE_SYNC_COUNT\n",
        "\\echo :PIPELINE_RESULT_COUNT\n",
        "\\getresults 1\n",
        "\\echo :PIPELINE_RESULT_COUNT\n",
        "SELECT $1 \\bind 4 \\sendpipeline\n",
        "\\getresults 3\n",
        "\\echo :PIPELINE_RESULT_COUNT\n",
        "\\endpipeline\n",
        "\\echo :PIPELINE_SYNC_COUNT :PIPELINE_COMMAND_COUNT :PIPELINE_RESULT_COUNT\n",
    );
    let r = run_script(script, &["-q"]);
    assert_eq!((r.rc, r.err.as_str()), (0, ""), "{:?}", r);
    let one = |v: &str| format!(" ?column? \n----------\n {v}\n(1 row)\n\n");
    assert_eq!(
        r.out,
        format!(
            "0\n1\n3\n{one1}2\n{one2}{one3}0\n{one4}0 0 0\n",
            one1 = one("1"),
            one2 = one("2"),
            one3 = one("3"),
            one4 = one("4"),
        )
    );
    assert_eq!(
        r.log,
        vec![
            "P |SELECT $1 |0",
            "B ||1",
            "D P:",
            "E ",
            "P |SELECT $1 |0",
            "B ||2",
            "D P:",
            "E ",
            "P |SELECT $1 |0",
            "B ||3",
            "D P:",
            "E ",
            "S",
            "P |SELECT $1 |0",
            "B ||4",
            "D P:",
            "E ",
            "S",
            "X",
        ]
    );
}

#[test]
fn pipeline_error_aborts_queued_commands_until_sync_and_recovers() {
    let script = concat!(
        "\\startpipeline\n",
        "SELECT $1 \\bind \\sendpipeline\n",
        "SELECT $1 \\bind 1 \\sendpipeline\n",
        "\\syncpipeline\n",
        "\\getresults 1\n",
        "\\getresults 1\n",
        "\\getresults 1\n",
        "SELECT $1 \\bind 2 \\sendpipeline\n",
        "\\endpipeline\n",
    );
    let r = run_script(script, &["-q"]);
    assert_eq!(r.rc, 0, "{:?}", r);
    assert_eq!(r.out, ROW_2);
    assert_eq!(
        r.err,
        concat!(
            "ERROR:  bind message supplies 0 parameters, but prepared statement \"\" requires 1\n",
            "Pipeline aborted, command did not run\n",
        )
    );
    assert_eq!(
        r.log,
        vec![
            "P |SELECT $1 |0",
            "B ||",
            "D P:",
            "E ",
            "P |SELECT $1 |0",
            "B ||1",
            "D P:",
            "E ",
            "S",
            "P |SELECT $1 |0",
            "B ||2",
            "D P:",
            "E ",
            "S",
            "X",
        ]
    );
}

#[test]
fn pipeline_runtime_execute_error_resets_success_after_sync() {
    let script = concat!(
        "\\startpipeline\n",
        "SELECT error $1 \\bind 1 \\sendpipeline\n",
        "\\syncpipeline\n",
        "SELECT $1 \\bind 1 \\sendpipeline\n",
        "\\endpipeline\n",
    );
    let r = run_script(script, &["-q"]);
    assert_eq!(r.rc, 0, "{:?}", r);
    assert_eq!(r.out, ROW_1);
    assert_eq!(r.err, "ERROR:  boom\n");
    assert_eq!(
        r.log,
        vec![
            "P |SELECT error $1 |0",
            "B ||1",
            "D P:",
            "E ",
            "S",
            "P |SELECT $1 |0",
            "B ||1",
            "D P:",
            "E ",
            "S",
            "X",
        ]
    );
}

#[test]
fn pipeline_parse_close_and_missing_prepared_results() {
    let script = concat!(
        "\\startpipeline\n",
        "\\close_prepared nope\n",
        "\\parse s1\n",
        "\\close_prepared s1\n",
        "\\syncpipeline\n",
        "\\getresults\n",
        "\\endpipeline\n",
    );
    let r = run_script(script, &["-q"]);
    assert_eq!(r.rc, 0, "{:?}", r);
    assert_eq!(r.out, "");
    assert_eq!(
        r.err,
        "ERROR:  prepared statement \"nope\" does not exist\n"
    );
    assert_eq!(r.log, vec!["C S:nope", "P s1||0", "C S:s1", "S", "S", "X",]);

    // Non-quiet pipeline Parse/Close results print their empty command
    // status lines when fetched by \getresults.
    let script = concat!(
        "\\startpipeline\n",
        "SELECT 1 \\parse s1\n",
        "\\close_prepared s1\n",
        "\\syncpipeline\n",
        "\\getresults\n",
        "\\endpipeline\n",
    );
    let r = run_script(script, &[]);
    assert_eq!((r.rc, r.err.as_str()), (0, ""), "{:?}", r);
    assert_eq!(r.out, "\n\n");
    assert_eq!(r.log, vec!["P s1|SELECT 1 |0", "C S:s1", "S", "S", "X"]);
}

#[test]
fn pipeline_disallowed_commands_match_c_errors() {
    let script = concat!(
        "\\startpipeline\n",
        "SELECT $1 \\bind 1 \\g\n",
        "SELECT $1 \\bind 1 \\gx (format=unaligned tuples_only=on)\n",
        "SELECT $1 \\bind 1 \\gset\n",
        "SELECT $1 \\bind 1 \\gexec\n",
        "\\watch 1\n",
        "\\endpipeline\n",
    );
    let r = run_script(script, &["-q"]);
    assert_eq!(r.rc, 0, "{:?}", r);
    assert_eq!(r.out, "");
    assert_eq!(
        r.err,
        concat!(
            "\\g not allowed in pipeline mode\n",
            "\\gx not allowed in pipeline mode\n",
            "\\gset not allowed in pipeline mode\n",
            "\\gexec not allowed in pipeline mode\n",
            "\\watch not allowed in pipeline mode\n",
        )
    );
    // No extended queries were sent by the rejected commands; only the
    // final pipeline sync went out.
    assert_eq!(r.log, vec!["S", "X"]);
}

#[test]
fn pipeline_gdesc_accumulates_sync_exec_errors_until_queue_drains() {
    let script = concat!(
        "\\startpipeline\n",
        "SELECT 1 \\bind \\sendpipeline\n",
        "\\gdesc\n",
        "\\gdesc\n",
        "\\endpipeline\n",
    );
    let r = run_script(script, &["-q"]);
    assert_eq!(r.rc, 0, "{:?}", r);
    assert_eq!(r.out, ROW_1);
    assert_eq!(
        r.err,
        concat!(
            "synchronous command execution functions are not allowed in pipeline mode\n",
            "synchronous command execution functions are not allowed in pipeline mode\n",
            "synchronous command execution functions are not allowed in pipeline mode\n",
        )
    );
    assert_eq!(
        r.log,
        vec!["P |SELECT 1 |0", "B ||", "D P:", "E ", "S", "X"]
    );

    // With an empty command queue PQerrorMessage is cleared before each
    // failed synchronous call, so each \gdesc reports one line.
    let script = concat!(
        "\\startpipeline\n",
        "\\gdesc\n",
        "\\gdesc\n",
        "\\endpipeline\n",
    );
    let r = run_script(script, &["-q"]);
    assert_eq!((r.rc, r.out.as_str()), (0, ""), "{:?}", r);
    assert_eq!(
        r.err,
        concat!(
            "synchronous command execution functions are not allowed in pipeline mode\n",
            "synchronous command execution functions are not allowed in pipeline mode\n",
        )
    );
    assert_eq!(r.log, vec!["S", "X"]);
}

#[test]
fn pipeline_outside_errors_and_flush_semantics() {
    let script = concat!(
        "\\endpipeline\n",
        "\\syncpipeline\n",
        "\\sendpipeline\n",
        "\\flushrequest\n",
        "\\flush\n",
    );
    let r = run_script(script, &["-q"]);
    assert_eq!(r.rc, 0, "{:?}", r);
    assert_eq!(r.out, "");
    assert_eq!(
        r.err,
        concat!(
            "cannot send pipeline when not in pipeline mode\n",
            "cannot send pipeline when not in pipeline mode\n",
            "\\sendpipeline not allowed outside of pipeline mode\n",
        )
    );
    assert_eq!(r.log, vec!["H", "X"]);

    // psql's `success = PQflush(...)` treats PQflush's 0 return as false:
    // \flush sets the error state, so ON_ERROR_STOP stops the script without
    // executing the following statement.
    let script = "\\set ON_ERROR_STOP on\n\\flush\n\\echo after\nSELECT 1;\n";
    let r = run_script(script, &["-q"]);
    assert_eq!(r.rc, 3, "{:?}", r);
    assert_eq!(r.out, "");
    assert_eq!(r.err, "");
    assert_eq!(r.log, vec!["X"]);
}

#[test]
fn pipeline_sendpipeline_requires_pipeline_and_bind() {
    let r = run_script("\\sendpipeline\n", &["-q"]);
    assert_eq!((r.rc, r.out.as_str()), (0, ""), "{:?}", r);
    assert_eq!(
        r.err,
        "\\sendpipeline not allowed outside of pipeline mode\n"
    );

    let script = concat!(
        "\\startpipeline\n",
        "\\sendpipeline\n",
        "SELECT 1 \\sendpipeline\n",
        "\\endpipeline\n",
    );
    let r = run_script(script, &["-q"]);
    assert_eq!((r.rc, r.out.as_str()), (0, ""), "{:?}", r);
    assert_eq!(
        r.err,
        concat!(
            "\\sendpipeline must be used after \\bind or \\bind_named\n",
            "\\sendpipeline must be used after \\bind or \\bind_named\n",
        )
    );
    assert_eq!(r.log, vec!["S", "X"]);
}

#[test]
fn pipeline_parse_bind_named_and_close_flow() {
    let script = concat!(
        "\\startpipeline\n",
        "SELECT $1 \\parse ''\n",
        "SELECT $1, $2 \\parse ''\n",
        "SELECT $1 \\parse pipeline_1\n",
        "\\bind_named '' 1 2 \\sendpipeline\n",
        "\\bind_named pipeline_1 2 \\sendpipeline\n",
        "\\endpipeline\n",
    );
    let r = run_script(script, &["-q"]);
    assert_eq!((r.rc, r.err.as_str()), (0, ""), "{:?}", r);
    assert_eq!(
        r.out,
        format!(
            " ?column? | ?column? \n----------+----------\n 1        | 2\n(1 row)\n\n ?column? \n----------\n 2\n(1 row)\n\n"
        )
    );
    assert_eq!(
        r.log,
        vec![
            "P |SELECT $1 |0",
            "P |SELECT $1, $2 |0",
            "P pipeline_1|SELECT $1 |0",
            "B ||1,2",
            "D P:",
            "E ",
            "B |pipeline_1|2",
            "D P:",
            "E ",
            "S",
            "X",
        ]
    );
}

#[test]
fn pipeline_previous_query_and_semicolon_terminated_extended_query() {
    // A semicolon on the following line terminates the pending extended
    // query (the trailing semicolon stays in the query text psql sends).
    let script = concat!(
        "\\startpipeline\n",
        "SELECT $1 \\bind 1\n",
        ";\n",
        "SELECT 2;\n",
        "\\endpipeline\n",
    );
    let r = run_script(script, &["-q"]);
    assert_eq!((r.rc, r.err.as_str()), (0, ""), "{:?}", r);
    assert_eq!(
        r.out,
        format!("{ROW_1}{}", " ?column? \n----------\n 2\n(1 row)\n\n")
    );
    assert_eq!(
        r.log,
        vec![
            "P |SELECT $1 \n;|0",
            "B ||1",
            "D P:",
            "E ",
            "P |SELECT 2;|0",
            "B ||",
            "D P:",
            "E ",
            "S",
            "X",
        ]
    );

    // \parse with an empty query buffer copies the previous query.
    let script = "SELECT 1;\n\\parse s2\n\\bind_named s2 \\g\n";
    let r = run_script(script, &["-q"]);
    assert_eq!((r.rc, r.err.as_str()), (0, ""), "{:?}", r);
    assert_eq!(r.out, format!("{ROW_1}{ROW_1}"));
    assert_eq!(
        r.log,
        vec![
            "Q SELECT 1;",
            "P s2|SELECT 1;|0",
            "S",
            "B |s2|",
            "D P:",
            "E ",
            "S",
            "X",
        ]
    );
}

#[test]
fn pipeline_extra_argument_warnings_and_getresults_negative() {
    let script = concat!(
        "\\startpipeline\n",
        "\\parse s extra\n",
        "\\close_prepared s extra\n",
        "\\syncpipeline extra\n",
        "\\startpipeline extra\n",
        "\\flushrequest extra\n",
        "\\endpipeline extra\n",
    );
    let r = run_script(script, &["-q"]);
    assert_eq!((r.rc, r.out.as_str()), (0, ""), "{:?}", r);
    assert_eq!(
        r.err,
        concat!(
            "\\parse: extra argument \"extra\" ignored\n",
            "\\close_prepared: extra argument \"extra\" ignored\n",
            "\\syncpipeline: extra argument \"extra\" ignored\n",
            "\\startpipeline: extra argument \"extra\" ignored\n",
            "\\flushrequest: extra argument \"extra\" ignored\n",
            "\\endpipeline: extra argument \"extra\" ignored\n",
        )
    );
    assert_eq!(r.log, vec!["P s||0", "C S:s", "S", "H", "S", "X"]);

    // Negative \getresults count is an error but leaves the pipeline usable
    // for the next statement (18.7 behavior: state is cleaned up).
    let script = concat!(
        "\\startpipeline\n",
        "\\getresults -1\n",
        "SELECT 1;\n",
        "\\endpipeline\n",
    );
    let r = run_script(script, &["-q"]);
    assert_eq!(r.rc, 0, "{:?}", r);
    assert_eq!(r.out, ROW_1);
    assert_eq!(r.err, "\\getresults: invalid number of requested results\n");
    assert_eq!(
        r.log,
        vec!["P |SELECT 1;|0", "B ||", "D P:", "E ", "S", "X",]
    );
}

#[test]
fn pipeline_inactive_if_branch_suppresses_commands_and_state() {
    let script = concat!(
        "\\startpipeline\n",
        "\\if false\n",
        "SELECT 1;\n",
        "\\bind 1\n",
        "\\parse x\n",
        "\\close_prepared x\n",
        "\\sendpipeline\n",
        "\\getresults\n",
        "\\flush\n",
        "\\flushrequest\n",
        "\\syncpipeline\n",
        "\\endpipeline\n",
        "\\endif\n",
        "SELECT 1 \\bind \\sendpipeline\n",
        "\\endpipeline\n",
    );
    let r = run_script(script, &["-q"]);
    assert_eq!((r.rc, r.err.as_str()), (0, ""), "{:?}", r);
    assert_eq!(r.out, ROW_1);
    // Inactive commands are ignored: only the real extended query and the
    // final endpipeline Sync are sent.
    assert_eq!(
        r.log,
        vec!["P |SELECT 1 |0", "B ||", "D P:", "E ", "S", "X"]
    );
}

#[test]
fn pipeline_command_status_printing_with_tuples_only() {
    // Command status lines still print under -t; Parse/Close completions
    // print an empty status line just like PrintQueryStatus in C.
    let script = concat!(
        "\\startpipeline\n",
        "BEGIN \\bind \\sendpipeline\n",
        "\\parse ''\n",
        "\\endpipeline\n",
    );
    let r = run_script(script, &["-t"]);
    assert_eq!((r.rc, r.err.as_str()), (0, ""), "{:?}", r);
    assert_eq!(r.out, "BEGIN\n\n");
    assert_eq!(
        r.log,
        vec!["P |BEGIN |0", "B ||", "D P:", "E ", "P |BEGIN |0", "S", "X",]
    );
}
