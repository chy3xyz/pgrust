//! D4955: the psql binary reads its command line as C psql's getopt_long does (bundled short
//! options, an argument attached or in the next word, `--`). No server needed: `-V` exits before
//! connecting, and a socket directory that does not exist fails at connect time (exit 2), after
//! the command line was accepted; a refused command line exits 1.

use std::io::{Read, Write};
use std::net::{TcpListener, TcpStream};
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};

fn psql(args: &[&str]) -> (i32, String, String) {
    let out = Command::new(env!("CARGO_BIN_EXE_psql"))
        .args(args)
        .env_remove("PGPASSWORD")
        .env("PSQL_INTERACTIVE", "0")
        .output()
        .expect("run psql");
    (
        out.status.code().unwrap_or(-1),
        String::from_utf8_lossy(&out.stdout).into_owned(),
        String::from_utf8_lossy(&out.stderr).into_owned(),
    )
}

const NOSOCK: &str = "/nonexistent-d4955-socket-dir";

#[test]
fn bundled_flags_reach_the_option_they_name() {
    let (rc, out, err) = psql(&["-XV"]);
    assert_eq!(rc, 0, "stderr: {err}");
    assert!(out.starts_with("psql (PostgreSQL) "), "stdout: {out}");
}

#[test]
fn a_bundle_ending_in_c_takes_the_next_word_as_the_command() {
    let (rc, _, err) = psql(&["-Atc", "select 1", "-h", NOSOCK, "-p", "1"]);
    assert!(!err.contains("option"), "command line refused: {err}");
    assert_eq!(rc, 2, "expected a connect failure, stderr: {err}");
}

#[test]
fn a_bundle_ending_in_c_takes_the_rest_of_the_word_as_the_command() {
    let (rc, _, err) = psql(&[
        "-Atcselect 1",
        &format!("-h{NOSOCK}"),
        "-p1",
        "--",
        "postgres",
    ]);
    assert!(!err.contains("option"), "command line refused: {err}");
    assert_eq!(rc, 2, "expected a connect failure, stderr: {err}");
}

#[test]
fn an_unknown_short_option_in_a_bundle_is_refused_as_c_does() {
    let (rc, _, err) = psql(&["-AZ", "-c", "select 1"]);
    assert_eq!(rc, 1);
    assert!(
        err.starts_with("psql: invalid option -- 'Z'\n"),
        "stderr: {err}"
    );
}

#[test]
fn echo_all_flag_is_accepted() {
    for flag in ["-a", "--echo-all"] {
        let (rc, _, err) = psql(&[flag, "-h", NOSOCK, "-p", "1"]);
        assert!(!err.contains("unrecognized option"), "{flag}: {err}");
        assert_eq!(rc, 2, "{flag}: expected a connect failure, stderr: {err}");
    }
}

fn send_msg(stream: &mut TcpStream, t: u8, body: &[u8]) -> std::io::Result<()> {
    let mut m = vec![t];
    m.extend_from_slice(&((body.len() as u32 + 4).to_be_bytes()));
    m.extend_from_slice(body);
    stream.write_all(&m)?;
    stream.flush()
}

fn start_fake_pg() -> (String, std::thread::JoinHandle<std::io::Result<()>>) {
    let listener = TcpListener::bind("127.0.0.1:0").expect("bind fake server");
    let port = listener.local_addr().unwrap().port().to_string();
    listener.set_nonblocking(true).expect("nonblocking");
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
        // Startup packet: int32 length (includes itself), then body.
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

        // AuthenticationOk, ParameterStatus(server_version and
        // standard_conforming_strings), BackendKeyData, ReadyForQuery.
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
                    let mut tag = b"SELECT 1\0".to_vec();
                    if body.starts_with(b"select 2") {
                        tag = b"SELECT 1\0".to_vec();
                    }
                    send_msg(&mut stream, b'C', &tag)?;
                    send_msg(&mut stream, b'Z', b"I")?;
                }
                b'X' => return Ok(()),
                _ => {}
            }
        }
    });
    (port, handle)
}

