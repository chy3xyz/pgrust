//! End-to-end tests for \copy, bounded \watch, \prompt, \h, result
//! variables, and CLI -o/--output against a fake PG v3 wire server that
//! implements simple queries and COPY IN/OUT framing.

use std::io::{Read, Write};
use std::net::{TcpListener, TcpStream};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::thread::JoinHandle;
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

fn send_error(stream: &mut TcpStream, code: &str, primary: &str) -> std::io::Result<()> {
    let mut b = b"SERROR\0C".to_vec();
    b.extend_from_slice(code.as_bytes());
    b.push(0);
    b.push(b'M');
    b.extend_from_slice(primary.as_bytes());
    b.extend_from_slice(b"\0\0");
    send_msg(stream, b'E', &b)
}

fn read_msg(stream: &mut TcpStream) -> std::io::Result<(u8, Vec<u8>)> {
    let mut t = [0u8; 1];
    stream.read_exact(&mut t)?;
    let mut hdr = [0u8; 4];
    stream.read_exact(&mut hdr)?;
    let len = u32::from_be_bytes(hdr) as usize;
    let mut body = vec![0u8; len.saturating_sub(4)];
    stream.read_exact(&mut body)?;
    Ok((t[0], body))
}

#[derive(Default)]
struct ServerLog {
    queries: Vec<String>,
    copies: Vec<Vec<u8>>,
}

fn copy_response_body() -> Vec<u8> {
    // overall format 0 (text), 1 column, column format 0 (text)
    vec![0, 0, 1, 0, 0]
}

fn handle_conn(mut stream: TcpStream, log: Arc<Mutex<ServerLog>>) -> std::io::Result<()> {
    // Startup packet.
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
        ("server_version", "18.7"),
        ("standard_conforming_strings", "on"),
        ("is_superuser", "off"),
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

    loop {
        let (t, body) = match read_msg(&mut stream) {
            Ok(m) => m,
            Err(e) if e.kind() == std::io::ErrorKind::UnexpectedEof => return Ok(()),
            Err(e) => return Err(e),
        };
        match t {
            b'Q' => {
                let q = String::from_utf8_lossy(&body[..body.len().saturating_sub(1)]).into_owned();
                log.lock().unwrap().queries.push(q.clone());
                let low = q.trim().to_ascii_lowercase();
                let low = low.trim_end_matches(';').trim_end().to_string();
                if low.is_empty() {
                    send_msg(&mut stream, b'I', &[])?;
                } else if low.starts_with("copy") && low.contains(" from stdin") {
                    if low.contains("bad") {
                        send_error(&mut stream, "42P01", "boom")?;
                    } else {
                        send_msg(&mut stream, b'G', &copy_response_body())?;
                        let mut data = Vec::new();
                        let mut failed = false;
                        loop {
                            let (mt, mb) = read_msg(&mut stream)?;
                            match mt {
                                b'd' => data.extend_from_slice(&mb),
                                b'c' => break,
                                b'f' => {
                                    failed = true;
                                    break;
                                }
                                _ => {}
                            }
                        }
                        log.lock().unwrap().copies.push(data.clone());
                        if failed {
                            send_error(&mut stream, "57014", "COPY failed")?;
                        } else {
                            let n = String::from_utf8_lossy(&data).lines().count();
                            let mut c = format!("COPY {n}").into_bytes();
                            c.push(0);
                            send_msg(&mut stream, b'C', &c)?;
                        }
                    }
                } else if low.starts_with("copy") && low.contains(" to stdout") {
                    if low.contains("bad") {
                        send_error(&mut stream, "42P01", "boom")?;
                    } else {
                        send_msg(&mut stream, b'H', &copy_response_body())?;
                        send_msg(&mut stream, b'd', b"1\tone\n")?;
                        send_msg(&mut stream, b'd', b"2\ttwo\n")?;
                        send_msg(&mut stream, b'c', &[])?;
                        send_msg(&mut stream, b'C', b"COPY 2\0")?;
                    }
                } else if low.starts_with("select rows") {
                    send_tuples(
                        &mut stream,
                        &[("a", 23, 4), ("b", 25, -1)],
                        &[vec![Some("1"), None], vec![Some("2"), Some("x")]],
                        "SELECT 2",
                    )?;
                } else if low.starts_with("select error") {
                    send_error(&mut stream, "42P01", "boom")?;
                } else if low.starts_with("insert") {
                    send_msg(&mut stream, b'C', b"INSERT 0 3\0")?;
                } else {
                    let mut c = b"OK\0".to_vec();
                    c.splice(0..0, std::iter::empty());
                    send_msg(&mut stream, b'C', &c)?;
                }
                send_msg(&mut stream, b'Z', b"I")?;
            }
            b'X' => return Ok(()),
            _ => {}
        }
    }
}

