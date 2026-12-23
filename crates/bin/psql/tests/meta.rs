//! End-to-end tests for the \g family, \if conditionals, output redirection,
//! and the OS/env meta-commands added in W67, against a fake PG v3 server.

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
    rows: &[Vec<Option<&'static str>>],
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

fn send_error(stream: &mut TcpStream, primary: &str) -> std::io::Result<()> {
    let mut b = b"SERROR\0C42601\0M".to_vec();
    b.extend_from_slice(primary.as_bytes());
    b.extend_from_slice(b"\0\0");
    send_msg(stream, b'E', &b)
}

fn send_query_result(stream: &mut TcpStream, query: &str) -> std::io::Result<()> {
    let q = query.trim_start();
    if q.starts_with("SELECT name AS") {
        send_tuples(
            stream,
            &[("Column", 25, -1), ("Type", 25, -1)],
            &[
                vec![Some("id"), Some("integer")],
                vec![Some("nm"), Some("text")],
            ],
            "SELECT 2",
        )
    } else if q.starts_with("select meta gset two") {
        send_tuples(
            stream,
            &[("a", 23, 4), ("b", 25, -1)],
            &[vec![Some("1"), Some("x")], vec![Some("2"), Some("y")]],
            "SELECT 2",
        )
    } else if q.starts_with("select meta gset none") {
        send_tuples(stream, &[("a", 23, 4)], &[], "SELECT 0")
    } else if q.starts_with("select meta gset err") {
        send_error(stream, "boom")
    } else if q.starts_with("select meta gset special") {
        send_tuples(
            stream,
            &[("ON_ERROR_STOP", 25, -1)],
            &[vec![Some("1")]],
            "SELECT 1",
        )
    } else if q.starts_with("select meta gset one") {
        send_tuples(
            stream,
            &[("a", 23, 4), ("b", 25, -1)],
            &[vec![Some("7"), None]],
            "SELECT 1",
        )
    } else if q.starts_with("select meta gexec err") {
        send_tuples(
            stream,
            &[("q", 25, -1)],
            &[
                vec![Some("select meta error")],
                vec![Some("select meta inner1")],
            ],
            "SELECT 2",
        )
    } else if q.starts_with("select meta gexec") {
        send_tuples(
            stream,
            &[("q", 25, -1)],
            &[
                vec![Some("select meta inner1")],
                vec![None],
                vec![Some("select meta inner2")],
            ],
            "SELECT 3",
        )
    } else if q.starts_with("select meta inner1") {
        send_tuples(stream, &[("r", 25, -1)], &[vec![Some("one")]], "SELECT 1")
    } else if q.starts_with("select meta inner2") {
        send_tuples(stream, &[("r", 25, -1)], &[vec![Some("two")]], "SELECT 1")
    } else if q.starts_with("select meta error") {
        send_error(stream, "boom")
    } else {
        send_tuples(
            stream,
            &[("a", 23, 4), ("b", 25, -1)],
            &[vec![Some("1"), None], vec![Some("2"), Some("x")]],
            "SELECT 2",
        )
    }
}

fn read_query_body(body: &[u8]) -> String {
    // Parse: statement name NUL query NUL ...
    let Some(nul) = body.iter().position(|&b| b == 0) else {
        return String::new();
    };
    let rest = &body[nul + 1..];
    let end = rest.iter().position(|&b| b == 0).unwrap_or(rest.len());
    String::from_utf8_lossy(&rest[..end]).into_owned()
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

        let mut last_parse = String::new();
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
                    log2.lock().unwrap().push(q.clone());
                    if q.trim_start().starts_with("select meta error") {
                        send_error(&mut stream, "boom")?;
                    } else {
                        send_query_result(&mut stream, &q)?;
                    }
                    send_msg(&mut stream, b'Z', b"I")?;
                }
                b'P' => {
                    last_parse = read_query_body(&body);
                    log2.lock().unwrap().push(format!("PARSE {}", last_parse));
                    if last_parse.contains("bad sql") {
                        send_error(&mut stream, "parse error here")?;
                    } else {
                        send_msg(&mut stream, b'1', &[])?;
                    }
                }
                b'D' => {
                    let kind = body.first().copied().unwrap_or(b'P') as char;
                    log2.lock().unwrap().push(format!("DESCRIBE {kind}"));
                    send_msg(&mut stream, b't', &[0, 0])?;
                    if last_parse.contains("nocols") {
                        send_msg(&mut stream, b'n', &[])?;
                    } else {
                        send_msg(
                            &mut stream,
                            b'T',
                            &row_description(&[("id", 23, 4), ("nm", 25, -1)]),
                        )?;
                    }
                }
                b'S' => send_msg(&mut stream, b'Z', b"I")?,
                b'X' => return Ok(()),
                _ => {}
            }
        }
    });
    (port, log, handle)
}