fn psql_with_stdin(args: &[&str], script: &str) -> (i32, String, String) {
    let dir = std::env::temp_dir().join(format!("pgrust-psql-argv-{}", std::process::id()));
    std::fs::create_dir_all(&dir).expect("create temp dir");
    let path = dir.join(format!("script-{}.sql", args.len()));
    std::fs::write(&path, script).expect("write script");
    let script_file = std::fs::File::open(&path).expect("open script");
    let out = Command::new(env!("CARGO_BIN_EXE_psql"))
        .args(args)
        .env_remove("PGPASSWORD")
        .env("PSQL_INTERACTIVE", "0")
        .stdin(Stdio::from(script_file))
        .output()
        .expect("run psql");
    let _ = std::fs::remove_file(&path);
    let _ = std::fs::remove_dir(&dir);
    (
        out.status.code().unwrap_or(-1),
        String::from_utf8_lossy(&out.stdout).into_owned(),
        String::from_utf8_lossy(&out.stderr).into_owned(),
    )
}

#[test]
fn echo_all_script_matches_c_order_and_blank_line_rules() {
    let (port, server) = start_fake_pg();
    let script = "-- leading comment\n\
\n\
select 1;\n\
\n\
\\echo meta-output\n\
select 'a\n\
\n\
b';\n\
/* block\n\
\n\
*/\n\
\\set foo bar\n\
select 2; \\echo trailing\n\
\n\
\\q\n";
    let (rc, out, err) = psql_with_stdin(
        &[
            "-X",
            "-a",
            "-q",
            "-h",
            "127.0.0.1",
            "-p",
            &port,
            "-U",
            "postgres",
            "-d",
            "postgres",
        ],
        script,
    );
    server
        .join()
        .expect("fake server thread")
        .expect("fake server");
    assert_eq!(rc, 0, "stderr: {err}");
    assert_eq!(err, "", "stderr: {err}");
    let expected = "-- leading comment\n\
select 1;\n\
\\echo meta-output\n\
meta-output\n\
select 'a\n\
\n\
b';\n\
/* block\n\
\n\
*/\n\
\\set foo bar\n\
select 2; \\echo trailing\n\
trailing\n\
\\q\n";
    assert_eq!(out, expected);
}

#[test]
fn echo_all_c_echoes_each_action_before_output() {
    let (port, server) = start_fake_pg();
    let (rc, out, err) = psql_with_stdin(
        &[
            "-X",
            "-a",
            "-q",
            "-h",
            "127.0.0.1",
            "-p",
            &port,
            "-U",
            "postgres",
            "-d",
            "postgres",
            "-c",
            "select 1",
            "-c",
            "\\echo c-meta",
        ],
        "",
    );
    server
        .join()
        .expect("fake server thread")
        .expect("fake server");
    assert_eq!(rc, 0, "stderr: {err}");
    assert_eq!(err, "", "stderr: {err}");
    assert_eq!(out, "select 1\n\\echo c-meta\nc-meta\n");
}

#[test]
fn pset_cli_errors_match_c_psql_prefix_and_exit_1() {
    let (rc, out, err) = psql(&["-X", "-P", "bogus", "-h", NOSOCK, "-p", "1"]);
    assert_eq!(rc, 1);
    assert_eq!(out, "");
    assert_eq!(
        err,
        "psql: error: \\pset: unknown option: bogus\n\
psql: error: could not set printing parameter \"bogus\"\n"
    );

    let (rc, out, err) = psql(&["-X", "--pset=format=bogus", "-h", NOSOCK, "-p", "1"]);
    assert_eq!(rc, 1);
    assert_eq!(out, "");
    assert_eq!(
        err,
        "psql: error: \\pset: allowed formats are aligned, asciidoc, csv, html, latex, latex-longtable, troff-ms, unaligned, wrapped\n\
psql: error: could not set printing parameter \"format\"\n"
    );

    let (rc, _, err) = psql(&["-X", "-P", "tuples_only=maybe", "-h", NOSOCK, "-p", "1"]);
    assert_eq!(rc, 1);
    assert_eq!(
        err,
        "psql: error: unrecognized value \"maybe\" for \"tuples_only\": Boolean expected\n\
psql: error: could not set printing parameter \"tuples_only\"\n"
    );

    let (rc, _, err) = psql(&["-X", "-P", "expanded=maybe", "-h", NOSOCK, "-p", "1"]);
    assert_eq!(rc, 1);
    assert_eq!(
        err,
        "psql: error: unrecognized value \"maybe\" for \"expanded\"\n\
Available values are: on, off, auto.\n\
psql: error: could not set printing parameter \"expanded\"\n"
    );
}

