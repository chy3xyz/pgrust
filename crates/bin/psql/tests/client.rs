//! End-to-end client compatibility tests for .pgpass/passfile lookup,
//! interactive password prompting (-W / server request / -w / pty echo-off),
//! multi-host failover, connect_timeout, keepalives, and
//! target_session_attrs, against a fake cleartext-password PG v3 server.

use std::io::{Read, Write};
use std::net::{TcpListener, TcpStream};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::Arc;
use std::thread::JoinHandle;
use std::time::{Duration, Instant};

const SSL_REQUEST_CODE: u32 = 80_877_103;

fn send_msg<W: Write>(w: &mut W, t: u8, body: &[u8]) -> std::io::Result<()> {
    let mut m = vec![t];
    m.extend_from_slice(&((body.len() as u32 + 4).to_be_bytes()));
    m.extend_from_slice(body);
    w.write_all(&m)?;
    w.flush()
}

fn read_msg<R: Read>(r: &mut R) -> std::io::Result<(u8, Vec<u8>)> {
    let mut t = [0u8; 1];
    r.read_exact(&mut t)?;
    let mut hdr = [0u8; 4];
    r.read_exact(&mut hdr)?;
    let len = u32::from_be_bytes(hdr) as usize;
    let mut body = vec![0u8; len.saturating_sub(4)];
    r.read_exact(&mut body)?;
    Ok((t[0], body))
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

fn error_response(code: &str, primary: &str) -> Vec<u8> {
    let mut b = b"SERROR\0C".to_vec();
    b.extend_from_slice(code.as_bytes());
    b.push(0);
    b.push(b'M');
    b.extend_from_slice(primary.as_bytes());
    b.extend_from_slice(b"\0\0");
    b
}

fn send_auth_ok<S: Read + Write>(s: &mut S) -> std::io::Result<()> {
    send_msg(s, b'R', &0i32.to_be_bytes())?;
    for (k, v) in [
        ("server_version", "18.7"),
        ("standard_conforming_strings", "on"),
        ("client_encoding", "UTF8"),
        ("is_superuser", "off"),
    ] {
        let mut b = k.as_bytes().to_vec();
        b.push(0);
        b.extend_from_slice(v.as_bytes());
        b.push(0);
        send_msg(s, b'S', &b)?;
    }
    let mut bk = 4242i32.to_be_bytes().to_vec();
    bk.extend_from_slice(&0i32.to_be_bytes());
    send_msg(s, b'K', &bk)?;
    send_msg(s, b'Z', b"I")
}

struct ServerConfig {
    password: Option<&'static str>,
    server_name: &'static str,
    read_only: bool,
    in_recovery: bool,
}

fn send_tuples<S: Read + Write>(
    s: &mut S,
    cols: &[(&str, u32, i16)],
    rows: &[Vec<Option<&str>>],
    tag: &str,
) -> std::io::Result<()> {
    send_msg(s, b'T', &row_description(cols))?;
    for row in rows {
        send_msg(s, b'D', &data_row(row))?;
    }
    let mut c = tag.as_bytes().to_vec();
    c.push(0);
    send_msg(s, b'C', &c)
}

fn handle_conn(
    mut stream: TcpStream,
    cfg: &ServerConfig,
    auth_ok: &AtomicUsize,
    auth_fail: &AtomicUsize,
    password_messages: &AtomicUsize,
) {
    let _ = stream.set_nodelay(true);
    let mut first = [0u8; 4];
    if stream.read_exact(&mut first).is_err() {
        return;
    }
    let len = u32::from_be_bytes(first) as usize;
    if len == 8 {
        let mut code = [0u8; 4];
        if stream.read_exact(&mut code).is_err() {
            return;
        }
        if u32::from_be_bytes(code) == SSL_REQUEST_CODE {
            if stream.write_all(b"N").is_err() || stream.flush().is_err() {
                return;
            }
            let mut len_buf = [0u8; 4];
            if stream.read_exact(&mut len_buf).is_err() {
                return;
            }
            let slen = u32::from_be_bytes(len_buf) as usize;
            let mut body = vec![0u8; slen.saturating_sub(4)];
            if stream.read_exact(&mut body).is_err() {
                return;
            }
            let mut s2 = stream;
            let _ = handle_after_startup(&mut s2, cfg, auth_ok, auth_fail, password_messages, body);
        }
    } else {
        let mut body = vec![0u8; len.saturating_sub(4)];
        if stream.read_exact(&mut body).is_err() {
            return;
        }
        // Put the startup packet back by handling auth directly.
        let mut s2 = stream;
        // handle_proto reads a startup packet; emulate by writing it into a
        // local wrapper stream is awkward, so call a helper that starts after
        // startup.
        let _ = handle_after_startup(&mut s2, cfg, auth_ok, auth_fail, password_messages, body);
    }
}

fn handle_after_startup<S: Read + Write>(
    s: &mut S,
    cfg: &ServerConfig,
    auth_ok: &AtomicUsize,
    auth_fail: &AtomicUsize,
    password_messages: &AtomicUsize,
    _startup: Vec<u8>,
) -> std::io::Result<()> {
    if let Some(want) = cfg.password {
        send_msg(s, b'R', &3i32.to_be_bytes())?;
        let (t, pbody) = read_msg(s)?;
        if t != b'p' {
            return Ok(());
        }
        password_messages.fetch_add(1, Ordering::Relaxed);
        let got = pbody.strip_suffix(&[0]).unwrap_or(&pbody);
        if got == want.as_bytes() {
            auth_ok.fetch_add(1, Ordering::Relaxed);
            send_auth_ok(s)?;
        } else {
            auth_fail.fetch_add(1, Ordering::Relaxed);
            send_msg(
                s,
                b'E',
                &error_response("28P01", "password authentication failed for user \"u\""),
            )?;
            return Ok(());
        }
    } else {
        auth_ok.fetch_add(1, Ordering::Relaxed);
        send_auth_ok(s)?;
    }
    loop {
        let (t, body) = match read_msg(s) {
            Ok(m) => m,
            Err(e) if e.kind() == std::io::ErrorKind::UnexpectedEof => return Ok(()),
            Err(e) => return Err(e),
        };
        match t {
            b'Q' => {
                let q = String::from_utf8_lossy(&body[..body.len().saturating_sub(1)])
                    .trim()
                    .trim_end_matches(';')
                    .trim()
                    .to_ascii_lowercase();
                if q == "show transaction_read_only" {
                    send_tuples(
                        s,
                        &[("transaction_read_only", 25, -1)],
                        &[vec![Some(if cfg.read_only { "on" } else { "off" })]],
                        "SHOW",
                    )?;
                } else if q.contains("pg_is_in_recovery") {
                    send_tuples(
                        s,
                        &[("pg_is_in_recovery", 16, 1)],
                        &[vec![Some(if cfg.in_recovery { "t" } else { "f" })]],
                        "SELECT 1",
                    )?;
                } else if q == "select server_name" {
                    send_tuples(
                        s,
                        &[("server_name", 25, -1)],
                        &[vec![Some(cfg.server_name)]],
                        "SELECT 1",
                    )?;
                } else if q == "select 1" {
                    send_tuples(s, &[("?column?", 23, 4)], &[vec![Some("1")]], "SELECT 1")?;
                } else {
                    send_msg(s, b'C', b"OK\0")?;
                }
                send_msg(s, b'Z', b"I")?;
            }
            b'X' => return Ok(()),
            _ => {}
        }
    }
}

struct FakeServer {
    port: u16,
    auth_ok: Arc<AtomicUsize>,
    password_messages: Arc<AtomicUsize>,
    stop: Arc<AtomicBool>,
    handle: Option<JoinHandle<()>>,
}

impl Drop for FakeServer {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::Relaxed);
        if let Some(h) = self.handle.take() {
            let _ = h.join();
        }
    }
}