#[derive(Debug)]
struct RunResult {
    rc: i32,
    out: String,
    err: String,
    log: Vec<String>,
}

fn run_meta_full(
    script: &str,
    extra_args: &[&str],
    quiet: bool,
    extra_env: &[(&str, &str)],
    cwd: Option<&std::path::Path>,
) -> RunResult {
    let (port, log, server) = start_fake_pg();
    let mut cmd = Command::new(env!("CARGO_BIN_EXE_psql"));
    cmd.args(extra_args).arg("-X");
    if quiet {
        cmd.arg("-q");
    }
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
        .env("LC_ALL", "C");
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
    let log = log.lock().unwrap().clone();
    RunResult {
        rc: out.status.code().unwrap_or(-1),
        out: String::from_utf8_lossy(&out.stdout).into_owned(),
        err: String::from_utf8_lossy(&out.stderr).into_owned(),
        log,
    }
}

fn run_meta(script: &str) -> RunResult {
    run_meta_full(script, &[], true, &[], None)
}

fn temp_path(tag: &str) -> std::path::PathBuf {
    static NEXT: AtomicUsize = AtomicUsize::new(0);
    let n = NEXT.fetch_add(1, Ordering::Relaxed);
    std::env::temp_dir().join(format!("pgrust-w67-{}-{}-{}", std::process::id(), tag, n))
}

const ROWS_ALIGNED: &str = " a | b \n---+---\n 1 | \n 2 | x\n(2 rows)\n\n";
const ROWS_EXPANDED: &str = "-[ RECORD 1 ]\na | 1\nb | \n-[ RECORD 2 ]\na | 2\nb | x\n\n";

#[test]
fn meta_g_gx_options_and_previous_query() {
    let r = run_meta("select meta rows \\g\n");
    assert_eq!((r.rc, r.err.as_str()), (0, ""), "{:?}", r);
    assert_eq!(r.out, ROWS_ALIGNED);

    let r = run_meta("select meta rows \\gx\n");
    assert_eq!((r.rc, r.err.as_str()), (0, ""), "{:?}", r);
    assert_eq!(r.out, ROWS_EXPANDED);

    let r = run_meta("select meta rows \\g (format=unaligned tuples_only=on fieldsep=,)\n");
    assert_eq!((r.rc, r.err.as_str()), (0, ""), "{:?}", r);
    assert_eq!(r.out, "1,\n2,x\n");

    let r = run_meta("select meta rows \\g (null='N U L L')\n");
    assert_eq!((r.rc, r.err.as_str()), (0, ""), "{:?}", r);
    assert!(r.out.contains(" 1 | N U L L\n"), "{:?}", r);

    // \gx forces expanded even when options turn it off; options are only
    // active for that query and are restored afterwards.
    let r = run_meta("select meta rows \\gx (expanded=off)\nselect meta rows;\n");
    assert_eq!((r.rc, r.err.as_str()), (0, ""), "{:?}", r);
    assert_eq!(r.out, format!("{ROWS_EXPANDED}{ROWS_ALIGNED}"));

    let r = run_meta("select meta rows \\g (format=csv)\nselect meta rows;\n");
    assert_eq!((r.rc, r.err.as_str()), (0, ""), "{:?}", r);
    assert_eq!(r.out, format!("a,b\n1,\n2,x\n{ROWS_ALIGNED}"));

    // \g with an empty query buffer re-executes the previous query.
    let r = run_meta("select meta rows;\n\\g\n");
    assert_eq!((r.rc, r.err.as_str()), (0, ""), "{:?}", r);
    assert_eq!(r.out, format!("{ROWS_ALIGNED}{ROWS_ALIGNED}"));

    // Bad \g options report C diagnostics, restore popt, and leave the
    // query buffer intact so it still executes at EOF.
    let r = run_meta("select meta rows \\g (format=bogus)\n");
    assert_eq!(r.rc, 0, "{:?}", r);
    assert_eq!(
        r.err,
        "\\pset: allowed formats are aligned, asciidoc, csv, html, latex, latex-longtable, troff-ms, unaligned, wrapped\n"
    );
    assert_eq!(r.out, ROWS_ALIGNED);

    let r = run_meta("select meta rows \\g (format=unaligned\n");
    assert_eq!(r.rc, 0, "{:?}", r);
    assert_eq!(r.err, "\\g: missing right parenthesis\n");
    assert_eq!(r.out, ROWS_ALIGNED);
}

