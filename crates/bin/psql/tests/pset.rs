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

fn row_description_compact() -> Vec<u8> {
    let mut b = 3u16.to_be_bytes().to_vec();
    for (name, oid, typlen) in [
        ("ab\nc", 25u32, -1i16),
        ("a\nbc", 25u32, -1i16),
        ("n", 23u32, 4i16),
    ] {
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

fn row_description_special() -> Vec<u8> {
    let mut b = 3u16.to_be_bytes().to_vec();
    for (name, oid, typlen) in [("a", 23u32, 4i16), ("b", 25u32, -1i16), ("c", 25u32, -1i16)] {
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

fn row_description_html() -> Vec<u8> {
    let mut b = 4u16.to_be_bytes().to_vec();
    for (name, oid, typlen) in [
        ("a&title", 25u32, -1i16),
        ("junk", 25u32, -1i16),
        ("empty", 25u32, -1i16),
        ("n", 23u32, 4i16),
    ] {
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
                    if body.starts_with(b"select compact") {
                        send_msg(&mut stream, b'T', &row_description_compact())?;
                        send_msg(
                            &mut stream,
                            b'D',
                            &data_row(&[Some("xx"), Some("yyyyyyyy"), Some("1")]),
                        )?;
                        send_msg(
                            &mut stream,
                            b'D',
                            &data_row(&[Some("日本"), None, Some("22")]),
                        )?;
                        send_msg(
                            &mut stream,
                            b'D',
                            &data_row(&[Some("longtext"), Some("β"), Some("3")]),
                        )?;
                    } else if body.starts_with(b"select special") {
                        send_msg(&mut stream, b'T', &row_description_special())?;
                        send_msg(
                            &mut stream,
                            b'D',
                            &data_row(&[Some("1"), Some("x,y"), Some("say \"hi\"")]),
                        )?;
                        send_msg(
                            &mut stream,
                            b'D',
                            &data_row(&[Some("2"), Some("line1\nline2"), None]),
                        )?;
                    } else if body.starts_with(b"select html") {
                        send_msg(&mut stream, b'T', &row_description_html())?;
                        send_msg(
                            &mut stream,
                            b'D',
                            &data_row(&[
                                Some("some\"text"),
                                Some("  <foo>\n<bar>"),
                                Some("   "),
                                Some("1"),
                            ]),
                        )?;
                        send_msg(
                            &mut stream,
                            b'D',
                            &data_row(&[
                                Some("some\"text"),
                                Some("  <foo>\n<bar>"),
                                Some("   "),
                                Some("2"),
                            ]),
                        )?;
                    } else {
                        send_msg(&mut stream, b'T', &row_description())?;
                        send_msg(&mut stream, b'D', &data_row(&[Some("1"), None]))?;
                        send_msg(&mut stream, b'D', &data_row(&[Some("2"), Some("x")]))?;
                    }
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
    run_pset_script_with_args(script, &[])
}

fn run_pset_script_with_args(script: &str, extra_args: &[&str]) -> (i32, String, String) {
    run_pset_script_inner(script, extra_args, true)
}

/// Run a script without `-q` so `\pset`/`\H`/`\C`/`\T`/`\f`
/// informational messages are exercised.
fn run_pset_script_verbose(script: &str, extra_args: &[&str]) -> (i32, String, String) {
    run_pset_script_inner(script, extra_args, false)
}

fn run_pset_script_inner(script: &str, extra_args: &[&str], quiet: bool) -> (i32, String, String) {
    use std::sync::atomic::{AtomicUsize, Ordering};
    static NEXT_ID: AtomicUsize = AtomicUsize::new(0);
    let (port, server) = start_fake_pg();
    let id = NEXT_ID.fetch_add(1, Ordering::Relaxed);
    let dir = std::env::temp_dir().join(format!("pgrust-psql-pset-{}-{}", std::process::id(), id));
    std::fs::create_dir_all(&dir).expect("create temp dir");
    let path = dir.join("script.sql");
    std::fs::write(&path, script).expect("write script");
    let script_file = std::fs::File::open(&path).expect("open script");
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
    let out = cmd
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
fn pset_invalid_format_and_unknown_options_error_clearly() {
    let (rc, out, err) = run_pset_script(
        "\\pset format bogus\n\\pset format a\n\\pset bogus x\n\\pset null '(null)'\nselect * from t;\n",
    );
    assert_eq!(rc, 0, "stderr: {err}");
    assert!(
        err.contains("\\pset: allowed formats are aligned, asciidoc, csv, html, latex, latex-longtable, troff-ms, unaligned, wrapped"),
        "{err}"
    );
    assert!(
        err.contains(
            "\\pset: ambiguous abbreviation \"a\" matches both \"aligned\" and \"asciidoc\""
        ),
        "{err}"
    );
    assert!(err.contains("\\pset: unknown option: bogus"), "{err}");
    assert!(out.contains("1 | (null)"), "{out}");
}

#[test]
fn pset_format_csv_renders_and_lists_csv() {
    let (rc, out, err) = run_pset_script("\\pset format csv\n\\pset\nselect * from t;\n");
    assert_eq!(rc, 0, "stderr: {err}");
    assert_eq!(err, "", "stderr: {err}");
    assert!(out.contains("format                   csv\n"), "{out}");
    assert!(out.ends_with("a,b\n1,\n2,x\n"), "{out}");
}

#[test]
fn cli_pset_applies_multiple_settings_and_forms() {
    let (rc, out, err) = run_pset_script_with_args(
        "select * from t;\n",
        &[
            "-P",
            "null=(null)",
            "--pset=tuples_only=on",
            "-Pformat=unaligned",
            "--pset",
            "fieldsep=,",
        ],
    );
    assert_eq!(rc, 0, "stderr: {err}");
    assert_eq!(err, "", "stderr: {err}");
    assert_eq!(out, "1,(null)\n2,x\n");
}

#[test]
fn cli_pset_toggle_without_value_and_quiet_info() {
    let (rc, out, err) = run_pset_script_with_args("select * from t;\n", &["-P", "expanded"]);
    assert_eq!(rc, 0, "stderr: {err}");
    assert_eq!(err, "", "stderr: {err}");
    assert_eq!(
        out,
        "-[ RECORD 1 ]\na | 1\nb | \n-[ RECORD 2 ]\na | 2\nb | x\n\n"
    );
}

#[test]
fn cli_csv_flag_basic_tuples_null_expanded_and_separator() {
    let (rc, out, err) = run_pset_script_with_args("select * from t;\n", &["--csv"]);
    assert_eq!(rc, 0, "stderr: {err}");
    assert_eq!(out, "a,b\n1,\n2,x\n");

    let (rc, out, err) =
        run_pset_script_with_args("select * from t;\n", &["--csv", "-P", "null=NULL"]);
    assert_eq!(rc, 0, "stderr: {err}");
    assert_eq!(out, "a,b\n1,NULL\n2,x\n");

    let (rc, out, err) =
        run_pset_script_with_args("select * from t;\n", &["--csv", "--pset=tuples_only=on"]);
    assert_eq!(rc, 0, "stderr: {err}");
    assert_eq!(out, "1,\n2,x\n");

    let (rc, out, err) =
        run_pset_script_with_args("select * from t;\n", &["--csv", "-P", "expanded=on"]);
    assert_eq!(rc, 0, "stderr: {err}");
    assert_eq!(out, "a,1\nb,\na,2\nb,x\n");

    let (rc, out, err) =
        run_pset_script_with_args("select * from t;\n", &["--csv", "-P", "csv_fieldsep=;"]);
    assert_eq!(rc, 0, "stderr: {err}");
    assert_eq!(out, "a;b\n1;\n2;x\n");
}

#[test]
fn cli_csv_quotes_special_fields_like_c_print_csv() {
    let (rc, out, err) = run_pset_script_with_args("select special;\n", &["--csv"]);
    assert_eq!(rc, 0, "stderr: {err}");
    assert_eq!(err, "", "stderr: {err}");
    assert_eq!(
        out,
        "a,b,c\n1,\"x,y\",\"say \"\"hi\"\"\"\n2,\"line1\nline2\",\n"
    );
}

#[test]
fn cli_field_and_record_separator_flags() {
    let (rc, out, err) =
        run_pset_script_with_args("select * from t;\n", &["-A", "-t", "-F", ",", "-R", ";"]);
    assert_eq!(rc, 0, "stderr: {err}");
    assert_eq!(err, "", "stderr: {err}");
    assert_eq!(out, "1,;2,x\n");

    let (rc, out, err) = run_pset_script_with_args(
        "select * from t;\n",
        &["-A", "-t", "-F", ",", "-R", ";", "-F", ":"],
    );
    assert_eq!(rc, 0, "stderr: {err}");
    assert_eq!(out, "1:;2:x\n");

    // -z after -F overrides with zero-byte field separator.
    let (rc, out, err) = run_pset_script_with_args(
        "select * from t;\n",
        &["-A", "-t", "-F", ",", "-z", "-R", ";"],
    );
    assert_eq!(rc, 0, "stderr: {err}");
    assert_eq!(out.as_bytes(), b"1\0;2\0x\n");

    // -z then -F restores the explicit separator.
    let (rc, out, err) =
        run_pset_script_with_args("select * from t;\n", &["-A", "-t", "-z", "-F", ","]);
    assert_eq!(rc, 0, "stderr: {err}");
    assert_eq!(out, "1,\n2,x\n");
}

#[test]
fn cli_zero_separator_flags() {
    let (rc, out, err) = run_pset_script_with_args("select * from t;\n", &["-A", "-t", "-z", "-0"]);
    assert_eq!(rc, 0, "stderr: {err}");
    assert_eq!(err, "", "stderr: {err}");
    assert_eq!(out.as_bytes(), b"1\0\02\0x\0");

    let (rc, out, err) = run_pset_script_with_args("select * from t;\n", &["-A", "-t", "-z"]);
    assert_eq!(rc, 0, "stderr: {err}");
    assert_eq!(out.as_bytes(), b"1\0\n2\0x\n");
}

#[test]
fn cli_no_password_flag_is_accepted() {
    for flag in ["-w", "--no-password"] {
        let (rc, out, err) = run_pset_script_with_args("select * from t;\n", &[flag]);
        assert_eq!(rc, 0, "{flag} stderr: {err}");
        assert_eq!(err, "", "{flag} stderr: {err}");
        assert_eq!(
            out, " a | b \n---+---\n 1 | \n 2 | x\n(2 rows)\n\n",
            "{flag}"
        );
    }
}

#[test]
fn pset_wrapped_renders_newline_and_wrap_markers() {
    let (rc, out, err) = run_pset_script(
        "\\pset null (null)\n\\pset format wrapped\n\\pset columns 24\nselect compact;\n",
    );
    assert_eq!(rc, 0, "stderr: {err}");
    assert_eq!(err, "", "stderr: {err}");
    assert_eq!(out, "   ab   +|    a    +| n \n    c    |    bc    |   \n---------+----------+---\n xx      | yyyyyyyy | 1\n 日本    | (null)   | 2.\n         |          |.2\n longtex.| β        | 3\n.t       |          | \n(3 rows)\n\n");
}

#[test]
fn pset_old_ascii_linestyle_renders_like_c() {
    let (rc, out, err) = run_pset_script(
        "\\pset null (null)\n\\pset linestyle old-ascii\n\\pset border 1\nselect compact;\n",
    );
    assert_eq!(rc, 0, "stderr: {err}");
    assert_eq!(err, "", "stderr: {err}");
    assert_eq!(out, "    ab    |    a     | n  \n+   c     |+   bc    |+   \n----------+----------+----\n xx       | yyyyyyyy |  1\n 日本     | (null)   | 22\n longtext | β        |  3\n(3 rows)\n\n");
}

#[test]
fn pset_unicode_linestyle_double_borders_render_like_c() {
    let (rc, out, err) = run_pset_script(
        "\\pset null (null)\n\\pset linestyle unicode\n\\pset border 2\n\\pset unicode_border_linestyle double\n\\pset unicode_column_linestyle double\n\\pset unicode_header_linestyle double\nselect compact;\n",
    );
    assert_eq!(rc, 0, "stderr: {err}");
    assert_eq!(err, "", "stderr: {err}");
    assert_eq!(out, "╔══════════╦══════════╦════╗\n║    ab   ↵║    a    ↵║ n  ║\n║    c     ║    bc    ║    ║\n╠══════════╬══════════╬════╣\n║ xx       ║ yyyyyyyy ║  1 ║\n║ 日本     ║ (null)   ║ 22 ║\n║ longtext ║ β        ║  3 ║\n╚══════════╩══════════╩════╝\n(3 rows)\n\n");
}

#[test]
fn pset_expanded_unicode_xheader_width_column_renders_like_c() {
    let (rc, out, err) = run_pset_script(
        "\\pset null (null)\n\\pset linestyle unicode\n\\pset border 2\n\\pset expanded on\n\\pset columns 12\n\\pset xheader_width column\nselect compact;\n",
    );
    assert_eq!(rc, 0, "stderr: {err}");
    assert_eq!(err, "", "stderr: {err}");
    assert_eq!(out, "┌─[ RECORD 1 ]\n│ ab↵│ xx       │\n│ c  │          │\n│ a ↵│ yyyyyyyy │\n│ bc │          │\n│ n  │ 1        │\n├─[ RECORD 2 ]\n│ ab↵│ 日本     │\n│ c  │          │\n│ a ↵│ (null)   │\n│ bc │          │\n│ n  │ 22       │\n├─[ RECORD 3 ]\n│ ab↵│ longtext │\n│ c  │          │\n│ a ↵│ β        │\n│ bc │          │\n│ n  │ 3        │\n└────┘\n\n");
}

#[test]
fn pset_expanded_wrapped_old_ascii_renders_like_c() {
    let (rc, out, err) = run_pset_script(
        "\\pset null (null)\n\\pset linestyle old-ascii\n\\pset format wrapped\n\\pset expanded on\n\\pset border 2\n\\pset columns 14\nselect compact;\n",
    );
    assert_eq!(rc, 0, "stderr: {err}");
    assert_eq!(err, "", "stderr: {err}");
    assert_eq!(out, "+-[ RECORD 1 ]-+\n| ab | xx      |\n|+c  ;         |\n| a  | yyyyyyy |\n|+bc ; y       |\n| n  | 1       |\n+-[ RECORD 2 ]-+\n| ab | 日本    |\n|+c  ;         |\n| a  | (null)  |\n|+bc ;         |\n| n  | 22      |\n+-[ RECORD 3 ]-+\n| ab | longtex |\n|+c  ; t       |\n| a  | β       |\n|+bc ;         |\n| n  | 3       |\n+----+---------+\n\n");
}

#[test]
fn pset_listing_reports_wrapped_linestyle_and_xheader_width() {
    let (rc, out, err) = run_pset_script(
        "\\pset format wrapped\n\\pset linestyle unicode\n\\pset xheader_width 12\n\\pset\n",
    );
    assert_eq!(rc, 0, "stderr: {err}");
    assert_eq!(err, "", "stderr: {err}");
    assert!(out.contains("format                   wrapped\n"), "{out}");
    assert!(out.contains("linestyle                unicode\n"), "{out}");
    assert!(out.contains("xheader_width            12\n"), "{out}");
}

#[test]
fn pset_rejects_bad_linestyle_and_xheader_width() {
    let (rc, out, err) = run_pset_script(
        "\\pset linestyle bogus\n\\pset xheader_width 0\n\\pset xheader_width foo\n",
    );
    assert_eq!(rc, 0, "stderr: {err}");
    assert_eq!(out, "");
    assert!(
        err.contains("\\pset: allowed line styles are ascii, old-ascii, unicode"),
        "{err}"
    );
    assert!(
        err.contains("allowed xheader_width values are \"full\" (default), \"column\", \"page\", or a number specifying the exact width"),
        "{err}"
    );
}

#[test]
fn cli_pset_wrapped_old_ascii_and_table_attr_flags() {
    let (rc, out, err) = run_pset_script_with_args(
        "select compact;\n",
        &[
            "-P",
            "null=(null)",
            "-P",
            "format=wrapped",
            "-P",
            "columns=24",
            "-P",
            "linestyle=old-ascii",
        ],
    );
    assert_eq!(rc, 0, "stderr: {err}");
    assert_eq!(err, "", "stderr: {err}");
    assert_eq!(out, "   ab    |    a     | n \n+   c    |+   bc    |+  \n---------+----------+---\n xx      | yyyyyyyy | 1\n 日本    | (null)   | 2 \n                    ; 2\n longtex | β        | 3\n t                    \n(3 rows)\n\n");

    let basic = " a | b \n---+---\n 1 | \n 2 | x\n(2 rows)\n\n";
    for args in [
        &["-T", "border=1"][..],
        &["--table-attr=class=x"][..],
        &["-P", "tableattr=lr"][..],
    ] {
        let (rc, out, err) = run_pset_script_with_args("select * from t;\n", args);
        assert_eq!(rc, 0, "{args:?} stderr: {err}");
        assert_eq!(err, "", "{args:?} stderr: {err}");
        assert_eq!(out, basic, "{args:?}");
    }
}

#[test]
fn pset_format_html_renders_and_lists_html() {
    let (rc, out, err) = run_pset_script("\\pset format html\n\\pset\nselect * from t;\n");
    assert_eq!(rc, 0, "stderr: {err}");
    assert_eq!(err, "", "stderr: {err}");
    assert!(out.contains("format                   html\n"), "{out}");
    assert!(
        out.ends_with(
            "<table border=\"1\">\n  <tr>\n    <th align=\"center\">a</th>\n    <th align=\"center\">b</th>\n  </tr>\n  <tr valign=\"top\">\n    <td align=\"right\">1</td>\n    <td align=\"left\">&nbsp; </td>\n  </tr>\n  <tr valign=\"top\">\n    <td align=\"right\">2</td>\n    <td align=\"left\">x</td>\n  </tr>\n</table>\n<p>(2 rows)<br />\n</p>\n"
        ),
        "{out}"
    );
}

#[test]
fn pset_html_escapes_cells_headers_whitespace_and_newlines() {
    let (rc, out, err) = run_pset_script(
        "\\pset format html\n\\pset border 0\n\\pset tableattr class=x\n\\pset title 'T & <t>'\nselect html;\n",
    );
    assert_eq!(rc, 0, "stderr: {err}");
    assert_eq!(err, "", "stderr: {err}");
    assert_eq!(
        out,
        "<table border=\"0\" class=x>\n  <caption>T &amp; &lt;t&gt;</caption>\n  <tr>\n    <th align=\"center\">a&amp;title</th>\n    <th align=\"center\">junk</th>\n    <th align=\"center\">empty</th>\n    <th align=\"center\">n</th>\n  </tr>\n  <tr valign=\"top\">\n    <td align=\"left\">some&quot;text</td>\n    <td align=\"left\">&nbsp;&nbsp;&lt;foo&gt;<br />\n&lt;bar&gt;</td>\n    <td align=\"left\">&nbsp; </td>\n    <td align=\"right\">1</td>\n  </tr>\n  <tr valign=\"top\">\n    <td align=\"left\">some&quot;text</td>\n    <td align=\"left\">&nbsp;&nbsp;&lt;foo&gt;<br />\n&lt;bar&gt;</td>\n    <td align=\"left\">&nbsp; </td>\n    <td align=\"right\">2</td>\n  </tr>\n</table>\n<p>(2 rows)<br />\n</p>\n"
    );
}

#[test]
fn pset_html_tuples_only_footer_off_and_null_display() {
    let (rc, out, err) = run_pset_script(
        "\\pset format html\n\\pset null '<NULL>'\n\\pset tuples_only on\nselect * from t;\n",
    );
    assert_eq!(rc, 0, "stderr: {err}");
    assert_eq!(err, "", "stderr: {err}");
    assert_eq!(
        out,
        "<table border=\"1\">\n  <tr valign=\"top\">\n    <td align=\"right\">1</td>\n    <td align=\"left\">&lt;NULL&gt;</td>\n  </tr>\n  <tr valign=\"top\">\n    <td align=\"right\">2</td>\n    <td align=\"left\">x</td>\n  </tr>\n</table>\n\n"
    );

    let (rc, out, err) = run_pset_script(
        "\\pset format html\n\\pset footer off\n\\pset title 'T'\nselect * from t;\n",
    );
    assert_eq!(rc, 0, "stderr: {err}");
    assert_eq!(err, "", "stderr: {err}");
    assert!(out.contains("  <caption>T</caption>\n"), "{out}");
    assert!(out.ends_with("</table>\n\n"), "{out}");
    assert!(!out.contains("<p>"), "{out}");
}

#[test]
fn pset_html_expanded_vertical_and_auto_stay_horizontal() {
    let (rc, out, err) = run_pset_script(
        "\\pset format html\n\\pset null (null)\n\\pset expanded on\n\\pset tableattr lr\nselect * from t;\n",
    );
    assert_eq!(rc, 0, "stderr: {err}");
    assert_eq!(err, "", "stderr: {err}");
    assert_eq!(
        out,
        "<table border=\"1\" lr>\n\n  <tr><td colspan=\"2\" align=\"center\">Record 1</td></tr>\n  <tr valign=\"top\">\n    <th>a</th>\n    <td align=\"right\">1</td>\n  </tr>\n  <tr valign=\"top\">\n    <th>b</th>\n    <td align=\"left\">(null)</td>\n  </tr>\n\n  <tr><td colspan=\"2\" align=\"center\">Record 2</td></tr>\n  <tr valign=\"top\">\n    <th>a</th>\n    <td align=\"right\">2</td>\n  </tr>\n  <tr valign=\"top\">\n    <th>b</th>\n    <td align=\"left\">x</td>\n  </tr>\n</table>\n\n"
    );

    let (rc, out, err) = run_pset_script(
        "\\pset format html\n\\pset expanded auto\n\\pset columns 1\nselect * from t;\n",
    );
    assert_eq!(rc, 0, "stderr: {err}");
    assert_eq!(err, "", "stderr: {err}");
    assert!(out.starts_with("<table border=\"1\">\n  <tr>\n"), "{out}");
    assert!(!out.contains("Record 1"), "{out}");
}

#[test]
fn cli_html_table_attr_and_format_override_order() {
    let html_t = "<table border=\"1\">\n  <tr>\n    <th align=\"center\">a</th>\n    <th align=\"center\">b</th>\n  </tr>\n  <tr valign=\"top\">\n    <td align=\"right\">1</td>\n    <td align=\"left\">&nbsp; </td>\n  </tr>\n  <tr valign=\"top\">\n    <td align=\"right\">2</td>\n    <td align=\"left\">x</td>\n  </tr>\n</table>\n<p>(2 rows)<br />\n</p>\n";
    for args in [
        &["-H"][..],
        &["--html"][..],
        &["-P", "format=html"][..],
        &["--pset=format=html"][..],
    ] {
        let (rc, out, err) = run_pset_script_with_args("select * from t;\n", args);
        assert_eq!(rc, 0, "{args:?} stderr: {err}");
        assert_eq!(err, "", "{args:?} stderr: {err}");
        assert_eq!(out, html_t, "{args:?}");
    }
    for args in [
        &["-H", "-T", "class=x"][..],
        &["--html", "--table-attr=class=x"][..],
        &["-P", "format=html", "-P", "tableattr=class=x"][..],
    ] {
        let (rc, out, err) = run_pset_script_with_args("select * from t;\n", args);
        assert_eq!(rc, 0, "{args:?} stderr: {err}");
        assert_eq!(err, "", "{args:?} stderr: {err}");
        assert!(
            out.starts_with("<table border=\"1\" class=x>\n"),
            "{args:?}: {out}"
        );
    }
    // Later format options override -H; an earlier format is overridden by -H.
    let (rc, out, err) = run_pset_script_with_args("select * from t;\n", &["-H", "--csv"]);
    assert_eq!((rc, err.as_str()), (0, ""), "{err}");
    assert_eq!(out, "a,b\n1,\n2,x\n");
    let (rc, out, err) = run_pset_script_with_args("select * from t;\n", &["--csv", "-H"]);
    assert_eq!((rc, err.as_str()), (0, ""), "{err}");
    assert_eq!(out, html_t);
    let (rc, out, err) =
        run_pset_script_with_args("select * from t;\n", &["-H", "-P", "format=aligned"]);
    assert_eq!((rc, err.as_str()), (0, ""), "{err}");
    assert_eq!(out, " a | b \n---+---\n 1 | \n 2 | x\n(2 rows)\n\n");
    // \pset format accepts C's unique "h" prefix for html.
    let (rc, out, err) = run_pset_script("\\pset format h\n\\pset\n");
    assert_eq!(rc, 0, "stderr: {err}");
    assert_eq!(err, "", "stderr: {err}");
    assert!(out.contains("format                   html\n"), "{out}");
}

#[test]
fn pset_new_formats_render_like_c() {
    let cases: &[(&str, &str)] = &[
        (
            "\\pset format asciidoc\nselect * from t;\n",
            r#"
[options="header",cols=">l,<l",frame="none"]
|====
^l|a ^l|b
|1 |
|2 |x
|====

....
(2 rows)
....
"#,
        ),
        (
            "\\pset format latex\nselect * from t;\n",
            r#"\begin{tabular}{r | l}
\textit{a} & \textit{b} \\
\hline
1 &  \\
2 & x \\
\end{tabular}

\noindent (2 rows) \\

"#,
        ),
        (
            "\\pset format latex-longtable\nselect * from t;\n",
            r#"\begin{longtable}{r | l}
\small\textbf{\textit{a}} & \small\textbf{\textit{b}} \\
\midrule
\endfirsthead
\small\textbf{\textit{a}} & \small\textbf{\textit{b}} \\
\midrule
\endhead
\raggedright{1}
&
\raggedright{} \tabularnewline
\raggedright{2}
&
\raggedright{x} \tabularnewline
\end{longtable}
"#,
        ),
        (
            "\\pset format troff-ms\nselect * from t;\n",
            ".LP\n.TS\ncenter;\nr | l.\n\\fIa\\fP\t\\fIb\\fP\n_\n1\t\n2\tx\n.TE\n.DS L\n(2 rows)\n.DE\n",
        ),
    ];
    for (script, expected) in cases {
        let (rc, out, err) = run_pset_script(script);
        assert_eq!(rc, 0, "{script}: stderr: {err}");
        assert_eq!(err, "", "{script}: stderr: {err}");
        assert_eq!(&out, expected, "{script}");
    }
}

#[test]
fn pset_new_formats_expanded_and_tuples_routing() {
    let cases: &[(&str, &str)] = &[
        (
            "\\pset format asciidoc\n\\pset expanded on\nselect * from t;\n",
            concat!(
                r#"
[cols="h,l",frame="none"]
|====
2+^|Record 1
<l|a >l|1
<l|b <l|"#,
                " \n",
                r#"2+^|Record 2
<l|a >l|2
<l|b <l|x
|====
"#
            ),
        ),
        (
            "\\pset format latex\n\\pset expanded on\nselect * from t;\n",
            concat!(
                r#"\begin{tabular}{c|l}
\multicolumn{2}{c}{\textit{Record 1}} \\
\hline
a & 1 \\
b &  \\
\multicolumn{2}{c}{\textit{Record 2}} \\
\hline
a & 2 \\
b & x \\
\end{tabular}

\noindent"#,
                " \n"
            ),
        ),
        (
            "\\pset format latex-longtable\n\\pset expanded on\nselect * from t;\n",
            concat!(
                r#"\begin{tabular}{c|l}
\multicolumn{2}{c}{\textit{Record 1}} \\
\hline
a & 1 \\
b &  \\
\multicolumn{2}{c}{\textit{Record 2}} \\
\hline
a & 2 \\
b & x \\
\end{tabular}

\noindent"#,
                " \n"
            ),
        ),
        (
            "\\pset format troff-ms\n\\pset expanded on\nselect * from t;\n",
            ".LP\n.TS\ncenter;\nc s.\n\\fIRecord 1\\fP\n_\n.T&\nc | l.\na\t1\nb\t\n.T&\nc s.\n\\fIRecord 2\\fP\n_\n.T&\nc | l.\na\t2\nb\tx\n.TE\n.DS L\n.DE\n",
        ),
        (
            "\\pset format asciidoc\n\\pset expanded auto\n\\pset columns 1\nselect * from t;\n",
            r#"
[options="header",cols=">l,<l",frame="none"]
|====
^l|a ^l|b
|1 |
|2 |x
|====

....
(2 rows)
....
"#,
        ),
    ];
    for (script, expected) in cases {
        let (rc, out, err) = run_pset_script(script);
        assert_eq!(rc, 0, "{script}: stderr: {err}");
        assert_eq!(err, "", "{script}: stderr: {err}");
        assert_eq!(&out, expected, "{script}");
    }
}

#[test]
fn pset_listing_and_prefixes_cover_new_formats() {
    for (fmt, prefix) in [
        ("asciidoc", "as"),
        ("latex", "l"),
        ("latex-longtable", "latex-l"),
        ("troff-ms", "t"),
    ] {
        let (rc, out, err) = run_pset_script(&format!("\\pset format {prefix}\n\\pset\n"));
        assert_eq!(rc, 0, "{fmt}: stderr: {err}");
        assert_eq!(err, "", "{fmt}: stderr: {err}");
        assert!(
            out.contains(&format!("format                   {fmt}\n")),
            "{fmt}: {out}"
        );
    }
    let (rc, out, err) = run_pset_script("\\pset format l\n\\pset\n");
    assert_eq!(rc, 0, "stderr: {err}");
    assert_eq!(err, "", "stderr: {err}");
    assert!(out.contains("format                   latex\n"), "{out}");
    let (rc, out, err) = run_pset_script("\\pset format latex-longtable\n\\pset\n");
    assert_eq!(rc, 0, "stderr: {err}");
    assert_eq!(err, "", "stderr: {err}");
    assert!(
        out.contains("format                   latex-longtable\n"),
        "{out}"
    );
}

const HTML_T_BASIC: &str = "<table border=\"1\">\n  <tr>\n    <th align=\"center\">a</th>\n    <th align=\"center\">b</th>\n  </tr>\n  <tr valign=\"top\">\n    <td align=\"right\">1</td>\n    <td align=\"left\">&nbsp; </td>\n  </tr>\n  <tr valign=\"top\">\n    <td align=\"right\">2</td>\n    <td align=\"left\">x</td>\n  </tr>\n</table>\n<p>(2 rows)<br />\n</p>\n";

#[test]
fn meta_h_and_html_toggle_and_ordering() {
    let aligned = " a | b \n---+---\n 1 | \n 2 | x\n(2 rows)\n\n";
    for script in ["\\H\nselect * from t;\n", "\\html\nselect * from t;\n"] {
        let (rc, out, err) = run_pset_script(script);
        assert_eq!(rc, 0, "{script}: stderr: {err}");
        assert_eq!(err, "", "{script}: stderr: {err}");
        assert_eq!(out, HTML_T_BASIC, "{script}");
    }
    let (rc, out, err) = run_pset_script("\\H\n\\H\nselect * from t;\n");
    assert_eq!(rc, 0, "stderr: {err}");
    assert_eq!(err, "", "stderr: {err}");
    assert_eq!(out, aligned);

    // \H switches any non-html format to html; html toggles back to aligned.
    let (rc, out, err) = run_pset_script("\\pset format latex\n\\H\nselect * from t;\n");
    assert_eq!(rc, 0, "stderr: {err}");
    assert_eq!(err, "", "stderr: {err}");
    assert_eq!(out, HTML_T_BASIC);
    let (rc, out, err) = run_pset_script("\\pset format html\n\\H\nselect * from t;\n");
    assert_eq!(rc, 0, "stderr: {err}");
    assert_eq!(err, "", "stderr: {err}");
    assert_eq!(out, aligned);

    // CLI format overrides and script overrides follow argv/script order.
    let (rc, out, err) =
        run_pset_script_with_args("\\pset format latex\nselect * from t;\n", &["-H"]);
    assert_eq!(rc, 0, "stderr: {err}");
    assert_eq!(err, "", "stderr: {err}");
    assert!(out.starts_with("\\begin{tabular}{r | l}\n"), "{out}");
    let (rc, out, err) =
        run_pset_script_with_args("\\H\nselect * from t;\n", &["-P", "format=asciidoc"]);
    assert_eq!(rc, 0, "stderr: {err}");
    assert_eq!(err, "", "stderr: {err}");
    assert_eq!(out, HTML_T_BASIC);
    let (rc, out, err) = run_pset_script_with_args(
        "\\pset format asciidoc\nselect * from t;\n",
        &["-P", "format=latex"],
    );
    assert_eq!(rc, 0, "stderr: {err}");
    assert_eq!(err, "", "stderr: {err}");
    assert!(out.starts_with("\n[options=\"header\""), "{out}");
}

#[test]
fn meta_c_t_f_commands_parse_and_apply() {
    // \C sets the same title used by all renderers; unquoted trailing
    // semicolons are stripped, quoted semicolons are kept.
    let (rc, out, err) = run_pset_script("\\pset format latex\n\\C 'T & <t>'\nselect * from t;\n");
    assert_eq!(rc, 0, "stderr: {err}");
    assert_eq!(err, "", "stderr: {err}");
    assert!(
        out.starts_with("\\begin{center}\nT \\& \\textless{}t\\textgreater{}\n\\end{center}\n\n\\begin{tabular}"),
        "{out}"
    );
    let (rc, out, err) = run_pset_script("\\pset format asciidoc\n\\C foo;\nselect * from t;\n");
    assert_eq!(rc, 0, "stderr: {err}");
    assert_eq!(err, "", "stderr: {err}");
    assert!(out.starts_with("\n.foo\n"), "{out}");
    let (rc, out, err) = run_pset_script("\\pset format asciidoc\n\\C 'foo;'\nselect * from t;\n");
    assert_eq!(rc, 0, "stderr: {err}");
    assert_eq!(err, "", "stderr: {err}");
    assert!(out.starts_with("\n.foo;\n"), "{out}");
    let (rc, out, err) =
        run_pset_script("\\pset format asciidoc\n\\C foo\n\\C\nselect * from t;\n");
    assert_eq!(rc, 0, "stderr: {err}");
    assert_eq!(err, "", "stderr: {err}");
    assert!(out.starts_with("\n[options="), "{out}");

    // \T sets/unsets HTML table attributes (empty string is distinct).
    let (rc, out, err) = run_pset_script("\\pset format html\n\\T class=x\nselect * from t;\n");
    assert_eq!(rc, 0, "stderr: {err}");
    assert_eq!(err, "", "stderr: {err}");
    assert!(out.starts_with("<table border=\"1\" class=x>\n"), "{out}");
    let (rc, out, err) =
        run_pset_script("\\pset format html\n\\T class=x\n\\T\nselect * from t;\n");
    assert_eq!(rc, 0, "stderr: {err}");
    assert_eq!(err, "", "stderr: {err}");
    assert_eq!(out, HTML_T_BASIC);
    let (rc, out, err) = run_pset_script("\\pset format html\n\\T ''\nselect * from t;\n");
    assert_eq!(rc, 0, "stderr: {err}");
    assert_eq!(err, "", "stderr: {err}");
    assert!(out.starts_with("<table border=\"1\" >\n"), "{out}");

    // \f sets the unaligned field separator (clearing fieldsep_zero) and
    // CLI -F can be overridden by a later script \f.
    let (rc, out, err) = run_pset_script(
        "\\pset format unaligned\n\\pset tuples_only on\n\\f ,\nselect * from t;\n",
    );
    assert_eq!(rc, 0, "stderr: {err}");
    assert_eq!(err, "", "stderr: {err}");
    assert_eq!(out, "1,\n2,x\n");
    let (rc, out, err) = run_pset_script_with_args(
        "\\pset format unaligned\n\\pset tuples_only on\nselect * from t;\n",
        &["-F", ","],
    );
    assert_eq!(rc, 0, "stderr: {err}");
    assert_eq!(err, "", "stderr: {err}");
    assert_eq!(out, "1,\n2,x\n");
    let (rc, out, err) = run_pset_script_with_args(
        "\\pset format unaligned\n\\pset tuples_only on\n\\f ;\nselect * from t;\n",
        &["-F", ","],
    );
    assert_eq!(rc, 0, "stderr: {err}");
    assert_eq!(err, "", "stderr: {err}");
    assert_eq!(out, "1;\n2;x\n");
    let (rc, out, err) = run_pset_script(
        "\\pset format unaligned\n\\pset tuples_only on\n\\pset fieldsep_zero\n\\f ,\nselect * from t;\n",
    );
    assert_eq!(rc, 0, "stderr: {err}");
    assert_eq!(err, "", "stderr: {err}");
    assert_eq!(out, "1,\n2,x\n");
}

#[test]
fn meta_commands_verbose_messages_and_extra_arg_warnings() {
    let (rc, out, err) = run_pset_script_verbose(
        "\\H\n\\C 'My Title'\n\\T class=x\n\\f ,\n\\pset format latex\n",
        &[],
    );
    assert_eq!(rc, 0, "stderr: {err}");
    assert_eq!(err, "", "stderr: {err}");
    assert_eq!(
        out,
        "Output format is html.\n\
Title is \"My Title\".\n\
Table attributes are \"class=x\".\n\
Field separator is \",\".\n\
Output format is latex.\n"
    );

    let (rc, out, err) = run_pset_script_verbose("\\C\n\\T\n\\f\n\\pset fieldsep_zero\n\\f\n", &[]);
    assert_eq!(rc, 0, "stderr: {err}");
    assert_eq!(err, "", "stderr: {err}");
    assert_eq!(
        out,
        "Title is unset.\n\
Table attributes unset.\n\
Field separator is \"|\".\n\
Field separator is zero byte.\n\
Field separator is zero byte.\n"
    );

    // Extra arguments after a successful command are reported and ignored,
    // matching C's HandleSlashCmds diagnostics.
    let (rc, out, err) = run_pset_script(
        "\\pset title T extra\n\\C Title two\n\\T class=x more\n\\f , x\n\\H bogus\n",
    );
    assert_eq!(rc, 0, "stderr: {err}");
    assert_eq!(out, "");
    assert_eq!(
        err,
        "\\pset: extra argument \"extra\" ignored\n\
\\C: extra argument \"two\" ignored\n\
\\T: extra argument \"more\" ignored\n\
\\f: extra argument \"x\" ignored\n\
\\H: extra argument \"bogus\" ignored\n"
    );
}