fn start_server(cfg: ServerConfig) -> std::io::Result<FakeServer> {
    let listener = TcpListener::bind("127.0.0.1:0")?;
    let port = listener.local_addr()?.port();
    listener.set_nonblocking(true)?;
    let auth_ok = Arc::new(AtomicUsize::new(0));
    let auth_fail = Arc::new(AtomicUsize::new(0));
    let password_messages = Arc::new(AtomicUsize::new(0));
    let stop = Arc::new(AtomicBool::new(false));
    let ok2 = Arc::clone(&auth_ok);
    let fail2 = Arc::clone(&auth_fail);
    let pw2 = Arc::clone(&password_messages);
    let stop2 = Arc::clone(&stop);
    let cfg = Arc::new(cfg);
    let handle = std::thread::spawn(move || {
        let deadline = Instant::now() + Duration::from_secs(30);
        while !stop2.load(Ordering::Relaxed) && Instant::now() < deadline {
            match listener.accept() {
                Ok((stream, _)) => {
                    let _ = stream.set_nonblocking(false);
                    let cfg = Arc::clone(&cfg);
                    let ok = Arc::clone(&ok2);
                    let fail = Arc::clone(&fail2);
                    let pw = Arc::clone(&pw2);
                    std::thread::spawn(move || handle_conn(stream, &cfg, &ok, &fail, &pw));
                }
                Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => {
                    std::thread::sleep(Duration::from_millis(2));
                }
                Err(_) => break,
            }
        }
    });
    Ok(FakeServer {
        port,
        auth_ok,
        password_messages,
        stop,
        handle: Some(handle),
    })
}

struct RunResult {
    rc: i32,
    out: String,
    err: String,
}

fn work_dir(tag: &str) -> PathBuf {
    static N: AtomicUsize = AtomicUsize::new(0);
    let n = N.fetch_add(1, Ordering::Relaxed);
    let p = std::env::temp_dir().join(format!(
        "pgrust-psql-client-{}-{}-{}",
        tag,
        std::process::id(),
        n
    ));
    let _ = std::fs::remove_dir_all(&p);
    std::fs::create_dir_all(&p).unwrap();
    p
}

fn write_passfile(path: &Path, content: &str, mode: u32) {
    std::fs::write(path, content).unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(path, std::fs::Permissions::from_mode(mode)).unwrap();
    }
    #[cfg(not(unix))]
    let _ = mode;
}

fn base_cmd(args: &[String], envs: &[(&str, &str)], home: &Path) -> Command {
    let mut cmd = Command::new(env!("CARGO_BIN_EXE_psql"));
    cmd.env_clear();
    cmd.env("HOME", home);
    cmd.env("PSQL_INTERACTIVE", "0");
    for (k, v) in envs {
        cmd.env(k, v);
    }
    cmd.args(args);
    cmd
}

fn run_psql(
    args: &[String],
    envs: &[(&str, &str)],
    stdin: Option<&str>,
    home: &Path,
    detach_tty: bool,
) -> RunResult {
    let mut cmd = base_cmd(args, envs, home);
    cmd.stdin(if stdin.is_some() {
        Stdio::piped()
    } else {
        Stdio::null()
    });
    cmd.stdout(Stdio::piped());
    cmd.stderr(Stdio::piped());
    #[cfg(unix)]
    if detach_tty {
        use std::os::unix::process::CommandExt;
        // SAFETY: setsid() is async-signal-safe and only detaches the
        // controlling terminal for this child process.
        unsafe {
            cmd.pre_exec(|| {
                libc::setsid();
                Ok(())
            });
        }
    }
    let mut child = cmd.spawn().expect("spawn psql");
    if let Some(s) = stdin {
        if let Some(mut pipe) = child.stdin.take() {
            let _ = pipe.write_all(s.as_bytes());
        }
    }
    let out = child.wait_with_output().expect("wait psql");
    RunResult {
        rc: out.status.code().unwrap_or(-1),
        out: String::from_utf8_lossy(&out.stdout).into_owned(),
        err: String::from_utf8_lossy(&out.stderr).into_owned(),
    }
}

fn query(conninfo: &str, envs: &[(&str, &str)], home: &Path, sql: &str) -> RunResult {
    run_psql(
        &[
            conninfo.to_string(),
            "-X".to_string(),
            "-At".to_string(),
            "-c".to_string(),
            sql.to_string(),
        ],
        envs,
        None,
        home,
        true,
    )
}

fn conninfo(port: u16, extra: &str) -> String {
    format!("host=127.0.0.1 port={port} user=alice dbname=postgres sslmode=disable {extra}")
}