#[test]
fn meta_g_file_and_extra_argument() {
    let path = temp_path("gout");
    let script = format!("select meta rows \\g {}\n\\echo done\n", path.display());
    let r = run_meta(&script);
    assert_eq!((r.rc, r.err.as_str()), (0, ""), "{:?}", r);
    assert_eq!(r.out, "done\n");
    let content = std::fs::read_to_string(&path).expect("g file");
    let _ = std::fs::remove_file(&path);
    assert_eq!(content, ROWS_ALIGNED);

    let r = run_meta("select meta rows \\g /dev/null extra\n");
    assert_eq!(r.rc, 0, "{:?}", r);
    assert_eq!(r.out, "");
    assert_eq!(r.err, "\\g: extra argument \"extra\" ignored\n");

    let missing = temp_path("missing/out");
    let script = format!("select meta rows \\g {}\n", missing.display());
    let r = run_meta(&script);
    assert_eq!(r.rc, 0, "{:?}", r);
    assert_eq!(r.out, "");
    assert_eq!(
        r.err,
        format!("{}: No such file or directory\n", missing.display())
    );
}

#[test]
fn meta_gset_sets_unsets_and_errors() {
    let r = run_meta("select meta gset one \\gset\n\\echo a=:a b=:b\n");
    assert_eq!((r.rc, r.err.as_str()), (0, ""), "{:?}", r);
    assert_eq!(r.out, "a=7 b=:b\n");

    let r = run_meta("select meta gset one \\gset p_\n\\echo :p_a :p_b\n");
    assert_eq!((r.rc, r.err.as_str()), (0, ""), "{:?}", r);
    assert_eq!(r.out, "7 :p_b\n");

    let r = run_meta("select meta gset none \\gset\n");
    assert_eq!((r.rc, r.out.as_str()), (0, ""), "{:?}", r);
    assert_eq!(r.err, "no rows returned for \\gset\n");

    let r = run_meta("select meta gset two \\gset\n");
    assert_eq!((r.rc, r.out.as_str()), (0, ""), "{:?}", r);
    assert_eq!(r.err, "more than one row returned for \\gset\n");

    let r = run_meta("select meta gset err \\gset\n");
    assert_eq!((r.rc, r.out.as_str()), (0, ""), "{:?}", r);
    assert_eq!(r.err, "ERROR:  boom\n");

    let r = run_meta("select meta gset special \\gset\n");
    assert_eq!((r.rc, r.out.as_str()), (0, ""), "{:?}", r);
    assert_eq!(
        r.err,
        "attempt to \\gset into specially treated variable \"ON_ERROR_STOP\" ignored\n"
    );

    let r = run_meta("select meta gset one \\gset -\n");
    assert_eq!(r.rc, 0, "{:?}", r);
    assert!(r.err.contains("invalid variable name: \"-a\""), "{:?}", r);
}