#[derive(Debug)]
pub struct RunResult {
    pub rc: i32,
    pub out: String,
    pub err: String,
    pub queries: Vec<String>,
    pub copies: Vec<Vec<u8>>,
}

fn start_fake_pg() -> (
    String,
    Arc<Mutex<ServerLog>>,
    JoinHandle<std::io::Result<()>>,
) {
    let listener = TcpListener::bind("127.0.0.1:0").expect("bind fake server");
    let port = listener.local_addr().unwrap().port().to_string();
    listener.set_nonblocking(true).expect("nonblocking");
    let log = Arc::new(Mutex::new(ServerLog::default()));
    let log2 = Arc::clone(&log);
    let handle = std::thread::spawn(move || {
        let deadline = Instant::now() + Duration::from_secs(10);
        let stream = loop {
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
        handle_conn(stream, log2)
    });
    (port, log, handle)
}

fn run_psql(
    stdin_data: Option<&[u8]>,
    args: &[&str],
    extra_env: &[(&str, &str)],
    cwd: Option<&Path>,
) -> RunResult {
    let (port, log, server) = start_fake_pg();
    let mut cmd = Command::new(env!("CARGO_BIN_EXE_psql"));
    cmd.args(args).arg("-X").args([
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
    if let Some(data) = stdin_data {
        child
            .stdin
            .take()
            .unwrap()
            .write_all(data)
            .expect("write stdin");
    } else {
        drop(child.stdin.take());
    }
    let out = child.wait_with_output().expect("wait psql");
    server
        .join()
        .expect("fake server thread")
        .expect("fake server");
    let log = log.lock().unwrap();
    RunResult {
        rc: out.status.code().unwrap_or(-1),
        out: String::from_utf8_lossy(&out.stdout).into_owned(),
        err: String::from_utf8_lossy(&out.stderr).into_owned(),
        queries: log.queries.clone(),
        copies: log.copies.clone(),
    }
}

fn script_run(script: &str) -> RunResult {
    run_psql(Some(script.as_bytes()), &["-q"], &[], None)
}

fn temp_path(tag: &str) -> PathBuf {
    static NEXT: AtomicUsize = AtomicUsize::new(0);
    let n = NEXT.fetch_add(1, Ordering::Relaxed);
    std::env::temp_dir().join(format!("pgrust-w75-{}-{}-{}", std::process::id(), tag, n))
}

const ROWS_ALIGNED: &str = " a | b \n---+---\n 1 | \n 2 | x\n(2 rows)\n\n";
const COPY_OUT: &str = "1\tone\n2\ttwo\n";

#[test]
fn copy_to_stdout_file_pstdout_and_status_suppression() {
    let r = script_run("\\copy t to stdout\n\\echo after\n");
    assert_eq!((r.rc, r.err.as_str()), (0, ""), "{:?}", r.out);
    assert_eq!(r.out, format!("{COPY_OUT}after\n"));
    assert_eq!(r.queries, vec!["COPY  t TO STDOUT "]);

    let path = temp_path("copyout");
    let script = format!("\\copy t to {}\n\\echo after\n", path.display());
    let r = run_psql(Some(script.as_bytes()), &[], &[], None);
    assert_eq!((r.rc, r.err.as_str()), (0, ""), "{:?}", r.out);
    // File target is not queryFout, so the command tag is printed.
    assert_eq!(r.out, "COPY 2\nafter\n");
    assert_eq!(std::fs::read_to_string(&path).unwrap(), COPY_OUT);
    let _ = std::fs::remove_file(&path);

    // With -o FILE: pstdout data reaches process stdout but its status goes
    // to the query output file; stdout target data+status both go to \o and
    // the status is suppressed because copystream == queryFout.
    let o = temp_path("copy_o");
    let script = "\\copy t to pstdout\n\\copy t to stdout\n\\echo after\n";
    let r = run_psql(
        Some(script.as_bytes()),
        &["-o", o.to_str().unwrap()],
        &[],
        None,
    );
    assert_eq!((r.rc, r.err.as_str()), (0, ""), "{:?}", r.out);
    assert_eq!(r.out, format!("{COPY_OUT}after\n"));
    assert_eq!(
        std::fs::read_to_string(&o).unwrap(),
        format!("COPY 2\n{COPY_OUT}")
    );
    let _ = std::fs::remove_file(&o);
}

#[test]
fn copy_from_stdin_file_pstdin_and_options() {
    // Inline stdin on the command source; query options preserved verbatim.
    let r = run_psql(
        Some(b"\\copy t from stdin with (format csv)\n1,x\n2,y\n\\.\n\\echo after\n"),
        &[],
        &[],
        None,
    );
    assert_eq!((r.rc, r.err.as_str()), (0, ""), "{:?}", r.out);
    assert_eq!(r.out, "COPY 2\nafter\n");
    assert_eq!(r.queries, vec!["COPY  t FROM STDIN with (format csv)"]);
    assert_eq!(r.copies, vec![b"1,x\n2,y\n".to_vec()]);

    // Local file source.
    let path = temp_path("copyin");
    std::fs::write(&path, b"a\t1\nb\t2\n").unwrap();
    let script = format!("\\copy t from '{}'\n\\echo done\n", path.display());
    let r = run_psql(Some(script.as_bytes()), &[], &[], None);
    assert_eq!((r.rc, r.err.as_str()), (0, ""), "{:?}", r.out);
    assert_eq!(r.out, "COPY 2\ndone\n");
    assert_eq!(r.copies, vec![b"a\t1\nb\t2\n".to_vec()]);
    let _ = std::fs::remove_file(&path);

    // pstdin reads process stdin, independent of a -f script.
    let script_path = temp_path("copy_pstdin");
    std::fs::write(&script_path, b"\\copy t from pstdin\n\\echo done\n").unwrap();
    let r = run_psql(
        Some(b"x\t9\n"),
        &["-q", "-f", script_path.to_str().unwrap()],
        &[],
        None,
    );
    assert_eq!((r.rc, r.err.as_str()), (0, ""), "{:?}", r.out);
    assert_eq!(r.out, "done\n");
    assert_eq!(r.copies, vec![b"x\t9\n".to_vec()]);
    let _ = std::fs::remove_file(&script_path);

    // Error before COPY_IN: inline data is discarded from the command source.
    let r = script_run("\\copy bad from stdin\nignored line\n\\.\n\\echo after\n");
    assert_eq!((r.rc, r.out.as_str()), (0, "after\n"), "{:?}", r);
    assert_eq!(r.err, "ERROR:  boom\n");
    assert!(r.copies.is_empty());

    // Missing file / directory / parse errors are reported without aborting.
    let r = script_run("\\copy t from /nonexistent-dir-w75/nope\n\\echo after\n");
    assert_eq!(r.rc, 0, "{:?}", r);
    assert_eq!(r.out, "after\n");
    assert_eq!(
        r.err,
        "/nonexistent-dir-w75/nope: No such file or directory\n"
    );
    let dir = temp_path("copydir");
    std::fs::create_dir_all(&dir).unwrap();
    let script = format!("\\copy t from {}\n", dir.display());
    let r = script_run(&script);
    assert_eq!(r.rc, 0, "{:?}", r);
    assert_eq!(
        r.err,
        format!("{}: cannot copy from/to a directory\n", dir.display())
    );
    let _ = std::fs::remove_dir(&dir);
    let r = script_run("\\copy\n\\copy t\n\\copy t bogus x\n");
    assert_eq!(r.rc, 0, "{:?}", r);
    assert_eq!(
        r.err,
        "\\copy: arguments required\n\\copy: parse error at end of line\n\\copy: parse error at \"bogus\"\n"
    );
    assert!(r.queries.is_empty());
}

#[cfg(unix)]
#[test]
fn copy_program_from_to_and_shell_status() {
    let out_path = temp_path("copyprogout");
    let script = format!(
        "\\copy t from program 'printf \"a\\t1\\n\"'\n\\copy t to program 'cat > {}'\n\\echo done\n",
        out_path.display()
    );
    let r = run_psql(Some(script.as_bytes()), &[], &[], None);
    assert_eq!((r.rc, r.err.as_str()), (0, ""), "{:?}", r.out);
    assert_eq!(r.out, "COPY 1\nCOPY 2\ndone\n");
    assert_eq!(r.copies, vec![b"a\t1\n".to_vec()]);
    assert_eq!(std::fs::read_to_string(&out_path).unwrap(), COPY_OUT);
    let _ = std::fs::remove_file(&out_path);

    let r = run_psql(
        Some(b"\\copy t from program 'exit 3'\n\\echo :ERROR :SHELL_ERROR :SHELL_EXIT_CODE\n"),
        &[],
        &[],
        None,
    );
    assert_eq!(r.rc, 0, "{:?}", r);
    assert_eq!(r.out, "COPY 0\nfalse true 3\n");
    assert_eq!(r.err, "exit 3: child process exited with exit code 3\n");
}

#[test]
fn watch_bounded_count_interval_min_rows_title_and_previous_query() {
    let r = script_run("select rows \\watch c=2 i=0\n");
    assert_eq!((r.rc, r.err.as_str()), (0, ""), "{:?}", r.out);
    assert_eq!(r.queries.len(), 2, "{:?}", r.queries);
    assert!(r.queries.iter().all(|q| q == "select rows "));
    assert_eq!(r.out.matches(ROWS_ALIGNED).count(), 2, "{:?}", r.out);
    assert_eq!(
        r.out.lines().filter(|l| l.ends_with(" (every 0s)")).count(),
        2,
        "{:?}",
        r.out
    );
    assert!(r.out.ends_with("(2 rows)\n\n\n"), "{:?}", r.out);

    // User title is prefixed with a tab; WATCH_INTERVAL sets default sleep.
    let r = script_run("\\pset title 'My Title'\nselect rows \\watch c=1 i=0\n");
    assert_eq!((r.rc, r.err.as_str()), (0, ""), "{:?}", r.out);
    assert!(
        r.out.starts_with("My Title\t") && r.out.contains(" (every 0s)\n"),
        "{:?}",
        r.out
    );

    let r = script_run("\\set WATCH_INTERVAL 0.25\nselect rows \\watch c=1\n");
    assert_eq!((r.rc, r.err.as_str()), (0, ""), "{:?}", r.out);
    assert!(
        r.out.lines().any(|l| l.ends_with(" (every 0.25s)")),
        "{:?}",
        r.out
    );

    // min_rows stops when the returned row count is below the threshold;
    // equal rows continue to the iteration count.
    let r = script_run("select rows \\watch c=5 i=0 m=3\n");
    assert_eq!((r.rc, r.err.as_str()), (0, ""), "{:?}", r.out);
    assert_eq!(r.queries.len(), 1, "{:?}", r.queries);
    assert_eq!(r.out.matches(ROWS_ALIGNED).count(), 1, "{:?}", r.out);

    let r = script_run("select rows \\watch c=2 i=0 m=2\n");
    assert_eq!((r.rc, r.err.as_str()), (0, ""), "{:?}", r.out);
    assert_eq!(r.queries.len(), 2, "{:?}", r.queries);

    // Empty query buffer recalls the previous query.
    let r = script_run("select rows;\n\\watch c=1 i=0\n");
    assert_eq!((r.rc, r.err.as_str()), (0, ""), "{:?}", r.out);
    assert_eq!(r.queries.len(), 2, "{:?}", r.queries);
    assert_eq!(r.out.matches(ROWS_ALIGNED).count(), 2, "{:?}", r.out);
    assert!(r.out.contains(" (every 0s)\n"), "{:?}", r.out);

    // Error stops the watch after one query; an empty query is an error.
    let r = script_run("select error \\watch c=2 i=0\n\\echo after\n");
    assert_eq!(r.rc, 0, "{:?}", r);
    assert_eq!(r.err, "ERROR:  boom\n");
    assert_eq!(r.queries.len(), 1, "{:?}", r.queries);
    assert!(r.out.ends_with("after\n"), "{:?}", r.out);

    let r = script_run("\\watch c=1 i=0\n");
    assert_eq!((r.rc, r.out.as_str()), (0, ""), "{:?}", r);
    assert_eq!(r.err, "\\watch cannot be used with an empty query\n");
    assert!(r.queries.is_empty());
}

#[test]
fn watch_argument_errors_match_c_messages() {
    let r = script_run(
        "\\watch i=-1\n\\watch i=abc\n\\watch c=0\n\\watch c=abc\n\\watch m=0\n\\watch m=x\n\\watch x=1\n\\watch i=1 i=2\n\\watch c=1 c=2\n\\watch m=1 m=2\n\\watch 1 2\n",
    );
    assert_eq!((r.rc, r.out.as_str()), (0, ""), "{:?}", r);
    assert_eq!(
        r.err,
        "\\watch: incorrect interval value \"-1\"\n\
\\watch: incorrect interval value \"abc\"\n\
\\watch: incorrect iteration count \"0\"\n\
\\watch: incorrect iteration count \"abc\"\n\
\\watch: incorrect minimum row count \"0\"\n\
\\watch: incorrect minimum row count \"x\"\n\
\\watch: unrecognized parameter \"x=1\"\n\
\\watch: interval value is specified more than once\n\
\\watch: iteration count is specified more than once\n\
\\watch: minimum row count specified more than once\n\
\\watch: interval value is specified more than once\n"
    );
    assert!(r.queries.is_empty());
}

#[test]
fn prompt_reads_piped_stdin_for_file_scripts_stdin_files_and_errors() {
    // -f script: prompt text goes to stdout, values come from piped stdin.
    let script_path = temp_path("prompt");
    std::fs::write(
        &script_path,
        b"\\prompt 'Enter value: ' v\n\\echo v=:v\n\\prompt v2\n\\echo v2=:v2\n",
    )
    .unwrap();
    let r = run_psql(
        Some(b"line1\nline2\n"),
        &["-q", "-f", script_path.to_str().unwrap()],
        &[],
        None,
    );
    assert_eq!((r.rc, r.err.as_str()), (0, ""), "{:?}", r.out);
    assert_eq!(r.out, "Enter value: v=line1\nv2=line2\n");
    let _ = std::fs::remove_file(&script_path);

    // -f - sets inputfile to "<stdin>", so prompt reads from that same stdin.
    let r = run_psql(
        Some(b"\\prompt 'P: ' v\nvalue\n\\echo v=:v\n"),
        &["-q", "-f", "-"],
        &[],
        None,
    );
    assert_eq!((r.rc, r.err.as_str()), (0, ""), "{:?}", r.out);
    assert_eq!(r.out, "P: v=value\n");

    // EOF in the file-script path is a hard \prompt error.
    let eof_path = temp_path("prompt_eof");
    std::fs::write(&eof_path, b"\\prompt 'P: ' v\n").unwrap();
    let r = run_psql(
        Some(b""),
        &["-q", "-f", eof_path.to_str().unwrap()],
        &[],
        None,
    );
    assert_eq!(r.rc, 0, "{:?}", r);
    assert_eq!(r.out, "P: ");
    assert_eq!(r.err, "\\prompt: could not read value for variable\n");
    let _ = std::fs::remove_file(&eof_path);

    // Missing argument / invalid name / extra argument diagnostics.
    let r = script_run("\\prompt\n");
    assert_eq!(r.rc, 0, "{:?}", r);
    assert_eq!(r.err, "\\prompt: missing required argument\n");

    let bad_path = temp_path("prompt_bad");
    std::fs::write(&bad_path, b"\\prompt 'X: ' -bad\n").unwrap();
    let r = run_psql(
        Some(b"val\n"),
        &["-q", "-f", bad_path.to_str().unwrap()],
        &[],
        None,
    );
    assert_eq!(r.rc, 0, "{:?}", r);
    assert_eq!(r.out, "X: ");
    assert_eq!(r.err, "invalid variable name: \"-bad\"\n");
    let _ = std::fs::remove_file(&bad_path);

    let extra_path = temp_path("prompt_extra");
    std::fs::write(&extra_path, b"\\prompt a b c\n\\echo b=:b\n").unwrap();
    let r = run_psql(
        Some(b"val\n"),
        &["-q", "-f", extra_path.to_str().unwrap()],
        &[],
        None,
    );
    assert_eq!(r.rc, 0, "{:?}", r);
    assert_eq!(r.out, "ab=val\n");
    assert_eq!(r.err, "\\prompt: extra argument \"c\" ignored\n");
    let _ = std::fs::remove_file(&extra_path);
}

#[test]
fn result_variables_track_results_errors_and_copy() {
    let r = script_run(
        "\\echo pre=:ERROR :SQLSTATE :ROW_COUNT :LASTOID :LAST_ERROR_SQLSTATE\n\
select rows;\n\
\\echo sel=:ERROR :SQLSTATE :ROW_COUNT :LASTOID\n\
select error;\n\
\\echo err=:ERROR :SQLSTATE :ROW_COUNT :LASTOID :LAST_ERROR_SQLSTATE :LAST_ERROR_MESSAGE\n\
insert into t values (1);\n\
\\echo ins=:ERROR :SQLSTATE :ROW_COUNT :LASTOID\n\
;\n\
\\echo empty=:ERROR :SQLSTATE :ROW_COUNT :LASTOID\n",
    );
    assert_eq!((r.rc, r.err.as_str()), (0, "ERROR:  boom\n"), "{:?}", r.out);
    assert_eq!(
        r.out,
        format!(
            "pre=:ERROR :SQLSTATE :ROW_COUNT :LASTOID 00000\n\
{ROWS_ALIGNED}sel=false 00000 2 :LASTOID\n\
err=true 42P01 0 :LASTOID 42P01 boom\n\
ins=false 00000 3 0\n\
empty=false 00000 0 0\n"
        )
    );

    // Last outcome wins; LAST_ERROR_* remains from the error result.
    let r = script_run(
        "select error;\nselect rows;\n\\echo multi=:ERROR :SQLSTATE :ROW_COUNT :LASTOID :LAST_ERROR_SQLSTATE :LAST_ERROR_MESSAGE\n",
    );
    assert_eq!(r.rc, 0, "{:?}", r);
    assert_eq!(
        r.out,
        format!("{ROWS_ALIGNED}multi=false 00000 2 :LASTOID 42P01 boom\n")
    );
    assert_eq!(r.err, "ERROR:  boom\n");

    // A suppressed COPY TO STDOUT status leaves ROW_COUNT at 0; COPY FROM
    // reports the copied row count and LASTOID 0.
    let r = script_run(
        "\\copy t from stdin\n1\tx\n2\ty\n\\.\n\\echo from=:ERROR :SQLSTATE :ROW_COUNT :LASTOID\n\\copy t to stdout\n\\echo to=:ERROR :SQLSTATE :ROW_COUNT :LASTOID\n",
    );
    assert_eq!(r.rc, 0, "{:?}", r);
    assert_eq!(
        r.out,
        format!("from=false 00000 2 0\n{COPY_OUT}to=false 00000 0 0\n")
    );
    assert_eq!(r.err, "");
}

#[test]
fn cli_output_redirection_file_pipe_and_override() {
    let path = temp_path("cli_o");
    let r = run_psql(
        Some(b"select rows;\n\\echo after\n"),
        &["-q", "-o", path.to_str().unwrap()],
        &[],
        None,
    );
    assert_eq!((r.rc, r.err.as_str()), (0, ""), "{:?}", r.out);
    assert_eq!(r.out, "after\n");
    assert_eq!(std::fs::read_to_string(&path).unwrap(), ROWS_ALIGNED);
    let _ = std::fs::remove_file(&path);

    // Empty -o selects stdout; a later \o overrides -o.
    let path2 = temp_path("cli_o2");
    let r = run_psql(Some(b"select rows;\n"), &["-q", "-o", ""], &[], None);
    assert_eq!((r.rc, r.err.as_str()), (0, ""), "{:?}", r.out);
    assert_eq!(r.out, ROWS_ALIGNED);

    let script = format!(
        "\\o {}\nselect rows;\n\\qecho in-file\n\\o\nselect rows;\n",
        path2.display()
    );
    let r = run_psql(
        Some(script.as_bytes()),
        &["-q", "-o", path2.to_str().unwrap()],
        &[],
        None,
    );
    assert_eq!((r.rc, r.err.as_str()), (0, ""), "{:?}", r.out);
    assert_eq!(r.out, ROWS_ALIGNED);
    assert_eq!(
        std::fs::read_to_string(&path2).unwrap(),
        format!("{ROWS_ALIGNED}in-file\n")
    );
    let _ = std::fs::remove_file(&path2);

    #[cfg(unix)]
    {
        let pipe_path = temp_path("cli_opipe");
        let pipe_arg = format!("|cat > {}", pipe_path.display());
        let r = run_psql(
            Some(b"select rows;\n\\echo after\n"),
            &["-q", "-o", &pipe_arg],
            &[],
            None,
        );
        assert_eq!((r.rc, r.err.as_str()), (0, ""), "{:?}", r.out);
        assert_eq!(r.out, "after\n");
        assert_eq!(std::fs::read_to_string(&pipe_path).unwrap(), ROWS_ALIGNED);
        let _ = std::fs::remove_file(&pipe_path);
    }
}

#[test]
fn cli_output_open_failure_exits_before_connecting() {
    let out = Command::new(env!("CARGO_BIN_EXE_psql"))
        .args([
            "-X",
            "-o",
            "/nonexistent-dir-w75/out",
            "-h",
            "/nonexistent-w75-socket-dir",
            "-p",
            "1",
            "-d",
            "postgres",
        ])
        .env("PSQL_INTERACTIVE", "0")
        .output()
        .expect("run psql");
    assert_eq!(out.status.code(), Some(1));
    assert_eq!(
        String::from_utf8_lossy(&out.stderr),
        "psql: error: /nonexistent-dir-w75/out: No such file or directory\n"
    );
    assert!(out.stdout.is_empty());
}

#[test]
fn help_command_lists_and_answers_topics() {
    let all = run_psql(None, &["-c", "\\h"], &[], None);
    assert_eq!((all.rc, all.err.as_str()), (0, ""), "{:?}", all.out);
    assert!(all.out.starts_with("Available help:\n"));
    assert!(all.out.contains("  SELECT"), "{:?}", all.out);

    let sel = run_psql(None, &["-c", "\\h SELECT"], &[], None);
    assert_eq!((sel.rc, sel.err.as_str()), (0, ""), "{:?}", sel.out);
    assert!(sel.out.starts_with("Command:     SELECT\n"));
    assert!(sel
        .out
        .ends_with("URL: https://www.postgresql.org/docs/18/sql-select.html\n\n"));

    let copy = run_psql(None, &["-c", "\\h copy;"], &[], None);
    assert_eq!((copy.rc, copy.err.as_str()), (0, ""), "{:?}", copy.out);
    assert!(copy.out.starts_with("Command:     COPY\n"));

    let bogus = run_psql(None, &["-c", "\\h bogusxyz"], &[], None);
    assert_eq!((bogus.rc, bogus.err.as_str()), (0, ""), "{:?}", bogus.out);
    assert_eq!(
        bogus.out,
        "No help available for \"bogusxyz\".\nTry \\h with no arguments to see available help.\n"
    );
}