#[test]
fn passfile_lookup_escapes_precedence_and_permissions() {
    let work = work_dir("passfile");
    let home = work.join("home");
    std::fs::create_dir_all(&home).unwrap();
    let plain = home.join(".pgpass");
    let special_server = start_server(ServerConfig {
        password: Some("a:b\\c"),
        server_name: "S",
        read_only: false,
        in_recovery: false,
    })
    .unwrap();
    let p = special_server.port;
    write_passfile(
        &plain,
        &format!(
            "# comment\n\
             127.0.0.1:{p}:postgres:alice:a\\:b\\\\c\n\
             *:{p}:*:other:wrong\n"
        ),
        0o600,
    );
    let r = query(&conninfo(p, ""), &[], &home, "select 1");
    assert_eq!(r.rc, 0, "passfile default lookup: {}", r.err);
    assert_eq!(r.out, "1\n");
    assert_eq!(special_server.auth_ok.load(Ordering::Relaxed), 1);
    assert!(!r.out.contains("a:b") && !r.err.contains("a:b"));

    // Wildcard host/port/database/user matching: connect via host=localhost
    // with hostaddr=127.0.0.1; entry uses wildcards.
    let wild_server = start_server(ServerConfig {
        password: Some("wildpw"),
        server_name: "W",
        read_only: false,
        in_recovery: false,
    })
    .unwrap();
    let custom = work.join("custom.pgpass");
    write_passfile(
        &custom,
        &format!("*:{}:*:alice:wildpw\n", wild_server.port),
        0o600,
    );
    let ci = format!(
        "host=localhost hostaddr=127.0.0.1 port={} user=alice dbname=postgres sslmode=disable",
        wild_server.port
    );
    let r = query(
        &ci,
        &[("PGPASSFILE", custom.to_str().unwrap())],
        &home,
        "select 1",
    );
    assert_eq!(r.rc, 0, "PGPASSFILE wildcard: {}", r.err);
    assert_eq!(r.out, "1\n");

    // passfile= connection option and hostaddr-only matching (host omitted).
    let custom2 = work.join("custom2.pgpass");
    write_passfile(
        &custom2,
        &format!("127.0.0.1:{}:postgres:alice:wildpw\n", wild_server.port),
        0o600,
    );
    let ci = format!(
        "hostaddr=127.0.0.1 port={} user=alice dbname=postgres sslmode=disable passfile={}",
        wild_server.port,
        custom2.display()
    );
    let r = query(&ci, &[], &home, "select 1");
    assert_eq!(r.rc, 0, "passfile option/hostaddr: {}", r.err);

    // Precedence: PGPASSWORD > passfile entry.
    let wrong_file = work.join("wrong.pgpass");
    write_passfile(&wrong_file, "*:*:*:alice:wrongpw\n", 0o600);
    let r = query(
        &conninfo(wild_server.port, ""),
        &[
            ("PGPASSWORD", "wildpw"),
            ("PGPASSFILE", wrong_file.to_str().unwrap()),
        ],
        &home,
        "select 1",
    );
    assert_eq!(r.rc, 0, "PGPASSWORD precedence: {}", r.err);

    // Precedence: conninfo password > passfile entry.
    let ci = conninfo(wild_server.port, "password=wildpw");
    let r = query(
        &ci,
        &[("PGPASSFILE", wrong_file.to_str().unwrap())],
        &home,
        "select 1",
    );
    assert_eq!(r.rc, 0, "conninfo password precedence: {}", r.err);

    // Precedence: service file password > passfile entry.
    let svc = work.join("pg_service.conf");
    write_passfile(
        &svc,
        &format!(
            "[svc]\nhost=127.0.0.1\nport={}\nuser=alice\ndbname=postgres\nsslmode=disable\npassword=wildpw\n",
            wild_server.port
        ),
        0o600,
    );
    let r = query(
        "service=svc",
        &[
            ("PGSERVICEFILE", svc.to_str().unwrap()),
            ("PGPASSFILE", wrong_file.to_str().unwrap()),
        ],
        &home,
        "select 1",
    );
    assert_eq!(r.rc, 0, "service password precedence: {}", r.err);

    // Loose permissions are warned about and ignored; -w fails cleanly.
    let loose = work.join("loose.pgpass");
    write_passfile(&loose, "*:*:*:alice:wildpw\n", 0o640);
    let r = query(
        &conninfo(wild_server.port, ""),
        &[("PGPASSFILE", loose.to_str().unwrap()), ("PGPASSWORD", "")],
        &home,
        "select 1",
    );
    // With stdin detached and no tty, the server-triggered prompt reads EOF
    // and the retry reports no password supplied; the loose-file warning is
    // emitted first.
    assert_eq!(r.rc, 2, "loose passfile should be ignored: {}", r.err);
    assert!(
        r.err.contains("WARNING: password file")
            && r.err
                .contains("has group or world access; permissions should be u=rw (0600) or less"),
        "{}",
        r.err
    );
    assert!(
        r.err.contains("fe_sendauth: no password supplied"),
        "{}",
        r.err
    );
    let r = run_psql(
        &[
            conninfo(wild_server.port, ""),
            "-X".into(),
            "-w".into(),
            "-At".into(),
            "-c".into(),
            "select 1".into(),
        ],
        &[("PGPASSFILE", loose.to_str().unwrap())],
        None,
        &home,
        true,
    );
    assert_eq!(r.rc, 2);
    assert!(r.err.contains("has group or world access"), "{}", r.err);
    assert!(!r.err.contains("Password:"), "{}", r.err);

    // A directory passfile is "not a plain file" and ignored.
    let r = query(
        &conninfo(wild_server.port, ""),
        &[("PGPASSFILE", work.to_str().unwrap()), ("PGPASSWORD", "")],
        &home,
        "select 1",
    );
    assert_eq!(r.rc, 2);
    assert!(r.err.contains("is not a plain file"), "{}", r.err);

    // Missing passfile is silently non-fatal.
    let r = run_psql(
        &[
            conninfo(wild_server.port, ""),
            "-X".into(),
            "-w".into(),
            "-At".into(),
            "-c".into(),
            "select 1".into(),
        ],
        &[("PGPASSFILE", work.join("missing.pgpass").to_str().unwrap())],
        None,
        &home,
        true,
    );
    assert_eq!(r.rc, 2);
    assert!(
        r.err.contains("fe_sendauth: no password supplied"),
        "{}",
        r.err
    );
    assert!(!r.err.contains("password file"), "{}", r.err);

    // Wrong password from passfile: auth fails and libpq mentions the file
    // (path only, never the password).
    let wrong_answer = work.join("wrong-answer.pgpass");
    write_passfile(&wrong_answer, "*:*:*:alice:nope-secret\n", 0o600);
    let r = query(
        &conninfo(wild_server.port, ""),
        &[("PGPASSFILE", wrong_answer.to_str().unwrap())],
        &home,
        "select 1",
    );
    assert_eq!(r.rc, 2);
    assert!(
        r.err.contains("password authentication failed"),
        "{}",
        r.err
    );
    assert!(r.err.contains("password retrieved from file"), "{}", r.err);
    assert!(!r.err.contains("nope-secret"));
    assert!(!r.out.contains("nope-secret"));

    drop(special_server);
    drop(wild_server);
    let _ = std::fs::remove_dir_all(&work);
}