#[test]
fn meta_gexec_executes_each_non_null_field_and_honors_on_error_stop() {
    let r = run_meta("select meta gexec \\gexec\n");
    assert_eq!((r.rc, r.err.as_str()), (0, ""), "{:?}", r);
    let expected = "  r  \n-----\n one\n(1 row)\n\n  r  \n-----\n two\n(1 row)\n\n";
    assert_eq!(r.out, expected);

    // Without ON_ERROR_STOP a failing inner query is reported but execution
    // continues with subsequent fields.
    let r = run_meta("select meta gexec err \\gexec\n");
    assert_eq!(r.rc, 0, "{:?}", r);
    assert_eq!(r.err, "ERROR:  boom\n");
    assert!(r.out.contains(" one\n"), "{:?}", r);

    // With ON_ERROR_STOP the remaining fields are abandoned and psql exits 3.
    let r = run_meta("\\set ON_ERROR_STOP on\nselect meta gexec err \\gexec\n\\echo after\n");
    assert_eq!(r.rc, 3, "{:?}", r);
    assert_eq!(r.err, "ERROR:  boom\n");
    assert_eq!(r.out, "");
}

#[test]
fn meta_gdesc_describes_columns_without_executing() {
    let r = run_meta("select meta gdesc \\gdesc\n");
    assert_eq!((r.rc, r.err.as_str()), (0, ""), "{:?}", r);
    assert_eq!(
        r.out,
        " Column |  Type   \n--------+---------\n id     | integer\n nm     | text\n(2 rows)\n\n"
    );
    assert!(
        r.log.iter().any(|q| q == "PARSE select meta gdesc "),
        "{:?}",
        r.log
    );
    assert!(r.log.iter().any(|q| q == "DESCRIBE S"), "{:?}", r.log);
    assert!(
        r.log
            .iter()
            .any(|q| q.starts_with("SELECT name AS \"Column\"")),
        "{:?}",
        r.log
    );

    let r = run_meta("select meta gdesc nocols \\gdesc\n");
    assert_eq!((r.rc, r.err.as_str()), (0, ""), "{:?}", r);
    assert_eq!(
        r.out,
        "The command has no result, or the result has no columns.\n"
    );
    assert!(
        !r.log
            .iter()
            .any(|q| q.starts_with("SELECT name AS \"Column\"")),
        "{:?}",
        r.log
    );

    let r = run_meta("bad sql \\gdesc\n");
    assert_eq!((r.rc, r.out.as_str()), (0, ""), "{:?}", r);
    assert_eq!(r.err, "ERROR:  parse error here\n");

    let r = run_meta("select meta gdesc \\gdesc extra\n");
    assert_eq!(r.rc, 0, "{:?}", r);
    assert_eq!(r.err, "\\gdesc: extra argument \"extra\" ignored\n");
}