#[test]
fn output_format_and_password_flags_are_accepted_before_connect() {
    let cases: &[&[&str]] = &[
        &["-P", "null=(null)"],
        &["--pset=format=csv"],
        &["--pset", "expanded"],
        &["-F", ","],
        &["--field-separator", ","],
        &["-R", ";"],
        &["--record-separator", ";"],
        &["-z"],
        &["--field-separator-zero"],
        &["-0"],
        &["--record-separator-zero"],
        &["--csv"],
        &["-w"],
        &["--no-password"],
        &["-T", "class=x"],
        &["--table-attr=border=1"],
        &["-Pfieldsep=,", "--csv", "-w"],
        &["-H"],
        &["--html"],
        &["-P", "format=html"],
        &["-P", "format=asciidoc"],
        &["-P", "format=latex"],
        &["-P", "format=latex-longtable"],
        &["-P", "format=troff-ms"],
        &["-H", "-T", "class=x"],
        &["-o", "/dev/null"],
        &["--output=/dev/null"],
    ];
    for case in cases {
        let mut args = case.to_vec();
        args.extend(["-h", NOSOCK, "-p", "1"]);
        let (rc, _, err) = psql(&args);
        assert_eq!(rc, 2, "{case:?}: expected connect failure, stderr: {err}");
        assert!(
            !err.contains("option") && !err.contains("printing parameter"),
            "{case:?}: {err}"
        );
    }
}

fn psql_without_tty(args: &[&str]) -> (i32, String, String) {
    let mut cmd = Command::new(env!("CARGO_BIN_EXE_psql"));
    cmd.args(args)
        .env_remove("PGPASSWORD")
        .env_remove("PGPASSFILE")
        .env("PSQL_INTERACTIVE", "0")
        .stdin(Stdio::null());
    #[cfg(unix)]
    {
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
    let out = cmd.output().expect("run psql");
    (
        out.status.code().unwrap_or(-1),
        String::from_utf8_lossy(&out.stdout).into_owned(),
        String::from_utf8_lossy(&out.stderr).into_owned(),
    )
}

#[test]
fn html_flags_are_accepted_and_password_flags_prompt_before_connect() {
    for flag in ["-H", "--html"] {
        let (rc, out, err) = psql(&["-X", flag, "-h", NOSOCK, "-p", "1"]);
        assert_eq!(rc, 2, "{flag}: expected connect failure, stderr: {err}");
        assert_eq!(out, "", "{flag}");
        assert!(!err.contains("not supported"), "{flag}: {err}");
    }
    for flag in ["-W", "--password"] {
        let (rc, out, err) = psql_without_tty(&["-X", flag, "-h", NOSOCK, "-p", "1"]);
        assert_eq!(rc, 2, "{flag}: expected connect failure, stderr: {err}");
        assert_eq!(out, "", "{flag}");
        assert!(err.starts_with("Password: \n"), "{flag}: {err}");
        assert!(!err.contains("not supported"), "{flag}: {err}");
    }
}

#[test]
fn later_format_and_no_password_flags_override_html_and_password() {
    // A later format option overrides -H like C psql's argv ordering.
    for case in [
        &["-H", "-P", "format=aligned"][..],
        &["-H", "--csv"][..],
        &["-H", "-A"][..],
        &["--csv", "-H"][..],
        &["-P", "format=aligned", "-H"][..],
        &["-W", "-w"][..],
        &["--password", "--no-password"][..],
    ] {
        let mut args = case.to_vec();
        args.extend(["-h", NOSOCK, "-p", "1"]);
        let (rc, _, err) = psql(&args);
        assert_eq!(rc, 2, "{case:?}: expected connect failure, stderr: {err}");
        assert!(
            !err.contains("not supported") && !err.contains("printing parameter"),
            "{case:?}: {err}"
        );
    }
}