#[test]
fn reconnect_uses_passfile() {
    let work = work_dir("reconnect");
    let home = work.join("home");
    std::fs::create_dir_all(&home).unwrap();
    let srv = start_server(ServerConfig {
        password: Some("reconnectpw"),
        server_name: "R",
        read_only: false,
        in_recovery: false,
    })
    .unwrap();
    let p = srv.port;
    write_passfile(
        &home.join(".pgpass"),
        &format!("127.0.0.1:{p}:postgres:alice:reconnectpw\n"),
        0o600,
    );
    let script = "\\c - - - -\nselect 1;\n\\c \"host=127.0.0.1 port=P user=alice dbname=postgres sslmode=disable\"\nselect 1;\n";
    let script = script.replace('P', &p.to_string());
    let r = run_psql(
        &[conninfo(p, ""), "-X".into()],
        &[],
        Some(&script),
        &home,
        true,
    );
    assert_eq!(r.rc, 0, "reconnect passfile: {}", r.err);
    assert_eq!(r.out.matches("1\n").count(), 2, "{}", r.out);
    assert!(
        srv.auth_ok.load(Ordering::Relaxed) >= 3,
        "expected three passfile-authenticated connections"
    );
    drop(srv);
    let _ = std::fs::remove_dir_all(&work);
}

#[test]
fn password_prompts_force_server_request_and_no_password() {
    let work = work_dir("prompts");
    let home = work.join("home");
    std::fs::create_dir_all(&home).unwrap();
    let srv = start_server(ServerConfig {
        password: Some("s3cr3t-echo"),
        server_name: "P",
        read_only: false,
        in_recovery: false,
    })
    .unwrap();
    let p = srv.port;
    let ci = conninfo(p, "");
    let base = vec![
        ci.clone(),
        "-X".into(),
        "-At".into(),
        "-c".into(),
        "select 1".into(),
    ];

    // -W prompts before connecting and reads from stdin when no tty exists.
    let mut args = base.clone();
    args.insert(1, "-W".into());
    let r = run_psql(&args, &[], Some("s3cr3t-echo\n"), &home, true);
    assert_eq!(r.rc, 0, "-W prompt: {}", r.err);
    assert_eq!(r.out, "1\n");
    assert!(r.err.starts_with("Password: \n"), "{}", r.err);
    assert!(!r.err.contains("s3cr3t-echo"));

    // Server requests a password with no password supplied: psql prompts
    // using the resolved user and retries once.
    let r = run_psql(&base, &[], Some("s3cr3t-echo\n"), &home, true);
    assert_eq!(r.rc, 0, "server-triggered prompt: {}", r.err);
    assert_eq!(r.out, "1\n");
    assert!(r.err.contains("Password for user alice: \n"), "{}", r.err);
    assert!(!r.err.contains("s3cr3t-echo"));

    // -w disables prompting and fails closed with libpq's message.
    let mut args = base.clone();
    args.insert(1, "-w".into());
    let r = run_psql(&args, &[], Some("s3cr3t-echo\n"), &home, true);
    assert_eq!(r.rc, 2, "-w: {}", r.err);
    assert!(
        r.err.contains("fe_sendauth: no password supplied"),
        "{}",
        r.err
    );
    assert!(!r.err.contains("Password:"), "{}", r.err);

    // -W -w: later -w wins; -w -W: later -W wins.
    let mut args = base.clone();
    args.insert(1, "-W".into());
    args.insert(2, "-w".into());
    let r = run_psql(&args, &[], None, &home, true);
    assert_eq!(r.rc, 2);
    assert!(!r.err.contains("Password:"), "{}", r.err);
    let mut args = base.clone();
    args.insert(1, "-w".into());
    args.insert(2, "-W".into());
    let r = run_psql(&args, &[], Some("s3cr3t-echo\n"), &home, true);
    assert_eq!(r.rc, 0, "-w -W: {}", r.err);
    assert!(r.err.starts_with("Password: \n"), "{}", r.err);

    // EOF on stdin (no tty) fails cleanly rather than hanging.
    let r = run_psql(&base, &[], None, &home, true);
    assert_eq!(r.rc, 2);
    assert!(
        r.err.contains("Password for user alice: \n")
            && r.err.contains("fe_sendauth: no password supplied"),
        "{}",
        r.err
    );

    // Wrong prompted password is not echoed in stdout/stderr.
    let mut args = base.clone();
    args.insert(1, "-W".into());
    let r = run_psql(&args, &[], Some("wrong-echo\n"), &home, true);
    assert_eq!(r.rc, 2);
    assert!(
        r.err.contains("password authentication failed"),
        "{}",
        r.err
    );
    assert!(!r.err.contains("wrong-echo"));
    assert!(!r.out.contains("wrong-echo"));

    drop(srv);
    let _ = std::fs::remove_dir_all(&work);
}

#[cfg(unix)]
fn run_psql_pty(args: &[String], envs: &[(&str, &str)], home: &Path, input: &str) -> RunResult {
    use std::os::fd::{AsRawFd, FromRawFd};
    let mut master = 0i32;
    let mut slave = 0i32;
    // SAFETY: openpty initializes two fresh file descriptors on success.
    let rc = unsafe {
        libc::openpty(
            &mut master,
            &mut slave,
            std::ptr::null_mut(),
            std::ptr::null_mut(),
            std::ptr::null_mut(),
        )
    };
    assert_eq!(rc, 0, "openpty failed");
    let slave_file = unsafe { std::fs::File::from_raw_fd(slave) };
    let slave_out = slave_file.try_clone().unwrap();
    let slave_err = slave_file.try_clone().unwrap();
    let mut cmd = base_cmd(args, envs, home);
    cmd.stdin(Stdio::from(slave_file));
    cmd.stdout(Stdio::from(slave_out));
    cmd.stderr(Stdio::from(slave_err));
    {
        use std::os::unix::process::CommandExt;
        // SAFETY: pre_exec runs async-signal-safe libc calls only.
        unsafe {
            cmd.pre_exec(|| {
                if libc::setsid() < 0 {
                    return Err(std::io::Error::last_os_error());
                }
                if libc::ioctl(0, libc::TIOCSCTTY as libc::c_ulong, 0) < 0 {
                    return Err(std::io::Error::last_os_error());
                }
                Ok(())
            });
        }
    }
    let mut child = cmd.spawn().expect("spawn psql on pty");
    let mut master_file = unsafe { std::fs::File::from_raw_fd(master) };
    let fd = master_file.as_raw_fd();
    let mut all = Vec::new();
    let mut sent = false;
    let mut buf = [0u8; 256];
    let deadline = Instant::now() + Duration::from_secs(10);
    while Instant::now() < deadline {
        let mut pfd = libc::pollfd {
            fd,
            events: libc::POLLIN,
            revents: 0,
        };
        let wait_ms = 100;
        // SAFETY: pollfd points to one valid local entry.
        let pr = unsafe { libc::poll(&mut pfd, 1, wait_ms) };
        if pr > 0 && pfd.revents & (libc::POLLIN | libc::POLLHUP | libc::POLLERR) != 0 {
            // SAFETY: master_file owns fd; buf is a valid writable slice.
            let n = unsafe { libc::read(fd, buf.as_mut_ptr().cast(), buf.len()) };
            if n > 0 {
                all.extend_from_slice(&buf[..n as usize]);
                if !sent && String::from_utf8_lossy(&all).contains("Password") {
                    let _ = master_file.write_all(input.as_bytes());
                    let _ = master_file.write_all(b"\n");
                    sent = true;
                }
            } else if n == 0 {
                break;
            } else {
                let e = std::io::Error::last_os_error();
                if e.kind() == std::io::ErrorKind::Interrupted {
                    continue;
                }
                break;
            }
        }
        if let Ok(Some(_)) = child.try_wait() {
            // Drain any final bytes then stop.
            if pr == 0 {
                break;
            }
        }
    }
    let status = child.wait().expect("wait psql pty");
    RunResult {
        rc: status.code().unwrap_or(-1),
        out: String::from_utf8_lossy(&all).into_owned(),
        err: String::new(),
    }
}