#[test]
fn meta_if_elif_else_endif_nested_and_errors() {
    let r = run_meta("\\if TRUE\nselect meta rows;\n\\endif\n");
    assert_eq!((r.rc, r.err.as_str()), (0, ""), "{:?}", r);
    assert_eq!(r.out, ROWS_ALIGNED);

    let r = run_meta("\\if FALSE\nselect meta rows;\n\\endif\n");
    assert_eq!(
        (r.rc, r.out.as_str(), r.err.as_str()),
        (0, "", ""),
        "{:?}",
        r
    );
    assert!(r.log.is_empty(), "{:?}", r.log);

    let r =
        run_meta("\\set x on\n\\if :x\nselect meta rows;\n\\else\nselect meta error;\n\\endif\n");
    assert_eq!((r.rc, r.err.as_str()), (0, ""), "{:?}", r);
    assert_eq!(r.out, ROWS_ALIGNED);

    let r = run_meta(
        "\\if false\nselect meta error;\n\\elif true\nselect meta rows;\n\\else\nselect meta error;\n\\endif\n",
    );
    assert_eq!((r.rc, r.err.as_str()), (0, ""), "{:?}", r);
    assert_eq!(r.out, ROWS_ALIGNED);

    let r = run_meta(
        "\\if false\n\\if true\nselect meta error;\n\\else\nselect meta error;\n\\endif\n\\elif true\nselect meta rows;\n\\else\nselect meta error;\n\\endif\n",
    );
    assert_eq!((r.rc, r.err.as_str()), (0, ""), "{:?}", r);
    assert_eq!(r.out, ROWS_ALIGNED);

    // Inactive branches suppress SQL, meta commands, and :var expansion.
    let r = run_meta(
        "\\set x foo\n\\if false\n\\pset bogus x\n\\echo hidden\nselect meta rows;\n\\else\n\\echo :x\n\\endif\n",
    );
    assert_eq!((r.rc, r.err.as_str()), (0, ""), "{:?}", r);
    assert_eq!(r.out, "foo\n");

    let r = run_meta("\\if maybe\nselect meta rows;\n\\endif\n");
    assert_eq!((r.rc, r.out.as_str()), (0, ""), "{:?}", r);
    assert_eq!(
        r.err,
        "unrecognized value \"maybe\" for \"\\if expression\": Boolean expected\n"
    );

    for (script, msg) in [
        ("\\elif true\n", "\\elif: no matching \\if\n"),
        ("\\else\n", "\\else: no matching \\if\n"),
        ("\\endif\n", "\\endif: no matching \\if\n"),
        (
            "\\if true\n\\else\n\\elif true\n\\endif\n",
            "\\elif: cannot occur after \\else\n",
        ),
        (
            "\\if true\n\\else\n\\else\n\\endif\n",
            "\\else: cannot occur after \\else\n",
        ),
    ] {
        let r = run_meta(script);
        assert_eq!((r.rc, r.out.as_str()), (0, ""), "{script}: {:?}", r);
        assert_eq!(r.err, msg, "{script}");
    }

    let r = run_meta("\\if true\nselect meta rows;\n");
    assert_eq!(r.rc, 0, "{:?}", r);
    assert_eq!(r.out, ROWS_ALIGNED);
    assert_eq!(r.err, "reached EOF without finding closing \\endif(s)\n");

    // Query text accumulated in a false branch is discarded, while text
    // from the active branch is kept intact.
    let r = run_meta("\\if false\nselect meta bad\n\\else\nselect meta rows\n\\endif\n;\n");
    assert_eq!((r.rc, r.err.as_str()), (0, ""), "{:?}", r);
    assert_eq!(r.out, ROWS_ALIGNED);
    assert_eq!(r.log.len(), 1, "{:?}", r.log);
    assert!(r.log[0].contains("select meta rows"), "{:?}", r.log);
}

#[test]
fn meta_output_redirection_qecho_and_warn() {
    let path = temp_path("oout");
    let script = format!(
        "\\o {}\nselect meta rows;\n\\qecho hello world\n\\qecho -n no_nl\n\\o\nselect meta rows;\n",
        path.display()
    );
    let r = run_meta(&script);
    assert_eq!((r.rc, r.err.as_str()), (0, ""), "{:?}", r);
    assert_eq!(r.out, ROWS_ALIGNED);
    let content = std::fs::read_to_string(&path).expect("o file");
    let _ = std::fs::remove_file(&path);
    assert_eq!(content, format!("{ROWS_ALIGNED}hello world\nno_nl"));

    // \o with no argument restores stdout; failed open keeps stdout.
    let r = run_meta("\\o /nonexistent-dir-w67/out\n\\echo hi\n");
    assert_eq!((r.rc, r.out.as_str()), (0, "hi\n"), "{:?}", r);
    assert_eq!(
        r.err,
        "/nonexistent-dir-w67/out: No such file or directory\n"
    );

    // \qecho and \warn quoting/newline rules, including a quoted -n.
    let r = run_meta("\\qecho\n\\qecho '-n' quoted\n\\warn warn text\n\\warn -n wn\n");
    assert_eq!(r.rc, 0, "{:?}", r);
    assert_eq!(r.out, "\n-n quoted\n");
    assert_eq!(r.err, "warn text\nwn");

    // Trailing unquoted semicolons are stripped from \o filenames.
    let path = temp_path("osemi");
    let script = format!("\\o {};\nselect meta rows;\n\\o\n", path.display());
    let r = run_meta(&script);
    assert_eq!((r.rc, r.err.as_str()), (0, ""), "{:?}", r);
    let content = std::fs::read_to_string(&path).expect("o semi file");
    let _ = std::fs::remove_file(&path);
    assert_eq!(content, ROWS_ALIGNED);
}

