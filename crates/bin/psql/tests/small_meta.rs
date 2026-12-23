//! End-to-end tests for the W88 small psql meta-commands (\r/\p/\w/\s,
//! \encoding, \errverbose, \copyright, \restrict/\unrestrict, \ir, \sf/\sv,
//! \l* expanded variants, and clear unsupported errors) against a fake PG v3
//! wire server.

use std::io::{Read, Write};
use std::net::{TcpListener, TcpStream};
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

fn send_msg(stream: &mut TcpStream, t: u8, body: &[u8]) -> std::io::Result<()> {
    let mut m = vec![t];
    m.extend_from_slice(&((body.len() as u32 + 4).to_be_bytes()));
    m.extend_from_slice(body);
    stream.write_all(&m)?;
    stream.flush()
}

fn row_description(cols: &[(&str, u32, i16)]) -> Vec<u8> {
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

fn data_row(cols: &[Option<&str>]) -> Vec<u8> {
    let mut b = (cols.len() as u16).to_be_bytes().to_vec();
    for c in cols {
        match c {
            Some(v) => {
                b.extend_from_slice(&(v.len() as i32).to_be_bytes());
                b.extend_from_slice(v.as_bytes());
            }
            None => b.extend_from_slice(&(-1i32).to_be_bytes()),
        }
    }
    b
}

fn send_tuples(
    stream: &mut TcpStream,
    cols: &[(&str, u32, i16)],
    rows: &[Vec<Option<&str>>],
    tag: &str,
) -> std::io::Result<()> {
    send_msg(stream, b'T', &row_description(cols))?;
    for row in rows {
        send_msg(stream, b'D', &data_row(row))?;
    }
    let mut c = tag.as_bytes().to_vec();
    c.push(0);
    send_msg(stream, b'C', &c)
}

fn send_error_fields(stream: &mut TcpStream, fields: &[(&str, &str)]) -> std::io::Result<()> {
    let mut b = Vec::new();
    for (k, v) in fields {
        b.extend_from_slice(k.as_bytes());
        b.extend_from_slice(v.as_bytes());
        b.push(0);
    }
    b.push(0);
    send_msg(stream, b'E', &b)
}

fn send_error(stream: &mut TcpStream, sqlstate: &str, primary: &str) -> std::io::Result<()> {
    send_error_fields(stream, &[("S", "ERROR"), ("C", sqlstate), ("M", primary)])
}

#[derive(Default)]
struct QueryState {
    oid: String,
    desc: String,
}

fn handle_query(
    stream: &mut TcpStream,
    q: &str,
    log: &Arc<Mutex<Vec<String>>>,
    log2: &Arc<Mutex<Vec<String>>>,
    state: &mut QueryState,
) -> std::io::Result<()> {
    log2.lock().unwrap().push(q.to_string());
    let qs = q.trim();
    let ql = qs.to_ascii_lowercase();
    if ql.starts_with("set client_encoding to '") {
        let val = qs.split('\'').nth(1).unwrap_or("");
        if val.eq_ignore_ascii_case("BOGUS") || val.eq_ignore_ascii_case("NOSUCH") {
            return send_error_fields(
                stream,
                &[
                    ("S", "ERROR"),
                    ("C", "22023"),
                    ("M", "invalid value for parameter \"client_encoding\""),
                ],
            );
        }
        let shown = val.to_ascii_uppercase();
        let mut ps = b"client_encoding\0".to_vec();
        ps.extend_from_slice(shown.as_bytes());
        ps.push(0);
        send_msg(stream, b'S', &ps)?;
        send_msg(stream, b'C', b"SET\0")?;
        return Ok(());
    }
    if ql.starts_with("select error") {
        return send_error_fields(
            stream,
            &[
                ("S", "ERROR"),
                ("C", "23505"),
                (
                    "M",
                    "duplicate key value violates unique constraint \"foo_pkey\"",
                ),
                ("D", "Key (id)=(1) already exists."),
                ("H", "Try something else."),
                ("P", "7"),
                ("W", "PL/pgSQL function f() line 3 at SQL statement"),
                ("s", "public"),
                ("t", "foo"),
                ("c", "id"),
                ("d", "integer"),
                ("n", "foo_pkey"),
                ("F", "nbtinsert.c"),
                ("L", "666"),
                ("R", "_bt_check_unique"),
            ],
        );
    }
    if ql.contains("regproc::pg_catalog.oid")
        || ql.contains("regprocedure::pg_catalog.oid")
        || ql.contains("regclass::pg_catalog.oid")
    {
        // Extract the description from the literal (plain '...' or E'...').
        let desc = if let Some(pos) = qs.find("E'") {
            let rest = &qs[pos + 2..];
            rest.split("'::").next().unwrap_or("").replace("\\\\", "\\")
        } else if let Some(pos) = qs.find('\'') {
            let rest = &qs[pos + 1..];
            rest.split("'::").next().unwrap_or("").replace("''", "'")
        } else {
            String::new()
        };
        state.desc = desc.clone();
        if desc.contains("missing") {
            return send_error(stream, "42883", "function \"missing\" does not exist");
        }
        state.oid = if desc.contains("notview") {
            "12346"
        } else if desc.contains("opsview") {
            "12347"
        } else if desc.contains("weird") {
            "12348"
        } else {
            "12345"
        }
        .to_string();
        let oid = state.oid.clone();
        return send_tuples(
            stream,
            &[("oid", 26, 4)],
            &[vec![Some(oid.as_str())]],
            "SELECT 1",
        );
    }
    if ql.contains("pg_get_functiondef") {
        let src = if state.desc.contains("weird") {
            "CREATE OR REPLACE FUNCTION public.\"Weird\"(int) RETURNS int\n LANGUAGE sql\nAS $function$\nSELECT $1;\n$function$\n".to_string()
        } else if state.desc.contains("nofinalnl") {
            "CREATE OR REPLACE FUNCTION public.f2() RETURNS void\n LANGUAGE sql\nAS $function$\nSELECT;\n$function$;".to_string()
        } else {
            "CREATE OR REPLACE FUNCTION public.f(integer) RETURNS integer\n LANGUAGE sql\nAS $function$\nSELECT $1 + 1;\n$function$\n".to_string()
        };
        return send_tuples(
            stream,
            &[("pg_get_functiondef", 25, -1)],
            &[vec![Some(src.as_str())]],
            "SELECT 1",
        );
    }
    if ql.contains("pg_get_viewdef(c.oid, true)") {
        let (nsp, rel, kind, viewdef, opts, checkopt): (&str, &str, &str, &str, &str, &str) =
            match state.oid.as_str() {
                "12346" => ("public", "notview", "r", " SELECT 1;", "{}", ""),
                "12347" => (
                    "public",
                    "opsview",
                    "v",
                    " SELECT a, b\n   FROM t\n  WHERE x = 1;",
                    "{security_invoker=true}",
                    "LOCAL",
                ),
                "12348" => (
                    "My \"Schema\"",
                    "weird view",
                    "v",
                    "SELECT 1;",
                    "{}",
                    "CASCADED",
                ),
                _ => ("public", "v", "v", " SELECT 1;", "{}", ""),
            };
        return send_tuples(
            stream,
            &[
                ("nspname", 19, 64),
                ("relname", 19, 64),
                ("relkind", 18, 1),
                ("pg_get_viewdef", 25, -1),
                ("reloptions", 1009, -1),
                ("checkoption", 25, -1),
            ],
            &[vec![
                Some(nsp),
                Some(rel),
                Some(kind),
                Some(viewdef),
                Some(opts),
                Some(checkopt),
            ]],
            "SELECT 1",
        );
    }
    if ql.contains("from pg_catalog.pg_database d") {
        let cols = [
            ("Name", 25, -1),
            ("Owner", 25, -1),
            ("Encoding", 25, -1),
            ("Locale Provider", 25, -1),
            ("Collate", 25, -1),
            ("Ctype", 25, -1),
            ("Locale", 25, -1),
            ("ICU Rules", 25, -1),
            ("Access privileges", 25, -1),
        ];
        return send_tuples(
            stream,
            &cols,
            &[vec![
                Some("db1"),
                Some("postgres"),
                Some("UTF8"),
                Some("libc"),
                Some("C"),
                Some("C"),
                Some(""),
                Some(""),
                Some(""),
            ]],
            "SELECT 1",
        );
    }
    if ql.starts_with("select rows") {
        let cols = [("a", 25, -1), ("b", 25, -1)];
        return send_tuples(
            stream,
            &cols,
            &[vec![Some("1"), None], vec![Some("2"), Some("x")]],
            "SELECT 2",
        );
    }
    if ql.starts_with("select one") {
        return send_tuples(stream, &[("x", 23, 4)], &[vec![Some("42")]], "SELECT 1");
    }
    let mut tag = b"OK\0".to_vec();
    send_msg(stream, b'C', &tag)?;
    tag.clear();
    log.lock().unwrap().push(format!("UNHANDLED {}", qs));
    Ok(())
}

fn start_fake_pg() -> (
    String,
    Arc<Mutex<Vec<String>>>,
    Arc<Mutex<Vec<String>>>,
    std::thread::JoinHandle<std::io::Result<()>>,
) {
    let listener = TcpListener::bind("127.0.0.1:0").expect("bind fake server");
    let port = listener.local_addr().unwrap().port().to_string();
    listener.set_nonblocking(true).expect("nonblocking");
    let errors: Arc<Mutex<Vec<String>>> = Arc::new(Mutex::new(Vec::new()));
    let queries: Arc<Mutex<Vec<String>>> = Arc::new(Mutex::new(Vec::new()));
    let errors2 = Arc::clone(&errors);
    let queries2 = Arc::clone(&queries);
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
        for (k, v) in [
            ("server_version", "18.6"),
            ("standard_conforming_strings", "on"),
            ("client_encoding", "UTF8"),
        ] {
            let mut ps = k.as_bytes().to_vec();
            ps.push(0);
            ps.extend_from_slice(v.as_bytes());
            ps.push(0);
            send_msg(&mut stream, b'S', &ps)?;
        }
        let mut bk = 4242i32.to_be_bytes().to_vec();
        bk.extend_from_slice(&0i32.to_be_bytes());
        send_msg(&mut stream, b'K', &bk)?;
        send_msg(&mut stream, b'Z', b"I")?;

        let mut qstate = QueryState::default();
        loop {
            let mut t = [0u8; 1];
            match stream.read_exact(&mut t) {
                Ok(()) => {}
                Err(e) if e.kind() == std::io::ErrorKind::UnexpectedEof => return Ok(()),
                Err(e) => return Err(e),
            }
            let mut hdr = [0u8; 4];
            stream.read_exact(&mut hdr)?;
            let len = u32::from_be_bytes(hdr) as usize;
            let mut body = vec![0u8; len.saturating_sub(4)];
            stream.read_exact(&mut body)?;
            match t[0] {
                b'Q' => {
                    let q =
                        String::from_utf8_lossy(&body[..body.len().saturating_sub(1)]).into_owned();
                    handle_query(&mut stream, &q, &errors2, &queries2, &mut qstate)?;
                    send_msg(&mut stream, b'Z', b"I")?;
                }
                b'X' => return Ok(()),
                _ => {}
            }
        }
    });
    (port, errors, queries, handle)
}