#[cfg(unix)]
#[test]
fn password_prompt_on_tty_disables_echo() {
    let work = work_dir("pty");
    let home = work.join("home");
    std::fs::create_dir_all(&home).unwrap();
    let srv = start_server(ServerConfig {
        password: Some("tty-secret-123"),
        server_name: "T",
        read_only: false,
        in_recovery: false,
    })
    .unwrap();
    let ci = conninfo(srv.port, "");
    let args = vec![
        ci,
        "-X".into(),
        "-At".into(),
        "-c".into(),
        "select 1".into(),
    ];
    let r = run_psql_pty(&args, &[], &home, "tty-secret-123");
    assert_eq!(r.rc, 0, "pty output: {}", r.out);
    assert!(r.out.contains("Password for user alice: "), "{}", r.out);
    assert!(r.out.contains("1"), "{}", r.out);
    assert!(
        !r.out.contains("tty-secret-123"),
        "password was echoed on tty: {:?}",
        r.out
    );
    drop(srv);
    let _ = std::fs::remove_dir_all(&work);
}

#[test]
fn multihost_timeout_keepalive_and_target_session_attrs() {
    let work = work_dir("multihost");
    let home = work.join("home");
    std::fs::create_dir_all(&home).unwrap();
    let a = start_server(ServerConfig {
        password: None,
        server_name: "A",
        read_only: false,
        in_recovery: false,
    })
    .unwrap();
    let b = start_server(ServerConfig {
        password: None,
        server_name: "B",
        read_only: true,
        in_recovery: false,
    })
    .unwrap();
    let s = start_server(ServerConfig {
        password: None,
        server_name: "S",
        read_only: true,
        in_recovery: true,
    })
    .unwrap();

    // Reserve then drop a listener to get a definitely-closed port.
    let closed = {
        let l = TcpListener::bind("127.0.0.1:0").unwrap();
        l.local_addr().unwrap().port()
    };

    // Multi-host failover: first host refused, second succeeds; \conninfo
    // reports the active host/port.
    let ci = format!(
        "host=127.0.0.1,127.0.0.1 port={closed},{} user=alice dbname=postgres sslmode=disable",
        a.port
    );
    let r = query(&ci, &[], &home, "select server_name");
    assert_eq!(r.rc, 0, "failover: {}", r.err);
    assert_eq!(r.out, "A\n");
    let r = run_psql(
        &[ci.clone(), "-X".into(), "-c".into(), "\\conninfo".into()],
        &[],
        None,
        &home,
        true,
    );
    assert_eq!(r.rc, 0, "conninfo: {}", r.err);
    assert!(r.out.contains("Connection Information"), "{}", r.out);
    assert!(r.out.contains(&a.port.to_string()), "{}", r.out);
    // TLS detail rows are absent for a plaintext session.
    assert!(!r.out.contains("SSL Library"), "{}", r.out);

    // Both hosts failed: both errors are reported.
    let ci = format!(
        "host=127.0.0.1,127.0.0.1 port={closed},1 user=alice dbname=postgres sslmode=disable"
    );
    let r = query(&ci, &[], &home, "select 1");
    assert_eq!(r.rc, 2);
    assert!(r.out.is_empty() || !r.out.contains("1\n"));
    let lines: Vec<&str> = r
        .err
        .lines()
        .filter(|l| l.contains("connection to server"))
        .collect();
    assert!(lines.len() >= 2, "expected both host errors: {}", r.err);

    // Host/port list arity errors match libpq.
    let r = query(
        "host=127.0.0.1,localhost hostaddr=127.0.0.1 port=5432 user=alice dbname=postgres sslmode=disable",
        &[],
        &home,
        "select 1",
    );
    assert_eq!(r.rc, 2);
    assert!(
        r.err
            .contains("could not match 2 host names to 1 hostaddr values"),
        "{}",
        r.err
    );
    let r = query(
        "host=a,b,c port=1,2 user=alice dbname=postgres sslmode=disable",
        &[],
        &home,
        "select 1",
    );
    assert_eq!(r.rc, 2);
    assert!(
        r.err.contains("could not match 2 port numbers to 3 hosts"),
        "{}",
        r.err
    );

    // target_session_attrs selection and mismatch messages.
    let ci_a = conninfo(a.port, "");
    let ci_b = conninfo(b.port, "");
    let ci_s = conninfo(s.port, "");
    let r = query(
        &format!("{ci_b} target_session_attrs=read-write"),
        &[],
        &home,
        "select 1",
    );
    assert_eq!(r.rc, 2);
    assert!(r.err.contains("session is read-only"), "{}", r.err);
    let r = query(
        &format!("{ci_a} target_session_attrs=read-only"),
        &[],
        &home,
        "select 1",
    );
    assert_eq!(r.rc, 2);
    assert!(r.err.contains("session is not read-only"), "{}", r.err);
    let r = query(
        &format!("{ci_a} target_session_attrs=primary"),
        &[],
        &home,
        "select 1",
    );
    assert_eq!(r.rc, 0, "primary: {}", r.err);
    let r = query(
        &format!("{ci_s} target_session_attrs=primary"),
        &[],
        &home,
        "select 1",
    );
    assert_eq!(r.rc, 2);
    assert!(r.err.contains("server is in hot standby mode"), "{}", r.err);
    let r = query(
        &format!("{ci_s} target_session_attrs=standby"),
        &[],
        &home,
        "select server_name",
    );
    assert_eq!(r.rc, 0, "standby: {}", r.err);
    assert_eq!(r.out, "S\n");
    let r = query(
        &format!("{ci_a} target_session_attrs=standby"),
        &[],
        &home,
        "select 1",
    );
    assert_eq!(r.rc, 2);
    assert!(
        r.err.contains("server is not in hot standby mode"),
        "{}",
        r.err
    );

    // Multi-host target filtering picks the first matching server.
    let list_b_a = format!(
        "host=127.0.0.1,127.0.0.1 port={},{} user=alice dbname=postgres sslmode=disable",
        b.port, a.port
    );
    let r = query(
        &format!("{list_b_a} target_session_attrs=read-write"),
        &[],
        &home,
        "select server_name",
    );
    assert_eq!(r.rc, 0, "read-write failover: {}", r.err);
    assert_eq!(r.out, "A\n");
    let list_a_b = format!(
        "host=127.0.0.1,127.0.0.1 port={},{} user=alice dbname=postgres sslmode=disable",
        a.port, b.port
    );
    let r = query(
        &format!("{list_a_b} target_session_attrs=read-only"),
        &[],
        &home,
        "select server_name",
    );
    assert_eq!(r.rc, 0, "read-only failover: {}", r.err);
    assert_eq!(r.out, "B\n");
    let list_a_s = format!(
        "host=127.0.0.1,127.0.0.1 port={},{} user=alice dbname=postgres sslmode=disable",
        a.port, s.port
    );
    let r = query(
        &format!("{list_a_s} target_session_attrs=prefer-standby"),
        &[],
        &home,
        "select server_name",
    );
    assert_eq!(r.rc, 0, "prefer-standby: {}", r.err);
    assert_eq!(r.out, "S\n");
    let r = query(
        &format!("{ci_a} target_session_attrs=prefer-standby"),
        &[],
        &home,
        "select server_name",
    );
    assert_eq!(r.rc, 0, "prefer-standby fallback: {}", r.err);
    assert_eq!(r.out, "A\n");

    // Option validation before dial (no server connection needed).
    let before = a.auth_ok.load(Ordering::Relaxed);
    let r = query(
        &format!("{ci_a} target_session_attrs=bogus"),
        &[],
        &home,
        "select 1",
    );
    assert_eq!(r.rc, 2);
    assert!(
        r.err
            .contains("invalid target_session_attrs value: \"bogus\""),
        "{}",
        r.err
    );
    let r = query(
        &format!("{ci_a} load_balance_hosts=bogus"),
        &[],
        &home,
        "select 1",
    );
    assert_eq!(r.rc, 2);
    assert!(
        r.err
            .contains("invalid load_balance_hosts value: \"bogus\""),
        "{}",
        r.err
    );
    assert_eq!(
        a.auth_ok.load(Ordering::Relaxed),
        before,
        "dialed before validation"
    );
    // load_balance_hosts=random is accepted (libpq-compatible); on a
    // single-host list it connects normally.
    for extra in ["load_balance_hosts=random", "load_balance_hosts=disable"] {
        let r = query(&format!("{ci_a} {extra}"), &[], &home, "select 1");
        assert_eq!(r.rc, 0, "{extra}: {}", r.err);
        assert_eq!(r.out, "1\n", "{extra}: {}", r.out);
    }

    // connect_timeout bounds a server that accepts TCP but never responds.
    let stall = TcpListener::bind("127.0.0.1:0").unwrap();
    let stall_port = stall.local_addr().unwrap().port();
    let stall_stop = Arc::new(AtomicBool::new(false));
    let stop2 = Arc::clone(&stall_stop);
    let stall_handle = std::thread::spawn(move || {
        stall.set_nonblocking(true).unwrap();
        let deadline = Instant::now() + Duration::from_secs(5);
        while !stop2.load(Ordering::Relaxed) && Instant::now() < deadline {
            match stall.accept() {
                Ok((_s, _)) => {
                    while !stop2.load(Ordering::Relaxed) && Instant::now() < deadline {
                        std::thread::sleep(Duration::from_millis(20));
                    }
                }
                Err(_) => std::thread::sleep(Duration::from_millis(10)),
            }
        }
    });
    let ci_stall = format!(
        "host=127.0.0.1 port={stall_port} user=alice dbname=postgres sslmode=disable connect_timeout=1"
    );
    let t0 = Instant::now();
    let r = query(&ci_stall, &[], &home, "select 1");
    let elapsed = t0.elapsed();
    stall_stop.store(true, Ordering::Relaxed);
    let _ = stall_handle.join();
    assert_eq!(r.rc, 2, "connect_timeout: {}", r.err);
    assert!(r.err.contains("timeout expired"), "{}", r.err);
    assert!(
        elapsed >= Duration::from_millis(500) && elapsed < Duration::from_secs(4),
        "connect_timeout elapsed too long/short: {elapsed:?}"
    );
    let r = query(
        &format!("{ci_a} connect_timeout=abc"),
        &[],
        &home,
        "select 1",
    );
    assert_eq!(r.rc, 2);
    assert!(
        r.err
            .contains("invalid integer value \"abc\" for connection option \"connect_timeout\""),
        "{}",
        r.err
    );

    // Keepalive options: valid combinations connect, invalid values fail
    // before dial.
    let before = a.auth_ok.load(Ordering::Relaxed);
    for opts in [
        "keepalives=0",
        "keepalives=1 keepalives_idle=5 keepalives_interval=2 keepalives_count=2",
        "keepalives_idle=-1 keepalives_interval=-2 keepalives_count=-3 tcp_user_timeout=0",
    ] {
        let r = query(&format!("{ci_a} {opts}"), &[], &home, "select 1");
        assert_eq!(r.rc, 0, "{opts}: {}", r.err);
    }
    let before_keep = a.auth_ok.load(Ordering::Relaxed);
    assert!(before_keep > before);
    for (opts, want) in [
        (
            "keepalives=x",
            "invalid integer value \"x\" for connection option \"keepalives\"",
        ),
        (
            "keepalives_idle=abc",
            "invalid integer value \"abc\" for connection option \"keepalives_idle\"",
        ),
    ] {
        let r = query(&format!("{ci_a} {opts}"), &[], &home, "select 1");
        assert_eq!(r.rc, 2, "{opts}");
        assert!(r.err.contains(want), "{opts}: {}", r.err);
    }

    drop(a);
    drop(b);
    drop(s);
    let _ = std::fs::remove_dir_all(&work);
}