#[cfg(unix)]
#[test]
fn meta_o_and_g_pipes() {
    let path = temp_path("pipe");
    let gpath = temp_path("gpipe");
    let script = format!(
        "\\o |cat > {}\nselect meta rows;\n\\o\nselect meta rows \\g |cat > {}\n\\echo done\n",
        path.display(),
        gpath.display()
    );
    let r = run_meta(&script);
    assert_eq!((r.rc, r.err.as_str()), (0, ""), "{:?}", r);
    assert_eq!(r.out, "done\n");
    let a = std::fs::read_to_string(&path).expect("o pipe file");
    let b = std::fs::read_to_string(&gpath).expect("g pipe file");
    let _ = std::fs::remove_file(&path);
    let _ = std::fs::remove_file(&gpath);
    assert_eq!(a, ROWS_ALIGNED);
    assert_eq!(b, ROWS_ALIGNED);
}

#[test]
fn meta_os_commands_getenv_setenv_cd_and_shell() {
    let r = run_meta_full(
        "\\getenv v W67_META_VAR\n\\echo v=:v\n\\setenv W67_SET foo\n\\getenv f W67_SET\n\\echo f=:f\n\\setenv W67_SET\n\\getenv f2 W67_SET\n\\echo f2=:f2\n",
        &[],
        true,
        &[("W67_META_VAR", "hello")],
        None,
    );
    assert_eq!((r.rc, r.err.as_str()), (0, ""), "{:?}", r);
    assert_eq!(r.out, "v=hello\nf=foo\nf2=:f2\n");

    for (script, msg) in [
        ("\\getenv\n", "\\getenv: missing required argument\n"),
        ("\\setenv\n", "\\setenv: missing required argument\n"),
        (
            "\\setenv A=B c\n",
            "\\setenv: environment variable name must not contain \"=\"\n",
        ),
        (
            "\\cd /nonexistent-dir-w67-xyz\n",
            "\\cd: could not change directory to \"/nonexistent-dir-w67-xyz\": No such file or directory\n",
        ),
    ] {
        let r = run_meta(script);
        assert_eq!((r.rc, r.out.as_str()), (0, ""), "{script}: {:?}", r);
        assert_eq!(r.err, msg, "{script}");
    }

    let r = run_meta_full(
        "\\getenv v NOPE_UNSET_W67\n\\echo v=:v\n",
        &[],
        true,
        &[],
        None,
    );
    assert_eq!((r.rc, r.err.as_str()), (0, ""), "{:?}", r);
    assert_eq!(r.out, "v=:v\n");

    // \cd changes the directory used by later relative output files.
    let dir = temp_path("cddir");
    std::fs::create_dir_all(&dir).expect("mkdir");
    let r = run_meta_full(
        "\\cd\n\\cd /tmp\n\\o w67-cd-relative-out\nselect meta rows;\n\\o\n",
        &[],
        true,
        &[("HOME", "/tmp")],
        Some(&dir),
    );
    assert_eq!((r.rc, r.err.as_str()), (0, ""), "{:?}", r);
    let rel = std::path::Path::new("/tmp").join("w67-cd-relative-out");
    let content = std::fs::read_to_string(&rel).expect("relative out");
    let _ = std::fs::remove_file(&rel);
    assert_eq!(content, ROWS_ALIGNED);
    let _ = std::fs::remove_dir(&dir);

    #[cfg(unix)]
    {
        let r = run_meta(
            "\\! echo shellhi\n\\! sh -c 'exit 3'\n\\echo :SHELL_ERROR: :SHELL_EXIT_CODE\n",
        );
        assert_eq!(r.rc, 0, "{:?}", r);
        assert_eq!(r.out, "shellhi\ntrue: 3\n");
        assert_eq!(r.err, "");
    }
}