#[derive(Debug)]
struct RunResult {
    rc: i32,
    out: String,
    err: String,
    queries: Vec<String>,
}

fn run_full(
    script: &str,
    extra_args: &[&str],
    quiet: bool,
    extra_env: &[(&str, &str)],
    cwd: Option<&std::path::Path>,
) -> RunResult {
    let (port, _errors, queries, server) = start_fake_pg();
    let mut cmd = Command::new(env!("CARGO_BIN_EXE_psql"));
    if !extra_args.contains(&"-q") {
        cmd.arg("-X");
        if quiet {
            cmd.arg("-q");
        }
    }
    cmd.args(extra_args);
    cmd.args([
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
    for (k, v) in extra_env {
        cmd.env(k, v);
    }
    if let Some(d) = cwd {
        cmd.current_dir(d);
    }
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
    let qlog = queries.lock().unwrap().clone();
    RunResult {
        rc: out.status.code().unwrap_or(-1),
        out: String::from_utf8_lossy(&out.stdout).into_owned(),
        err: String::from_utf8_lossy(&out.stderr).into_owned(),
        queries: qlog,
    }
}

fn run(script: &str) -> RunResult {
    run_full(script, &[], true, &[], None)
}

fn temp_path(tag: &str) -> std::path::PathBuf {
    static NEXT: AtomicUsize = AtomicUsize::new(0);
    let n = NEXT.fetch_add(1, Ordering::Relaxed);
    std::env::temp_dir().join(format!("pgrust-w88-{}-{}-{}", std::process::id(), tag, n))
}

const ROWS_ALIGNED: &str = " a | b \n---+---\n 1 | \n 2 | x\n(2 rows)\n\n";

#[test]
fn meta_p_print_query_buffer() {
    let r = run("\\p\n");
    assert_eq!(
        (r.rc, r.out.as_str(), r.err.as_str()),
        (0, "", ""),
        "{:?}",
        r
    );

    let r = run_full("\\p\n", &[], false, &[], None);
    assert_eq!((r.rc, r.err.as_str()), (0, ""), "{:?}", r);
    assert_eq!(r.out, "Query buffer is empty.\n");

    // After execution the previous query is printed.
    let r = run("select rows;\n\\p\n");
    assert_eq!((r.rc, r.err.as_str()), (0, ""), "{:?}", r);
    assert_eq!(r.out, format!("{ROWS_ALIGNED}select rows;\n"));

    // Unfinished query buffer is printed as-is before EOF executes it.
    let r = run("select rows\n\\p\n");
    assert_eq!((r.rc, r.err.as_str()), (0, ""), "{:?}", r);
    assert_eq!(r.out, format!("select rows\n{ROWS_ALIGNED}"));

    let r = run("select rows\nunion select rows\n\\print\n");
    assert!(
        r.out.starts_with("select rows\nunion select rows\n"),
        "{:?}",
        r
    );

    let r = run("\\p extra\n");
    assert_eq!(r.err, "\\p: extra argument \"extra\" ignored\n");
}

#[test]
fn meta_r_reset_query_buffer() {
    let r = run("select rows\n\\r\n");
    assert_eq!(
        (r.rc, r.out.as_str(), r.err.as_str()),
        (0, "", ""),
        "{:?}",
        r
    );

    let r = run_full("select rows\n\\r\n", &[], false, &[], None);
    assert_eq!(r.out, "Query buffer reset (cleared).\n");

    // \r clears the current buffer but preserves previous_buf.
    let r = run("select rows;\nselect rows\n\\r\n\\p\n");
    assert_eq!((r.rc, r.err.as_str()), (0, ""), "{:?}", r);
    assert_eq!(r.out, format!("{ROWS_ALIGNED}select rows;\n"));

    let r = run("select rows \n\\reset\nselect rows;\n");
    assert_eq!(r.out, ROWS_ALIGNED);

    let r = run("\\r extra\n");
    assert_eq!(r.err, "\\r: extra argument \"extra\" ignored\n");

    // ON_ERROR_STOP is not triggered by \r or \p.
    let r = run("\\set ON_ERROR_STOP on\n\\r\n\\p\n\\echo done\n");
    assert_eq!((r.rc, r.out.as_str()), (0, "done\n"), "{:?}", r);
}

#[test]
fn meta_w_write_buffer_to_file_and_pipe() {
    let path = temp_path("wfile");
    let script = format!("select rows;\n\\w {}\n", path.display());
    let r = run(&script);
    assert_eq!((r.rc, r.err.as_str()), (0, ""), "{:?}", r);
    assert_eq!(r.out, ROWS_ALIGNED);
    assert_eq!(std::fs::read_to_string(&path).unwrap(), "select rows;\n");
    let _ = std::fs::remove_file(&path);

    // Empty query buffer creates/truncates an empty file.
    let path = temp_path("wempty");
    let script = format!("\\write {}\n", path.display());
    let r = run(&script);
    assert_eq!((r.rc, r.err.as_str()), (0, ""), "{:?}", r);
    assert_eq!(std::fs::read_to_string(&path).unwrap(), "");
    let _ = std::fs::remove_file(&path);

    // Previous query is written when the buffer is empty.
    let path = temp_path("wprev");
    let script = format!("select rows;\n\\w {};\n", path.display());
    let r = run(&script);
    assert_eq!((r.rc, r.err.as_str()), (0, ""), "{:?}", r);
    assert_eq!(std::fs::read_to_string(&path).unwrap(), "select rows;\n");
    let _ = std::fs::remove_file(&path);

    // |pipe target and shell status variables.
    let path = temp_path("wpipe");
    let script = format!(
        "select rows;\n\\w |cat > {}\n\\echo :SHELL_ERROR :SHELL_EXIT_CODE\n",
        path.display()
    );
    let r = run(&script);
    assert_eq!((r.rc, r.err.as_str()), (0, ""), "{:?}", r);
    assert_eq!(r.out, format!("{ROWS_ALIGNED}false 0\n"));
    assert_eq!(std::fs::read_to_string(&path).unwrap(), "select rows;\n");
    let _ = std::fs::remove_file(&path);

    let r = run("select rows;\n\\w |exit 3\n");
    assert_eq!(r.rc, 0, "{:?}", r);
    assert_eq!(r.err, "|exit 3: child process exited with exit code 3\n");

    let r = run("\\w\n");
    assert_eq!(r.err, "\\w: missing required argument\n");

    let r = run("select rows;\n\\w /dev/null extra\n");
    assert_eq!(r.err, "\\w: extra argument \"extra\" ignored\n");

    let missing = temp_path("missing/out");
    let script = format!("\\w {}\n", missing.display());
    let r = run(&script);
    assert_eq!(r.rc, 0, "{:?}", r);
    assert!(r.err.contains("No such file or directory"), "{:?}", r);
    assert!(r.out.is_empty(), "{:?}", r);

    // ON_ERROR_STOP on a failed write exits 3.
    let script = format!(
        "\\set ON_ERROR_STOP on\n\\w {}\n\\echo after\n",
        missing.display()
    );
    let r = run(&script);
    assert_eq!(r.rc, 3, "{:?}", r);
    assert_eq!(r.out, "");
}

#[test]
fn meta_s_history_and_copyright() {
    // Noninteractive script mode has no readline history, matching C's
    // printHistory: \s prints a newline (no file), \s FILE fails silently.
    let r = run("\\s\n");
    assert_eq!(
        (r.rc, r.out.as_str(), r.err.as_str()),
        (0, "\n", ""),
        "{:?}",
        r
    );

    let path = temp_path("hist");
    let script = format!("\\s {}\n", path.display());
    let r = run(&script);
    assert_eq!(
        (r.rc, r.out.as_str(), r.err.as_str()),
        (0, "", ""),
        "{:?}",
        r
    );
    assert!(!path.exists());

    let r = run("\\s /tmp/ignored extra\n");
    assert_eq!(r.err, "");

    let r = run("\\set ON_ERROR_STOP on\n\\s\n\\echo after\n");
    assert_eq!((r.rc, r.out.as_str()), (3, "\n"), "{:?}", r);

    let r = run("\\copyright\n");
    assert_eq!(r.rc, 0, "{:?}", r);
    assert!(r
        .out
        .starts_with("PostgreSQL Database Management System\n(also known as Postgres, formerly known as Postgres95)\n\n"));
    assert!(r
        .out
        .ends_with("PROVIDE MAINTENANCE, SUPPORT, UPDATES, ENHANCEMENTS, OR MODIFICATIONS.\n\n"));
    assert_eq!(r.out.matches("Portions Copyright").count(), 2);

    let r2 = run_full("\\copyright\n", &[], false, &[], None);
    assert_eq!(r.out, r2.out);

    let r = run("\\copyright extra\n");
    assert_eq!(r.err, "\\copyright: extra argument \"extra\" ignored\n");
}

#[test]
fn meta_encoding_show_set_and_errors() {
    let r = run("\\encoding\n");
    assert_eq!(
        (r.rc, r.out.as_str(), r.err.as_str()),
        (0, "UTF8\n", ""),
        "{:?}",
        r
    );

    let r = run("\\encoding LATIN1\n\\encoding\n\\echo :ENCODING\n");
    assert_eq!((r.rc, r.err.as_str()), (0, ""), "{:?}", r);
    assert_eq!(r.out, "LATIN1\nLATIN1\n");
    assert_eq!(
        r.queries,
        vec!["set client_encoding to 'LATIN1'".to_string()]
    );

    let r = run("\\encoding BOGUS\n\\encoding\n\\set ON_ERROR_STOP on\n\\echo after\n");
    assert_eq!(r.rc, 0, "{:?}", r);
    assert_eq!(
        r.err,
        "BOGUS: invalid encoding name or conversion procedure not found\n"
    );
    assert_eq!(r.out, "UTF8\nafter\n");
    assert_eq!(
        r.queries,
        vec!["set client_encoding to 'BOGUS'".to_string()]
    );

    let r = run("\\encoding UTF8 extra\n");
    assert_eq!(r.err, "\\encoding: extra argument \"extra\" ignored\n");
    assert_eq!(r.queries, vec!["set client_encoding to 'UTF8'".to_string()]);
}

#[test]
fn meta_errverbose_prints_saved_error_details() {
    let r = run("\\errverbose\n");
    assert_eq!(r.out, "There is no previous error.\n");

    let r = run("select error;\n\\errverbose\n");
    assert_eq!(r.rc, 0, "{:?}", r);
    let expected = concat!(
        "ERROR:  duplicate key value violates unique constraint \"foo_pkey\"\n",
        "LINE 1: select error;\n",
        "              ^\n",
        "DETAIL:  Key (id)=(1) already exists.\n",
        "HINT:  Try something else.\n",
        "CONTEXT:  PL/pgSQL function f() line 3 at SQL statement\n",
        "ERROR:  23505: duplicate key value violates unique constraint \"foo_pkey\"\n",
        "LINE 1: select error;\n",
        "              ^\n",
        "DETAIL:  Key (id)=(1) already exists.\n",
        "HINT:  Try something else.\n",
        "CONTEXT:  PL/pgSQL function f() line 3 at SQL statement\n",
        "SCHEMA NAME:  public\n",
        "TABLE NAME:  foo\n",
        "COLUMN NAME:  id\n",
        "DATATYPE NAME:  integer\n",
        "CONSTRAINT NAME:  foo_pkey\n",
        "LOCATION:  _bt_check_unique, nbtinsert.c:666\n"
    );
    assert_eq!(r.err, expected);

    // Saved error is sticky across later successful queries.
    let r = run("select error;\nselect rows;\n\\errverbose\n");
    assert!(r.err.contains("ERROR:  23505:"), "{:?}", r);
    assert!(
        r.err
            .contains("LOCATION:  _bt_check_unique, nbtinsert.c:666"),
        "{:?}",
        r
    );

    let r = run("\\errverbose extra\n");
    assert_eq!(r.out, "There is no previous error.\n");
    assert_eq!(r.err, "\\errverbose: extra argument \"extra\" ignored\n");
}

#[test]
fn meta_restrict_and_unrestrict() {
    let r = run("\\restrict k\n\\echo nope\n\\unrestrict wrong\n\\unrestrict k\n\\echo ok\n");
    assert_eq!(r.rc, 0, "{:?}", r);
    assert_eq!(r.out, "ok\n");
    assert_eq!(
        r.err,
        "backslash commands are restricted; only \\unrestrict is allowed\n\
\\unrestrict: wrong key\n"
    );

    let r = run("\\unrestrict k\n");
    assert_eq!(r.err, "\\unrestrict: not currently in restricted mode\n");
    let r = run("\\restrict\n");
    assert_eq!(r.err, "\\restrict: missing required argument\n");
    let r = run("\\restrict k extra\n");
    assert_eq!(r.err, "\\restrict: extra argument \"extra\" ignored\n");

    let r = run("\\restrict k\n\\unrestrict k;\n\\echo done\n");
    assert_eq!(
        (r.rc, r.out.as_str(), r.err.as_str()),
        (0, "done\n", ""),
        "{:?}",
        r
    );

    // Restricted mode blocks variable expansion until the right key matches.
    let r = run("\\set x 1\n\\restrict k\n\\echo :x\n\\unrestrict k\n\\echo :x\n");
    assert_eq!(r.out, "1\n");
    assert_eq!(
        r.err,
        "backslash commands are restricted; only \\unrestrict is allowed\n"
    );

    // Commands in an inactive \if branch are ignored before restriction.
    let r = run("\\if false\n\\restrict k\n\\unrestrict x\n\\endif\n\\echo done\n");
    assert_eq!(
        (r.rc, r.out.as_str(), r.err.as_str()),
        (0, "done\n", ""),
        "{:?}",
        r
    );

    let r = run("\\set ON_ERROR_STOP on\n\\restrict k\n\\echo nope\n\\echo after\n");
    assert_eq!((r.rc, r.out.as_str()), (3, ""), "{:?}", r);
}

#[test]
fn meta_ir_include_relative() {
    let dir = temp_path("ir");
    std::fs::create_dir_all(dir.join("sub")).unwrap();
    std::fs::write(
        dir.join("main.sql"),
        "\\echo main\n\\ir sub/inc.sql\n\\i sub/inc2.sql\n",
    )
    .unwrap();
    std::fs::write(dir.join("sub/inc.sql"), "\\echo inc1\n\\ir inc2.sql\n").unwrap();
    std::fs::write(dir.join("sub/inc2.sql"), "\\echo inc2\n").unwrap();

    // Relative to the current script (-f main.sql): nested \ir resolves
    // relative to sub/inc.sql's directory.
    let r = run_full("", &["-f", "main.sql"], false, &[], Some(&dir));
    assert_eq!((r.rc, r.err.as_str()), (0, ""), "{:?}", r);
    assert_eq!(r.out, "main\ninc1\ninc2\ninc2\n");

    // From stdin, relative paths resolve against cwd.
    let r = run_full(
        "\\ir sub/inc.sql\n\\i sub/inc2.sql\n",
        &[],
        false,
        &[],
        Some(&dir),
    );
    assert_eq!((r.rc, r.err.as_str()), (0, ""), "{:?}", r);
    assert_eq!(r.out, "inc1\ninc2\ninc2\n");

    let r = run_full("\\ir\n", &[], false, &[], Some(&dir));
    assert_eq!(r.err, "\\ir: missing required argument\n");
    let r = run_full("\\ir nope.sql\n", &[], false, &[], Some(&dir));
    assert_eq!(r.err, "nope.sql: No such file or directory\n");

    let r = run_full("\\ir sub/inc2.sql extra\n", &[], false, &[], Some(&dir));
    assert_eq!(r.out, "inc2\n");
    assert_eq!(r.err, "\\ir: extra argument \"extra\" ignored\n");
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn meta_sf_sv_show_definitions() {
    let r = run("\\sf f(int)\n");
    assert_eq!((r.rc, r.err.as_str()), (0, ""), "{:?}", r);
    assert_eq!(
        r.out,
        concat!(
            "CREATE OR REPLACE FUNCTION public.f(integer) RETURNS integer\n",
            " LANGUAGE sql\n",
            "AS $function$\n",
            "SELECT $1 + 1;\n",
            "$function$\n"
        )
    );
    assert_eq!(
        r.queries,
        vec![
            "SELECT 'f(int)'::pg_catalog.regprocedure::pg_catalog.oid".to_string(),
            "SELECT pg_catalog.pg_get_functiondef(12345)".to_string(),
        ]
    );

    let r = run("\\sf+ f(int);\n");
    assert_eq!((r.rc, r.err.as_str()), (0, ""), "{:?}", r);
    assert_eq!(
        r.out,
        concat!(
            "        CREATE OR REPLACE FUNCTION public.f(integer) RETURNS integer\n",
            "         LANGUAGE sql\n",
            "1       AS $function$\n",
            "2       SELECT $1 + 1;\n",
            "3       $function$\n"
        )
    );

    let r = run("\\sf\n");
    assert_eq!(r.err, "function name is required\n");
    let r = run("\\sf missing\n");
    assert_eq!(r.rc, 0, "{:?}", r);
    assert_eq!(r.err, "ERROR:  function \"missing\" does not exist\n");

    let r = run("\\sv v\n");
    assert_eq!((r.rc, r.err.as_str()), (0, ""), "{:?}", r);
    assert_eq!(r.out, "CREATE OR REPLACE VIEW public.v AS\n SELECT 1\n");
    assert_eq!(
        r.queries,
        vec![
            "SELECT 'v'::pg_catalog.regclass::pg_catalog.oid".to_string(),
            "SELECT nspname, relname, relkind, pg_catalog.pg_get_viewdef(c.oid, true), pg_catalog.array_remove(pg_catalog.array_remove(c.reloptions,'check_option=local'),'check_option=cascaded') AS reloptions, CASE WHEN 'check_option=local' = ANY (c.reloptions) THEN 'LOCAL'::text WHEN 'check_option=cascaded' = ANY (c.reloptions) THEN 'CASCADED'::text ELSE NULL END AS checkoption FROM pg_catalog.pg_class c LEFT JOIN pg_catalog.pg_namespace n ON c.relnamespace = n.oid WHERE c.oid = 12345".to_string(),
        ]
    );

    let r = run("\\sv+ v\n");
    assert_eq!(
        r.out,
        concat!(
            "1       CREATE OR REPLACE VIEW public.v AS\n",
            "2        SELECT 1\n"
        )
    );

    let r = run("\\sv opsview\n");
    assert_eq!(
        r.out,
        concat!(
            "CREATE OR REPLACE VIEW public.opsview\n",
            " WITH (security_invoker='true') AS\n",
            " SELECT a, b\n",
            "   FROM t\n",
            "  WHERE x = 1\n",
            " WITH LOCAL CHECK OPTION\n"
        )
    );

    let r = run("\\sv weird\n");
    assert_eq!(
        r.out,
        concat!(
            "CREATE OR REPLACE VIEW \"My \"\"Schema\"\"\".\"weird view\" AS\n",
            "SELECT 1\n",
            " WITH CASCADED CHECK OPTION\n"
        )
    );

    let r = run("\\sv notview\n");
    assert_eq!(r.err, "\"public.notview\" is not a view\n");
    let r = run("\\sv\n");
    assert_eq!(r.err, "view name is required\n");

    // SQL literal escaping for quotes and backslashes matches C.
    let r = run("\\sf 'a''b'(int)\n");
    assert_eq!(
        r.queries[0],
        "SELECT '''a''''b''(int)'::pg_catalog.regprocedure::pg_catalog.oid"
    );
    let r = run("\\sf a\\\\b(int)\n");
    assert_eq!(
        r.queries[0],
        "SELECT E'a\\\\\\\\b(int)'::pg_catalog.regprocedure::pg_catalog.oid"
    );

    // \sf output honours \o redirection.
    let path = temp_path("sfout");
    let script = format!("\\o {}\n\\sv v\n\\o\n", path.display());
    let r = run(&script);
    assert_eq!(
        (r.rc, r.out.as_str(), r.err.as_str()),
        (0, "", ""),
        "{:?}",
        r
    );
    assert_eq!(
        std::fs::read_to_string(&path).unwrap(),
        "CREATE OR REPLACE VIEW public.v AS\n SELECT 1\n"
    );
    let _ = std::fs::remove_file(&path);
}

#[test]
fn meta_listx_restores_expanded_and_unsupported_commands() {
    let r = run("\\lx\nselect rows;\n");
    assert_eq!((r.rc, r.err.as_str()), (0, ""), "{:?}", r);
    assert!(r.out.contains("-[ RECORD 1 ]"), "{:?}", r);
    assert!(r.out.ends_with(ROWS_ALIGNED), "{:?}", r);

    let r = run("\\listx\n");
    assert_eq!((r.rc, r.err.as_str()), (0, ""), "{:?}", r);
    assert!(r.out.contains("-[ RECORD 1 ]"), "{:?}", r);

    let r = run("\\l\n");
    assert!(!r.out.contains("-[ RECORD 1 ]"), "{:?}", r);
    assert!(r.out.contains("List of databases"), "{:?}", r);

    let r = run("\\e foo\n\\ef foo\n\\ev foo\n\\password foo\n\\dd foo\n\\dAc\n\\dl\n\\lo_foo\n\\lo_import\n\\crosstabview\n");
    assert_eq!(r.rc, 0, "{:?}", r);
    assert_eq!(r.out, "");
    assert_eq!(
        r.err,
        "\\e: not supported by this psql port yet\n\
\\ef: not supported by this psql port yet\n\
\\ev: not supported by this psql port yet\n\
\\password: not supported by this psql port yet\n\
\\dd: not supported by this psql port yet\n\
\\dAc: not supported by this psql port yet\n\
\\dl: not supported by this psql port yet\n\
\\lo_foo: not supported by this psql port yet\n\
\\lo_import: not supported by this psql port yet\n\
\\crosstabview: not supported by this psql port yet\n"
    );
}

#[test]
fn meta_false_branch_suppresses_new_commands() {
    let script = "\
\\if false\n\
\\restrict k\n\
\\unrestrict bad\n\
\\copyright\n\
\\encoding arg\n\
\\errverbose\n\
\\p\n\
\\r\n\
\\s arg\n\
\\sf whole_line\n\
\\sv whole_line\n\
\\w |/no/such/file \\else\n\
\\! true \\endif\n\
\\e arg1 arg2\n\
\\ef whole_line\n\
\\ev whole_line\n\
\\password arg\n\
\\z\n\
\\endif\n\
\\echo done\n";
    let r = run(script);
    assert_eq!(
        (r.rc, r.out.as_str(), r.err.as_str()),
        (0, "done\n", ""),
        "{:?}",
        r
    );
    assert!(r.queries.is_empty(), "{:?}", r);
}