#[test]
fn load_balance_hosts_random_permutes_hosts_and_forms() {
    let work = work_dir("load-balance");
    let home = work.join("home");
    std::fs::create_dir_all(&home).unwrap();
    let a = start_server(ServerConfig {
        password: None,
        server_name: "A",
        read_only: false,
        in_recovery: false,
    })
    .unwrap();
    let b = start_server(ServerConfig {
        password: None,
        server_name: "B",
        read_only: false,
        in_recovery: false,
    })
    .unwrap();

    let host_pair = format!(
        "host=127.0.0.1,127.0.0.1 port={},{} user=alice dbname=postgres sslmode=disable",
        a.port, b.port
    );
    let count_servers = |attempts: &[String]| -> (usize, usize) {
        let mut na = 0usize;
        let mut nb = 0usize;
        for (i, out) in attempts.iter().enumerate() {
            match out.as_str() {
                "A\n" => na += 1,
                "B\n" => nb += 1,
                other => panic!("attempt {i}: unexpected server output {other:?}"),
            }
        }
        (na, nb)
    };

    // disable (and the default) always tries the first host.
    for _ in 0..5 {
        let r = query(
            &format!("{host_pair} load_balance_hosts=disable"),
            &[],
            &home,
            "select server_name",
        );
        assert_eq!(r.rc, 0, "disable: {}", r.err);
        assert_eq!(r.out, "A\n");
    }
    assert_eq!(b.auth_ok.load(Ordering::Relaxed), 0, "disable reached B");

    // Explicit load_balance_hosts=random reaches both healthy hosts over
    // repeated connections (2^-32 failure chance for either host to be
    // skipped) and preserves the host/port pairing.
    let ci_random = format!("{host_pair} load_balance_hosts=random");
    let mut outs = Vec::new();
    for i in 0..32 {
        let r = query(&ci_random, &[], &home, "select server_name");
        assert_eq!(r.rc, 0, "random attempt {i}: {}", r.err);
        outs.push(r.out);
    }
    let (na, nb) = count_servers(&outs);
    assert!(na > 0 && nb > 0, "random distribution: A={na} B={nb}");

    // PGLOADBALANCEHOSTS=random and disable via environment.
    let mut env_outs = Vec::new();
    for i in 0..32 {
        let r = query(
            &host_pair,
            &[("PGLOADBALANCEHOSTS", "random")],
            &home,
            "select server_name",
        );
        assert_eq!(r.rc, 0, "env random attempt {i}: {}", r.err);
        env_outs.push(r.out);
    }
    let (ena, enb) = count_servers(&env_outs);
    assert!(
        ena > 0 && enb > 0,
        "env random distribution: A={ena} B={enb}"
    );
    let r = query(
        &host_pair,
        &[("PGLOADBALANCEHOSTS", "disable")],
        &home,
        "select server_name",
    );
    assert_eq!(r.rc, 0, "env disable: {}", r.err);
    assert_eq!(r.out, "A\n");

    // URI form with load_balance_hosts=random and a comma-separated
    // authority host:port list.
    let uri_random = format!(
        "postgresql://alice@127.0.0.1:{},127.0.0.1:{}/postgres?sslmode=disable&load_balance_hosts=random",
        a.port, b.port
    );
    let mut uri_outs = Vec::new();
    for i in 0..32 {
        let r = query(&uri_random, &[], &home, "select server_name");
        assert_eq!(r.rc, 0, "uri random attempt {i}: {}", r.err);
        uri_outs.push(r.out);
    }
    let (una, unb) = count_servers(&uri_outs);
    assert!(
        una > 0 && unb > 0,
        "uri random distribution: A={una} B={unb}"
    );

    // Invalid load_balance_hosts from conninfo/env/URI fails before dial.
    let before_total = a.auth_ok.load(Ordering::Relaxed) + b.auth_ok.load(Ordering::Relaxed);
    for (ci, envs) in [
        (format!("{host_pair} load_balance_hosts=bogus"), vec![]),
        (
            host_pair.clone(),
            vec![("PGLOADBALANCEHOSTS", "bogus")],
        ),
        (
            format!(
                "postgresql://alice@127.0.0.1:{},127.0.0.1:{}/postgres?sslmode=disable&load_balance_hosts=bogus",
                a.port, b.port
            ),
            vec![],
        ),
    ] {
        let r = query(&ci, &envs, &home, "select 1");
        assert_eq!(r.rc, 2, "{ci}: {}", r.err);
        assert!(
            r.err
                .contains("invalid load_balance_hosts value: \"bogus\""),
            "{ci}: {}",
            r.err
        );
    }
    assert_eq!(
        a.auth_ok.load(Ordering::Relaxed) + b.auth_ok.load(Ordering::Relaxed),
        before_total,
        "invalid load_balance_hosts dialed a server"
    );
    // Explicit empty value is invalid in libpq (`load_balance_hosts=`).
    let r = query(
        &format!("{host_pair} load_balance_hosts="),
        &[],
        &home,
        "select 1",
    );
    assert_eq!(r.rc, 2, "empty value: {}", r.err);
    assert!(
        r.err.contains("invalid load_balance_hosts value: \"\""),
        "{}",
        r.err
    );
    assert_eq!(
        a.auth_ok.load(Ordering::Relaxed) + b.auth_ok.load(Ordering::Relaxed),
        before_total,
        "empty load_balance_hosts dialed a server"
    );

    // Random order remains valid with prefer-standby two-pass semantics:
    // with no standby the second pass starts at the same shuffled index, so
    // both primary hosts are reached across attempts (not always host A).
    let ci_pref_ab =
        format!("{host_pair} load_balance_hosts=random target_session_attrs=prefer-standby");
    let mut pref_outs = Vec::new();
    for i in 0..24 {
        let r = query(&ci_pref_ab, &[], &home, "select server_name");
        assert_eq!(r.rc, 0, "prefer-standby primary attempt {i}: {}", r.err);
        pref_outs.push(r.out);
    }
    let (pna, pnb) = count_servers(&pref_outs);
    assert!(
        pna > 0 && pnb > 0,
        "prefer-standby random fallback distribution: A={pna} B={pnb}"
    );

    // With a real standby in the list, random ordering still finds the
    // standby on the first pass regardless of whether primary comes first.
    let s = start_server(ServerConfig {
        password: None,
        server_name: "S",
        read_only: true,
        in_recovery: true,
    })
    .unwrap();
    let ci_pref_as = format!(
        "host=127.0.0.1,127.0.0.1 port={},{} user=alice dbname=postgres sslmode=disable load_balance_hosts=random target_session_attrs=prefer-standby",
        a.port, s.port
    );
    let a_before = a.auth_ok.load(Ordering::Relaxed);
    let s_before = s.auth_ok.load(Ordering::Relaxed);
    for i in 0..24 {
        let r = query(&ci_pref_as, &[], &home, "select server_name");
        assert_eq!(r.rc, 0, "prefer-standby standby attempt {i}: {}", r.err);
        assert_eq!(r.out, "S\n", "prefer-standby standby attempt {i}");
    }
    let a_delta = a.auth_ok.load(Ordering::Relaxed) - a_before;
    let s_delta = s.auth_ok.load(Ordering::Relaxed) - s_before;
    assert_eq!(s_delta, 24, "standby should answer every attempt");
    assert!(
        a_delta > 0 && a_delta < 24,
        "random order should sometimes try primary before standby: a_delta={a_delta}"
    );

    // Failover: with one unreachable host in the list, random order still
    // reaches the healthy server every time.
    let closed = {
        let l = TcpListener::bind("127.0.0.1:0").unwrap();
        l.local_addr().unwrap().port()
    };
    let ci_down = format!(
        "host=127.0.0.1,127.0.0.1 port={closed},{} user=alice dbname=postgres sslmode=disable load_balance_hosts=random",
        a.port
    );
    for i in 0..8 {
        let r = query(&ci_down, &[], &home, "select server_name");
        assert_eq!(r.rc, 0, "random failover attempt {i}: {}", r.err);
        assert_eq!(r.out, "A\n");
    }

    drop(a);
    drop(b);
    drop(s);
    let _ = std::fs::remove_dir_all(&work);
}

