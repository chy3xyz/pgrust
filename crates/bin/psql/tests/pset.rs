//! End-to-end \pset tests against a tiny fake wire server: parsing, state,
//! and rendered output for the supported formatting options.

use std::io::{Read, Write};
use std::net::{TcpListener, TcpStream};
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};

fn send_msg(stream: &mut TcpStream, t: u8, body: &[u8]) -> std::io::Result<()> {
    let mut m = vec![t];
    m.extend_from_slice(&((body.len() as u32 + 4).to_be_bytes()));
    m.extend_from_slice(body);
    stream.write_all(&m)?;
    stream.flush()
}

fn row_description() -> Vec<u8> {
    let mut b = 2u16.to_be_bytes().to_vec();
    for (name, oid, typlen) in [("a", 23u32, 4i16), ("b", 25u32, -1i16)] {
        b.extend_from_slice(name.as_bytes());
        b.push(0);
        b.extend_from_slice(&0i32.to_be_bytes()); // table oid
        b.extend_from_slice(&0i16.to_be_bytes()); // attnum
        b.extend_from_slice(&oid.to_be_bytes());
        b.extend_from_slice(&typlen.to_be_bytes());
        b.extend_from_slice(&(-1i32).to_be_bytes()); // typmod
        b.extend_from_slice(&0i16.to_be_bytes()); // format text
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
        let mut len_buf = [0u8; 4];
        stream.read_exact(&mut len_buf)?;
        let len = u32::from_be_bytes(len_buf) as usize;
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
                    send_msg(&mut stream, b'T', &row_description())?;
                    send_msg(&mut stream, b'D', &data_row(&[Some("1"), None]))?;
                    send_msg(&mut stream, b'D', &data_row(&[Some("2"), Some("x")]))?;
                    send_msg(&mut stream, b'C', b"SELECT 2\0")?;
                    send_msg(&mut stream, b'Z', b"I")?;
                }
                b'X' => return Ok(()),
                _ => {}
            }
        }
    });
    (port, handle)
}

fn run_pset_script(script: &str) -> (i32, String, String) {
    let (port, server) = start_fake_pg();
    let dir = std::env::temp_dir().join(format!(
        "pgrust-psql-pset-{}-{}",
        std::process::id(),
        script.len()
    ));
    std::fs::create_dir_all(&dir).expect("create temp dir");
    let path = dir.join("script.sql");
    std::fs::write(&path, script).expect("write script");
    let script_file = std::fs::File::open(&path).expect("open script");
    let out = Command::new(env!("CARGO_BIN_EXE_psql"))
        .args([
            "-X",
            "-q",
            "-h",
            "127.0.0.1",
            "-p",
            &port,
            "-U",
            "postgres",
            "-d",
            "postgres",
        ])
        .env_remove("PGPASSWORD")
        .env("PSQL_INTERACTIVE", "0")
        .stdin(Stdio::from(script_file))
        .output()
        .expect("run psql");
    server
        .join()
        .expect("fake server thread")
        .expect("fake server");
    let _ = std::fs::remove_file(&path);
    let _ = std::fs::remove_dir(&dir);
    (
        out.status.code().unwrap_or(-1),
        String::from_utf8_lossy(&out.stdout).into_owned(),
        String::from_utf8_lossy(&out.stderr).into_owned(),
    )
}

#[test]
fn pset_with_no_args_lists_c_compatible_defaults() {
    let (rc, out, err) = run_pset_script("\\pset\n");
    assert_eq!(rc, 0, "stderr: {err}");
    assert_eq!(err, "", "stderr: {err}");
    let expected = "\
border                   1
columns                  0
csv_fieldsep             ','
expanded                 off
fieldsep                 '|'
fieldsep_zero            off
footer                   on
format                   aligned
linestyle                ascii
null                     ''
numericlocale            off
pager                    1
pager_min_lines          0
recordsep                '\\n'
recordsep_zero           off
tableattr                
title                    
tuples_only              off
unicode_border_linestyle single
unicode_column_linestyle single
unicode_header_linestyle single
xheader_width            full
";
    assert_eq!(out, expected);
}

#[test]
fn pset_null_changes_select_rendering() {
    let (rc, out, err) = run_pset_script("\\pset null '(null)'\nselect * from t;\n");
    assert_eq!(rc, 0, "stderr: {err}");
    assert_eq!(err, "", "stderr: {err}");
    assert_eq!(
        out,
        " a |   b    \n---+--------\n 1 | (null)\n 2 | x\n(2 rows)\n\n"
    );
}

#[test]
fn pset_tuples_only_and_unaligned() {
    let (rc, out, err) =
        run_pset_script("\\pset tuples_only on\n\\pset format unaligned\nselect * from t;\n");
    assert_eq!(rc, 0, "stderr: {err}");
    assert_eq!(err, "", "stderr: {err}");
    assert_eq!(out, "1|\n2|x\n");
}

#[test]
fn pset_expanded_renders_vertical() {
    let (rc, out, err) = run_pset_script("\\pset expanded on\nselect * from t;\n");
    assert_eq!(rc, 0, "stderr: {err}");
    assert_eq!(err, "", "stderr: {err}");
    assert_eq!(
        out,
        "-[ RECORD 1 ]\na | 1\nb | \n-[ RECORD 2 ]\na | 2\nb | x\n\n"
    );
}

#[test]
fn pset_fieldsep_and_recordsep_affect_unaligned_output() {
    let (rc, out, err) = run_pset_script(
        "\\pset format unaligned\n\\pset tuples_only on\n\\pset fieldsep ','\n\\pset recordsep ';'\nselect * from t;\n",
    );
    assert_eq!(rc, 0, "stderr: {err}");
    assert_eq!(err, "", "stderr: {err}");
    assert_eq!(out, "1,;2,x\n");
}

#[test]
fn pset_unsupported_and_unknown_options_error_clearly() {
    let (rc, out, err) = run_pset_script(
        "\\pset format csv\n\\pset bogus x\n\\pset null '(null)'\nselect * from t;\n",
    );
    assert_eq!(rc, 0, "stderr: {err}");
    assert!(
        err.contains("\\pset: format \"csv\" is not supported"),
        "{err}"
    );
    assert!(err.contains("\\pset: unknown option: bogus"), "{err}");
    assert!(out.contains("1 | (null)"), "{out}");
}