#[test]
fn require_auth_policy_accepts_and_refuses_before_password() {
    let work = work_dir("require-auth");
    let home = work.join("home");
    std::fs::create_dir_all(&home).unwrap();
    let srv = start_server(ServerConfig {
        password: Some("reqpw"),
        server_name: "A",
        read_only: false,
        in_recovery: false,
    })
    .unwrap();
    let p = srv.port;

    // Allowed policies connect and authenticate normally.
    for extra in [
        "require_auth=password",
        "require_auth=password,md5",
        "require_auth=!scram-sha-256",
        "require_auth=none,password",
    ] {
        let r = query(
            &conninfo(p, &format!("password=reqpw {extra}")),
            &[],
            &home,
            "select 1",
        );
        assert_eq!(r.rc, 0, "{extra}: {}", r.err);
        assert_eq!(r.out, "1\n", "{extra}: {}", r.out);
    }
    // PGREQUIREAUTH is honoured like other connection parameters.
    let pw_ci = format!(
        "host=127.0.0.1 port={p} user=alice dbname=postgres sslmode=disable password=reqpw"
    );
    let r = query(&pw_ci, &[("PGREQUIREAUTH", "password")], &home, "select 1");
    assert_eq!(r.rc, 0, "PGREQUIREAUTH: {}", r.err);

    // Disallowed policies fail with libpq's message and must not send the
    // password to a server whose auth method is not allowed.
    for extra in [
        "require_auth=scram-sha-256",
        "require_auth=md5",
        "require_auth=!password",
        "require_auth=none",
        "require_auth=oauth",
    ] {
        let before_pw = srv.password_messages.load(Ordering::Relaxed);
        let r = query(
            &conninfo(p, &format!("password=reqpw {extra}")),
            &[],
            &home,
            "select 1",
        );
        assert_eq!(r.rc, 2, "{extra}: {}", r.err);
        assert!(
            r.err.contains(&format!(
                "authentication method requirement \"{}\" failed: server requested a cleartext password",
                extra.trim_start_matches("require_auth=")
            )),
            "{extra}: {}",
            r.err
        );
        assert_eq!(
            srv.password_messages.load(Ordering::Relaxed),
            before_pw,
            "{extra} sent a password despite disallowed auth method"
        );
    }

    // An explicit empty value arms the checks with an empty allowed set:
    // only servers that issue no auth challenge (trust/none) are accepted.
    let r = query(
        &conninfo(p, "password=reqpw require_auth="),
        &[],
        &home,
        "select 1",
    );
    assert_eq!(r.rc, 2, "empty require_auth: {}", r.err);
    assert!(
        r.err.contains(
            "authentication method requirement \"\" failed: server requested a cleartext password"
        ),
        "{}",
        r.err
    );

    // Invalid/duplicate require_auth values fail before dialing (libpq
    // connectOptions2 validation), including via URI.
    let before_pw = srv.password_messages.load(Ordering::Relaxed);
    for (extra, want) in [
        (
            "require_auth=trust",
            "invalid require_auth value: \"trust\"",
        ),
        (
            "require_auth=password,password",
            "require_auth method \"password\" is specified more than once",
        ),
        (
            "require_auth=password,!md5",
            "negative require_auth method \"!md5\" cannot be mixed with non-negative methods",
        ),
    ] {
        let r = query(
            &conninfo(p, &format!("password=reqpw {extra}")),
            &[],
            &home,
            "select 1",
        );
        assert_eq!(r.rc, 2, "{extra}: {}", r.err);
        assert!(r.err.contains(want), "{extra}: {}", r.err);
    }
    let uri = format!(
        "postgresql://alice:reqpw@127.0.0.1:{p}/postgres?sslmode=disable&require_auth=trust"
    );
    let r = query(&uri, &[], &home, "select 1");
    assert_eq!(r.rc, 2, "{uri}: {}", r.err);
    assert!(
        r.err.contains("invalid require_auth value: \"trust\""),
        "{}",
        r.err
    );

    // requirepeer is a Unix-socket-only check in libpq: on TCP it is ignored
    // (live Unix-socket match/mismatch is covered by the container drill).
    let r = query(
        &conninfo(p, "password=reqpw requirepeer=definitely-not-a-local-user"),
        &[],
        &home,
        "select 1",
    );
    assert_eq!(r.rc, 0, "requirepeer on TCP should be ignored: {}", r.err);
    // The invalid policy and TCP requirepeer checks never reached the server.
    assert_eq!(srv.password_messages.load(Ordering::Relaxed), before_pw + 1);
    drop(srv);
    let _ = std::fs::remove_dir_all(&work);
}
