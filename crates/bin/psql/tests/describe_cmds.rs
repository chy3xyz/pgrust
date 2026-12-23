//! End-to-end tests for the W90 describe.c command families against a fake
//! PG v3 wire server: exact catalog SQL bytes, titles/headers/footers, pattern
//! validation, ECHO_HIDDEN, \o redirection, and \d relation details.

use std::io::{Read, Write};
use std::net::{TcpListener, TcpStream};
use std::process::{Command, Stdio};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

fn send_msg(stream: &mut TcpStream, t: u8, body: &[u8]) -> std::io::Result<()> {
    let mut m = vec![t];
    m.extend_from_slice(&((body.len() as u32 + 4).to_be_bytes()));
    m.extend_from_slice(body);
    stream.write_all(&m)?;
    stream.flush()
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

fn data_row(cols: &[Option<String>]) -> Vec<u8> {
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

#[derive(Clone)]
struct Fake {
    cols: Vec<(String, u32, i16)>,
    rows: Vec<Vec<Option<String>>>,
    error: Option<(&'static str, &'static str)>,
}

fn tup(cols: &[(&str, u32)], rows: &[&[&str]]) -> Fake {
    Fake {
        cols: cols
            .iter()
            .map(|(n, oid)| ((*n).to_string(), *oid, -1))
            .collect(),
        rows: rows
            .iter()
            .map(|r| {
                r.iter()
                    .map(|v| {
                        if *v == "\u{0}" {
                            None
                        } else {
                            Some((*v).to_string())
                        }
                    })
                    .collect()
            })
            .collect(),
        error: None,
    }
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
    env_extra: &[(&str, &str)],
    respond: impl Fn(&str) -> Fake + Send + 'static,
) -> RunResult {
    let listener = TcpListener::bind("127.0.0.1:0").expect("bind fake server");
    let port = listener.local_addr().unwrap().port().to_string();
    listener.set_nonblocking(true).expect("nonblocking");
    let queries: Arc<Mutex<Vec<String>>> = Arc::new(Mutex::new(Vec::new()));
    let queries2 = Arc::clone(&queries);
    let server = std::thread::spawn(move || -> std::io::Result<()> {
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
        let mut startup = vec![0u8; len.saturating_sub(4)];
        stream.read_exact(&mut startup)?;
        send_msg(&mut stream, b'R', &0i32.to_be_bytes())?;
        for (k, v) in [
            ("server_version", "18.7"),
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
        loop {
            let mut t = [0u8; 1];
            match stream.read_exact(&mut t) {
                Ok(()) => {}
                Err(e) if e.kind() == std::io::ErrorKind::UnexpectedEof => return Ok(()),
                Err(e) => return Err(e),
            }
            let mut hdr = [0u8; 4];
            stream.read_exact(&mut hdr)?;
            let ln = u32::from_be_bytes(hdr) as usize;
            let mut body = vec![0u8; ln.saturating_sub(4)];
            stream.read_exact(&mut body)?;
            match t[0] {
                b'Q' => {
                    let q =
                        String::from_utf8_lossy(&body[..body.len().saturating_sub(1)]).into_owned();
                    queries2.lock().unwrap().push(q.clone());
                    let r = respond(&q);
                    if let Some((code, msg)) = r.error {
                        let mut eb = Vec::new();
                        for (k, v) in [("S", "ERROR"), ("C", code), ("M", msg)] {
                            eb.extend_from_slice(k.as_bytes());
                            eb.extend_from_slice(v.as_bytes());
                            eb.push(0);
                        }
                        eb.push(0);
                        send_msg(&mut stream, b'E', &eb)?;
                    } else {
                        send_msg(&mut stream, b'T', &row_description(&r.cols))?;
                        for row in &r.rows {
                            send_msg(&mut stream, b'D', &data_row(row))?;
                        }
                        let mut tag = format!("SELECT {}", r.rows.len()).into_bytes();
                        tag.push(0);
                        send_msg(&mut stream, b'C', &tag)?;
                    }
                    send_msg(&mut stream, b'Z', b"I")?;
                }
                b'X' => return Ok(()),
                _ => {}
            }
        }
    });
    let mut cmd = Command::new(env!("CARGO_BIN_EXE_psql"));
    cmd.arg("-X");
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
    for (k, v) in env_extra {
        cmd.env(k, v);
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
    server.join().expect("fake server thread").expect("server");
    let qlog = queries.lock().unwrap().clone();
    RunResult {
        rc: out.status.code().unwrap_or(-1),
        out: String::from_utf8_lossy(&out.stdout).into_owned(),
        err: String::from_utf8_lossy(&out.stderr).into_owned(),
        queries: qlog,
    }
}

fn run(script: &str, respond: impl Fn(&str) -> Fake + Send + 'static) -> RunResult {
    run_full(script, &[], &[], respond)
}

fn describe_responder(q: &str) -> Fake {
    let ql = q.to_ascii_lowercase();
    if ql.contains("from pg_catalog.pg_database d") {
        return tup(
            &[
                ("Name", 25),
                ("Owner", 25),
                ("Encoding", 25),
                ("Locale Provider", 25),
                ("Collate", 25),
                ("Ctype", 25),
                ("Locale", 25),
                ("ICU Rules", 25),
                ("Access privileges", 25),
            ],
            &[&["appdb", "alice", "UTF8", "libc", "C", "C", "", "", ""]],
        );
    }
    if ql.starts_with("select pubname \nfrom pg_catalog.pg_publication p") {
        return tup(&[("pubname", 25)], &[&["pub1"]]);
    }
    if ql.starts_with("select n.nspname as \"name\"")
        && ql.contains("from pg_catalog.pg_namespace n")
    {
        if ql.contains("access privileges") {
            return tup(
                &[
                    ("Name", 25),
                    ("Owner", 25),
                    ("Access privileges", 25),
                    ("Description", 25),
                ],
                &[&["public", "postgres", "(none)", "public schema"]],
            );
        }
        return tup(&[("Name", 25), ("Owner", 25)], &[&["public", "postgres"]]);
    }
    if ql.starts_with("select n.nspname as \"schema\",\n  c.relname as \"name\",")
        && ql.contains("c.relkind in")
        && !ql.contains("column privileges")
    {
        let mut cols: Vec<(&str, u32)> =
            vec![("Schema", 25), ("Name", 25), ("Type", 25), ("Owner", 25)];
        if ql.contains("c2.relname as \"table\"") {
            cols.push(("Table", 25));
        }
        if ql.contains("c.relpersistence") {
            cols.push(("Persistence", 25));
        }
        if ql.contains("am.amname") {
            cols.push(("Access method", 25));
        }
        if ql.contains("pg_table_size") {
            cols.push(("Size", 25));
            cols.push(("Description", 25));
        }
        let mut row: Vec<&str> = vec!["public", "users", "table", "postgres"];
        if ql.contains("c2.relname as \"table\"") {
            row.push("users");
        }
        if ql.contains("c.relpersistence") {
            row.push("permanent");
        }
        if ql.contains("am.amname") {
            row.push("heap");
        }
        if ql.contains("pg_table_size") {
            row.push("8192 bytes");
            row.push("users table");
        }
        row.truncate(cols.len());
        return tup(&cols, &[&row]);
    }
    if ql.starts_with("select r.rolname, r.rolsuper") {
        let verbose = ql.contains("description");
        let mut cols: Vec<(&str, u32)> = vec![
            ("rolname", 25),
            ("rolsuper", 16),
            ("rolinherit", 16),
            ("rolcreaterole", 16),
            ("rolcreatedb", 16),
            ("rolcanlogin", 16),
            ("rolconnlimit", 23),
            ("rolvaliduntil", 25),
        ];
        if verbose {
            cols.push(("description", 25));
        }
        cols.push(("rolreplication", 16));
        cols.push(("rolbypassrls", 16));
        let mut row: Vec<&str> = vec![
            "alice",
            "f",
            "t",
            "f",
            "t",
            "t",
            "2",
            "2030-01-01 00:00:00+00",
        ];
        if verbose {
            row.push("Alice");
        }
        row.push("f");
        row.push("t");
        row.truncate(cols.len());
        return tup(&cols, &[&row]);
    }
    if ql.starts_with("select e.extname as \"name\"") {
        return tup(
            &[
                ("Name", 25),
                ("Version", 25),
                ("Default version", 25),
                ("Schema", 25),
                ("Description", 25),
            ],
            &[&["hstore", "1.8", "1.8", "public", "key/value"]],
        );
    }
    if ql.starts_with("select e.extname, e.oid") {
        return tup(&[("extname", 25), ("oid", 26)], &[&["hstore", "12345"]]);
    }
    if ql.starts_with("select pg_catalog.pg_describe_object") {
        return tup(&[("Object description", 25)], &[&["type hstore"]]);
    }
    if ql.starts_with("select s.name as \"parameter\"") {
        return tup(&[("Parameter", 25), ("Value", 25)], &[&["work_mem", "4MB"]]);
    }
    if ql.starts_with("select evtname as \"name\"") {
        let mut cols: Vec<(&str, u32)> = vec![
            ("Name", 25),
            ("Event", 25),
            ("Owner", 25),
            ("Enabled", 25),
            ("Function", 25),
            ("Tags", 25),
        ];
        if ql.contains("description") {
            cols.push(("Description", 25));
        }
        let mut row: Vec<&str> = vec![
            "ddl_end",
            "ddl_command_end",
            "postgres",
            "enabled",
            "log_ddl",
            "ddl, table",
        ];
        if ql.contains("description") {
            row.push("audit ddl");
        }
        row.truncate(cols.len());
        return tup(&cols, &[&row]);
    }
    if ql.starts_with("select fdw.fdwname") {
        return tup(
            &[
                ("Name", 25),
                ("Owner", 25),
                ("Handler", 25),
                ("Validator", 25),
            ],
            &[&[
                "postgres_fdw",
                "postgres",
                "postgres_fdw_handler",
                "postgres_fdw_validator",
            ]],
        );
    }
    if ql.starts_with("select c.oid,\n  n.nspname,\n  c.relname") {
        return tup(
            &[("oid", 26), ("nspname", 25), ("relname", 25)],
            &[&["16384", "public", "t1"]],
        );
    }
    if ql.starts_with("select c.relchecks") {
        return tup(
            &[
                ("relchecks", 21),
                ("relkind", 18),
                ("relhasindex", 16),
                ("relhasrules", 16),
                ("relhastriggers", 16),
                ("relrowsecurity", 16),
                ("relforcerowsecurity", 16),
                ("relhasoids", 16),
                ("relispartition", 16),
                ("reloptions", 25),
                ("reltablespace", 26),
                ("reloftype", 25),
                ("relpersistence", 18),
                ("relreplident", 18),
                ("amname", 25),
            ],
            &[&[
                "0", "r", "f", "f", "f", "f", "f", "f", "f", "", "0", "", "p", "d", "heap",
            ]],
        );
    }
    if ql.starts_with("select a.attname") {
        return tup(
            &[
                ("attname", 25),
                ("type", 25),
                ("attrdef", 25),
                ("attnotnull", 16),
                ("attcollation", 25),
                ("attidentity", 18),
                ("attgenerated", 18),
            ],
            &[
                &["id", "integer", "nextval('seq')", "t", "", "", ""],
                &["name", "text", "", "f", "C", "", ""],
            ],
        );
    }
    if ql.starts_with("select true as sametable") {
        return tup(
            &[
                ("sametable", 16),
                ("conname", 25),
                ("condef", 25),
                ("ontable", 25),
            ],
            &[],
        );
    }
    if ql.starts_with("select conname, conrelid::pg_catalog.regclass as ontable") {
        return tup(&[("conname", 25), ("ontable", 25), ("condef", 25)], &[]);
    }
    if ql.starts_with("select pol.polname") {
        return tup(
            &[
                ("polname", 25),
                ("polpermissive", 16),
                ("roles", 25),
                ("qual", 25),
                ("withcheck", 25),
                ("cmd", 25),
            ],
            &[],
        );
    }
    if ql.starts_with("select oid, stxrelid") {
        return tup(
            &[
                ("oid", 26),
                ("stxrelid", 25),
                ("nsp", 25),
                ("stxname", 25),
                ("columns", 25),
                ("ndist_enabled", 16),
                ("deps_enabled", 16),
                ("mcv_enabled", 16),
                ("stxstattarget", 23),
            ],
            &[],
        );
    }
    if ql.starts_with("select pubname\n     , null") {
        return tup(&[("pubname", 25), ("qual", 25), ("attrs", 25)], &[]);
    }
    if ql.starts_with(
        "select c.oid::pg_catalog.regclass\nfrom pg_catalog.pg_class c, pg_catalog.pg_inherits i",
    ) {
        return tup(&[("oid", 25)], &[]);
    }
    if ql.starts_with("select c.oid::pg_catalog.regclass, c.relkind,") {
        return tup(
            &[
                ("oid", 25),
                ("relkind", 18),
                ("inhdetachpending", 16),
                ("relpartbound", 25),
            ],
            &[],
        );
    }
    if ql.starts_with("select pg_catalog.format_type(seqtypid") {
        return tup(
            &[
                ("Type", 25),
                ("Start", 20),
                ("Minimum", 20),
                ("Maximum", 20),
                ("Increment", 20),
                ("Cycles?", 25),
                ("Cache", 20),
            ],
            &[&["bigint", "1", "1", "10", "1", "no", "1"]],
        );
    }
    if ql.contains("inner join pg_catalog.pg_depend") {
        return tup(&[("owning", 25), ("deptype", 18)], &[]);
    }
    if ql.contains("column privileges") {
        return tup(
            &[
                ("Schema", 25),
                ("Name", 25),
                ("Type", 25),
                ("Access privileges", 25),
                ("Column privileges", 25),
                ("Policies", 25),
            ],
            &[&[
                "public",
                "users",
                "table",
                "postgres=arwdDxt/postgres\n",
                "id:\n  postgres=r/postgres",
                "",
            ]],
        );
    }
    if ql.starts_with("select pg_catalog.pg_get_userbyid(d.defaclrole)") {
        return tup(
            &[
                ("Owner", 25),
                ("Schema", 25),
                ("Type", 25),
                ("Access privileges", 25),
            ],
            &[&["alice", "public", "table", "postgres=arwdDxt/alice"]],
        );
    }
    if ql.starts_with(
        "select n.nspname as \"schema\",\n  p.proname as \"name\",\n  pg_catalog.pg_get_function_result",
    ) {
        let mut cols: Vec<(&str, u32)> = vec![
            ("Schema", 25),
            ("Name", 25),
            ("Result data type", 25),
            ("Argument data types", 25),
            ("Type", 25),
        ];
        if ql.contains("volatility") {
            cols.extend([
                ("Volatility", 25),
                ("Parallel", 25),
                ("Owner", 25),
                ("Security", 25),
                ("Leakproof?", 25),
                ("Access privileges", 25),
                ("Language", 25),
                ("Internal name", 25),
                ("Description", 25),
            ]);
        }
        let mut row: Vec<&str> = vec!["public", "f", "integer", "integer", "func"];
        while row.len() < cols.len() {
            row.push("x");
        }
        return tup(&cols, &[&row]);
    }
    if ql.starts_with("select n.nspname as \"schema\",\n  o.oprname as \"name\"") {
        return tup(
            &[
                ("Schema", 25),
                ("Name", 25),
                ("Left arg type", 25),
                ("Right arg type", 25),
                ("Result type", 25),
                ("Description", 25),
            ],
            &[&["public", "+", "", "integer", "integer", "add"]],
        );
    }
    tup(&[("x", 25)], &[])
}

const DT_NO_PATTERN: &str = "SELECT n.nspname as \"Schema\",\n  c.relname as \"Name\",\n  CASE c.relkind WHEN 'r' THEN 'table' WHEN 'v' THEN 'view' WHEN 'm' THEN 'materialized view' WHEN 'i' THEN 'index' WHEN 'S' THEN 'sequence' WHEN 't' THEN 'TOAST table' WHEN 'f' THEN 'foreign table' WHEN 'p' THEN 'partitioned table' WHEN 'I' THEN 'partitioned index' END as \"Type\",\n  pg_catalog.pg_get_userbyid(c.relowner) as \"Owner\"\nFROM pg_catalog.pg_class c\n     LEFT JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace\n     LEFT JOIN pg_catalog.pg_am am ON am.oid = c.relam\nWHERE c.relkind IN ('r','p','')\n      AND n.nspname <> 'pg_catalog'\n      AND n.nspname !~ '^pg_toast'\n      AND n.nspname <> 'information_schema'\n  AND pg_catalog.pg_table_is_visible(c.oid)\nORDER BY 1,2;";

#[test]
fn describe_relation_listings_exact_sql_and_titles() {
    let r = run("\\dt\n", describe_responder);
    assert_eq!((r.rc, r.err.as_str()), (0, ""));
    assert_eq!(r.queries, vec![DT_NO_PATTERN.to_string()]);
    assert_eq!(
        r.out,
        "          List of tables\n Schema | Name  | Type  |  Owner   \n--------+-------+-------+----------\n public | users | table | postgres\n(1 row)\n\n"
    );

    // \dt+ adds verbose columns in the C order.
    let r = run("\\dt+\n", describe_responder);
    assert_eq!((r.rc, r.err.as_str()), (0, ""));
    assert!(r.queries[0].contains(
        ",\n  CASE c.relpersistence WHEN 'p' THEN 'permanent' WHEN 't' THEN 'temporary' WHEN 'u' THEN 'unlogged' END as \"Persistence\",\n  am.amname as \"Access method\",\n  pg_catalog.pg_size_pretty(pg_catalog.pg_table_size(c.oid)) as \"Size\",\n  pg_catalog.obj_description(c.oid, 'pg_class') as \"Description\""
    ));
    assert!(r.out.contains("Persistence | Access method"));
    assert!(r.out.contains("users table"));

    // \dm/\ds/\di select only their requested relkinds; \dtS adds TOAST and
    // the legacy 's' kind plus system schemas.
    let r = run("\\dm\n", describe_responder);
    assert_eq!((r.rc, r.err.as_str()), (0, ""));
    assert!(r.queries[0].contains("WHERE c.relkind IN ('m','')"));
    assert!(r.out.contains("List of materialized views\n"));
    let r = run("\\ds\n", describe_responder);
    assert!(r.queries[0].contains("WHERE c.relkind IN ('S','')"));
    assert!(r.out.contains("List of sequences\n"));
    let r = run("\\di\n", describe_responder);
    assert!(r.queries[0].contains("WHERE c.relkind IN ('i','I','')"));
    assert!(r.queries[0].contains("c2.relname as \"Table\""));
    assert!(r.out.contains("List of indexes\n"));
    let r = run("\\dtS\n", describe_responder);
    assert!(r.queries[0].contains("WHERE c.relkind IN ('r','p','t','s','')"));
    assert!(!r.queries[0].contains("n.nspname <> 'pg_catalog'"));
    assert!(r.out.contains("List of tables\n"));
    let r = run("\\dti\n", describe_responder);
    // The whole suffix after "d" is the kind list, and ntypes != 1.
    assert!(r.queries[0].contains("WHERE c.relkind IN ('r','p','i','I','')"));
    assert!(r.out.contains("List of relations\n"));

    // Quiet no-row case still prints the empty result table; non-quiet warns
    // and prints nothing, matching listTables in describe.c.
    let empty = |q: &str| {
        let mut f = describe_responder(q);
        f.rows.clear();
        f
    };
    let r = run("\\dt nosuch\n", empty);
    assert_eq!(r.rc, 0);
    assert_eq!(r.out, "");
    assert_eq!(r.err, "Did not find any tables named \"nosuch\".\n");
    let r = run("\\dtS nosuch\n", empty);
    assert_eq!(r.err, "Did not find any tables named \"nosuch\".\n");
    let r = run_full("\\dt\n", &["-q"], &[], empty);
    assert_eq!((r.rc, r.err.as_str()), (0, ""));
    assert_eq!(
        r.out,
        "        List of tables\n Schema | Name | Type | Owner \n--------+------+------+-------\n(0 rows)\n\n"
    );
}

#[test]
fn describe_schemas_databases_roles_extensions_and_config() {
    let r = run("\\l\n", describe_responder);
    assert_eq!((r.rc, r.err.as_str()), (0, ""));
    assert_eq!(
        r.out,
        "                                           List of databases\n Name  | Owner | Encoding | Locale Provider | Collate | Ctype | Locale | ICU Rules | Access privileges \n-------+-------+----------+-----------------+---------+-------+--------+-----------+-------------------\n appdb | alice | UTF8     | libc            | C       | C     |        |           | \n(1 row)\n\n"
    );

    let r = run("\\dn+\n", describe_responder);
    assert_eq!((r.rc, r.err.as_str()), (0, ""));
    assert_eq!(
        r.out,
        "                    List of schemas\n  Name  |  Owner   | Access privileges |  Description  \n--------+----------+-------------------+---------------\n public | postgres | (none)            | public schema\n(1 row)\n\n"
    );

    // Patterned \dn also fetches publication membership footers (PG>=15).
    let r = run("\\dn pub*\n", describe_responder);
    assert_eq!((r.rc, r.err.as_str()), (0, ""));
    assert_eq!(
        r.out,
        "  List of schemas\n  Name  |  Owner   \n--------+----------\n public | postgres\nPublications:\n    \"pub1\"\n\n"
    );
    assert_eq!(r.queries.len(), 2);
    assert_eq!(
        r.queries[1],
        "SELECT pubname \nFROM pg_catalog.pg_publication p\n     JOIN pg_catalog.pg_publication_namespace pn ON p.oid = pn.pnpubid\n     JOIN pg_catalog.pg_namespace n ON n.oid = pn.pnnspid \nWHERE n.nspname = 'pub*'\nORDER BY 1"
    );

    let r = run("\\du+\n", describe_responder);
    assert_eq!((r.rc, r.err.as_str()), (0, ""));
    assert_eq!(
        r.out,
        "                             List of roles\n Role name |                 Attributes                  | Description \n-----------+---------------------------------------------+-------------\n alice     | Create DB, Bypass RLS                      +| Alice\n           | 2 connections                              +| \n           | Password valid until 2030-01-01 00:00:00+00 | \n\n"
    );
    assert!(r.queries[0].contains(
        "SELECT r.rolname, r.rolsuper, r.rolinherit,\n  r.rolcreaterole, r.rolcreatedb, r.rolcanlogin,\n  r.rolconnlimit, r.rolvaliduntil\n, pg_catalog.shobj_description(r.oid, 'pg_authid') AS description\n, r.rolreplication\n, r.rolbypassrls\nFROM pg_catalog.pg_roles r\nWHERE r.rolname !~ '^pg_'\nORDER BY 1;"
    ));

    let r = run("\\dx+\n", describe_responder);
    assert_eq!((r.rc, r.err.as_str()), (0, ""));
    assert_eq!(
        r.out,
        "Objects in extension \"hstore\"\n Object description \n--------------------\n type hstore\n(1 row)\n\n"
    );
    assert_eq!(
        r.queries,
        vec![
            "SELECT e.extname, e.oid\nFROM pg_catalog.pg_extension e\nORDER BY 1;".to_string(),
            "SELECT pg_catalog.pg_describe_object(classid, objid, 0) AS \"Object description\"\nFROM pg_catalog.pg_depend\nWHERE refclassid = 'pg_catalog.pg_extension'::pg_catalog.regclass AND refobjid = '12345' AND deptype = 'e'\nORDER BY 1;".to_string(),
        ]
    );

    let r = run("\\dconfig\n", describe_responder);
    assert_eq!((r.rc, r.err.as_str()), (0, ""));
    assert_eq!(
        r.out,
        "List of non-default configuration parameters\n Parameter | Value \n-----------+-------\n work_mem  | 4MB\n(1 row)\n\n"
    );
    assert_eq!(
        r.queries[0],
        "SELECT s.name AS \"Parameter\", pg_catalog.current_setting(s.name) AS \"Value\"\nFROM pg_catalog.pg_settings s\nWHERE s.source <> 'default' AND\n      s.setting IS DISTINCT FROM s.boot_val\nORDER BY 1;"
    );

    let r = run("\\dy+\n", describe_responder);
    assert_eq!((r.rc, r.err.as_str()), (0, ""));
    assert!(r.out.contains("List of event triggers"));
    assert!(r.out.contains("audit ddl"));
    assert!(r.queries[0].ends_with("ORDER BY 1"));
}

#[test]
fn describe_permissions_z_and_dp_family() {
    let r = run("\\z\n", describe_responder);
    assert_eq!((r.rc, r.err.as_str()), (0, ""));
    assert_eq!(
        r.out,
        "                                   Access privileges\n Schema | Name  | Type  |     Access privileges     |   Column privileges   | Policies \n--------+-------+-------+---------------------------+-----------------------+----------\n public | users | table | postgres=arwdDxt/postgres+| id:                  +| \n        |       |       |                           |   postgres=r/postgres | \n(1 row)\n\n"
    );
    let q = &r.queries[0];
    assert!(q.starts_with(
        "SELECT n.nspname as \"Schema\",\n  c.relname as \"Name\",\n  CASE c.relkind WHEN 'r' THEN 'table' WHEN 'v' THEN 'view' WHEN 'm' THEN 'materialized view' WHEN 'S' THEN 'sequence' WHEN 'f' THEN 'foreign table' WHEN 'p' THEN 'partitioned table' END as \"Type\","
    ));
    assert!(q.contains("END    || CASE WHEN polroles <> '{0}' THEN"));
    assert!(q.contains(
        "WHERE c.relkind IN ('r','v','m','S','f','p')\n      AND n.nspname <> 'pg_catalog'\n      AND n.nspname <> 'information_schema'\n  AND pg_catalog.pg_table_is_visible(c.oid)\nORDER BY 1, 2;"
    ));

    // \dp and \z are the same command; show-system and expanded variants.
    let r = run("\\dp public.*\n", describe_responder);
    assert_eq!((r.rc, r.err.as_str()), (0, ""));
    assert!(r.queries[0].contains(
        "WHERE c.relkind IN ('r','v','m','S','f','p')\n  AND n.nspname OPERATOR(pg_catalog.~) '^(public)$' COLLATE pg_catalog.default\nORDER BY 1, 2;"
    ));
    let r = run("\\zS\n", describe_responder);
    assert_eq!((r.rc, r.err.as_str()), (0, ""));
    assert!(r.queries[0].contains(
        "WHERE c.relkind IN ('r','v','m','S','f','p')\n  AND pg_catalog.pg_table_is_visible(c.oid)"
    ));
    assert!(!r.queries[0].contains("information_schema"));

    // \zx forces expanded output for this call only and restores afterward.
    let r = run("\\zx\n\\z\n", describe_responder);
    assert_eq!((r.rc, r.err.as_str()), (0, ""));
    assert!(r.out.contains("-[ RECORD 1 ]"));
    assert!(r.out.matches("Access privileges").count() >= 2);
    assert!(r.out.contains("| postgres=arwdDxt/postgres"));
    assert!(!r.out.contains("\\z: extra argument"));
    let r = run("\\z a extra\n", describe_responder);
    assert_eq!(r.err, "\\z: extra argument \"extra\" ignored\n");
    let r = run("\\dp+\n", describe_responder);
    assert_eq!(
        r.queries[0],
        run("\\dp\n", describe_responder).queries[0].replace("ORDER BY 1, 2;", "ORDER BY 1, 2;")
    );
}

#[test]
fn describe_pattern_validation_and_quotes() {
    let r = run("\\dt a.b.c\n", describe_responder);
    assert_eq!(r.rc, 0);
    assert!(r.queries.is_empty());
    assert_eq!(
        r.err,
        "cross-database references are not implemented: a.b.c\n"
    );
    let r = run("\\dt a.b.c.d\n", describe_responder);
    assert_eq!(
        r.err,
        "improper qualified name (too many dotted names): a.b.c.d\n"
    );
    let r = run("\\dt a.b.c\n\\dt x\n", describe_responder);
    assert_eq!(
        r.err,
        "cross-database references are not implemented: a.b.c\n"
    );
    assert_eq!(r.queries.len(), 1);

    // \dn uses maxparts=2: a dotted pattern attempts a cross-database name.
    let r = run("\\dn a.b\n", describe_responder);
    assert_eq!(
        r.err,
        "cross-database references are not implemented: a.b\n"
    );
    assert!(r.queries.is_empty());
    let r = run("\\du a.b\n", describe_responder);
    assert_eq!(
        r.err,
        "improper qualified name (too many dotted names): a.b\n"
    );
    assert!(r.queries.is_empty());
    let r = run("\\l a.b\n", describe_responder);
    assert_eq!(
        r.err,
        "improper qualified name (too many dotted names): a.b\n"
    );
    assert!(r.queries.is_empty());
}

#[test]
fn describe_pattern_validation_and_quotes_fixed() {
    // Re-run the matching-database-prefix case cleanly (it sends a query).
    let r = run("\\dt postgres.public.users\n", describe_responder);
    assert_eq!((r.rc, r.err.as_str()), (0, ""));
    assert_eq!(r.queries.len(), 1);

    // Double-quoted dots are literal name characters, not separators.
    let r = run("\\dt \"a.b\"\n", describe_responder);
    assert_eq!((r.rc, r.err.as_str()), (0, ""));
    assert!(r.queries[0]
        .contains(r"c.relname OPERATOR(pg_catalog.~) E'^(a\\.b)$' COLLATE pg_catalog.default"));

    // Shell wildcards become regexes; regex punctuation is literal unless
    // inside quotes (force_escape=false), and $ is always escaped.
    let r = run("\\dt My*\n", describe_responder);
    assert_eq!((r.rc, r.err.as_str()), (0, ""));
    assert!(r.queries[0]
        .contains("c.relname OPERATOR(pg_catalog.~) '^(my.*)$' COLLATE pg_catalog.default"));
    let r = run("\\dt a?c\n", describe_responder);
    assert_eq!((r.rc, r.err.as_str()), (0, ""));
    assert!(r.queries[0]
        .contains("c.relname OPERATOR(pg_catalog.~) '^(a.c)$' COLLATE pg_catalog.default"));
    let r = run("\\dt a$b\n", describe_responder);
    assert!(r.queries[0]
        .contains(r"c.relname OPERATOR(pg_catalog.~) E'^(a\\$b)$' COLLATE pg_catalog.default"));
    let r = run("\\do +(int)\n", describe_responder);
    assert_eq!((r.rc, r.err.as_str()), (0, ""));
    // \do passes force_escape=true.
    assert!(r.queries[0].contains(
        r"o.oprname OPERATOR(pg_catalog.~) E'^(\\+\\(int\\))$' COLLATE pg_catalog.default"
    ));

    // Unterminated quotes drop the option with psql's diagnostic.
    let r = run("\\dt a'b\n", describe_responder);
    assert_eq!(r.err, "unterminated quoted string\n");
    assert!(r.queries[0].contains("pg_catalog.pg_table_is_visible(c.oid)"));
    let r = run("\\echo 'abc\n", describe_responder);
    assert_eq!(
        (r.out.as_str(), r.err.as_str()),
        ("\n", "unterminated quoted string\n")
    );
}

#[test]
fn describe_echo_hidden_and_output_redirection() {
    let r = run("\\set ECHO_HIDDEN noexec\n\\dt\n", describe_responder);
    assert_eq!((r.rc, r.err.as_str()), (0, ""));
    assert!(r.queries.is_empty());
    assert!(r.out.starts_with("/******** QUERY *********/\n"));
    assert!(r.out.contains("/************************/\n\n"));
    assert!(r.out.contains(DT_NO_PATTERN));

    // NOEXEC failure honors ON_ERROR_STOP (exit 3).
    let r = run(
        "\\set ON_ERROR_STOP on\n\\set ECHO_HIDDEN noexec\n\\dt\n\\echo after\n",
        describe_responder,
    );
    assert_eq!(r.rc, 3);
    assert!(!r.out.contains("after"));

    let r = run("\\set ECHO_HIDDEN on\n\\dx\n", describe_responder);
    assert_eq!((r.rc, r.err.as_str()), (0, ""));
    assert!(r.queries.len() == 1);
    assert!(r
        .out
        .starts_with("/******** QUERY *********/\nSELECT e.extname AS \"Name\""));
    assert!(r.out.contains("\n/************************/\n\n"));
    assert!(r.out.contains("List of installed extensions"));

    let r = run("\\set ECHO_HIDDEN bogus\n\\dt\n", describe_responder);
    assert_eq!(
        r.err,
        "unrecognized value \"bogus\" for \"ECHO_HIDDEN\"\nAvailable values are: on, off, noexec.\n"
    );
    assert_eq!(r.queries.len(), 1);

    let r = run_full("\\dt\n", &["-E"], &[], describe_responder);
    assert_eq!((r.rc, r.err.as_str()), (0, ""));
    assert!(r.out.starts_with("/******** QUERY *********/\n"));

    // \o redirects catalog output to a file while ECHO_HIDDEN stays on stdout.
    let path = std::env::temp_dir().join(format!(
        "pgrust-w90-describe-{}-{}.txt",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_nanos())
            .unwrap_or(0)
    ));
    let script = format!("\\set ECHO_HIDDEN on\n\\o {}\n\\dx\n\\o\n", path.display());
    let r = run(&script, describe_responder);
    assert_eq!((r.rc, r.err.as_str()), (0, ""));
    assert!(r.out.starts_with("/******** QUERY *********/\n"));
    assert!(!r.out.contains("List of installed extensions"));
    let file = std::fs::read_to_string(&path).unwrap();
    let _ = std::fs::remove_file(&path);
    assert!(file.contains("List of installed extensions"));
    assert!(file.contains("hstore"));
}

#[test]
fn describe_relation_details_table_and_sequence() {
    let r = run("\\d public.t1\n", describe_responder);
    assert_eq!((r.rc, r.err.as_str()), (0, ""));
    assert_eq!(
        r.out,
        "                    Table \"public.t1\"\n Column |  Type   | Collation | Nullable |    Default     \n--------+---------+-----------+----------+----------------\n id     | integer |           | not null | nextval('seq')\n name   | text    | C         |          | \n\n"
    );
    assert_eq!(r.queries.len(), 10);
    assert_eq!(
        r.queries[0],
        "SELECT c.oid,\n  n.nspname,\n  c.relname\nFROM pg_catalog.pg_class c\n     LEFT JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace\nWHERE c.relname OPERATOR(pg_catalog.~) '^(t1)$' COLLATE pg_catalog.default\n  AND n.nspname OPERATOR(pg_catalog.~) '^(public)$' COLLATE pg_catalog.default\nORDER BY 2, 3;"
    );
    assert_eq!(
        r.queries[1],
        "SELECT c.relchecks, c.relkind, c.relhasindex, c.relhasrules, c.relhastriggers, c.relrowsecurity, c.relforcerowsecurity, false AS relhasoids, c.relispartition, '', c.reltablespace, CASE WHEN c.reloftype = 0 THEN '' ELSE c.reloftype::pg_catalog.regtype::pg_catalog.text END, c.relpersistence, c.relreplident, am.amname\nFROM pg_catalog.pg_class c\n LEFT JOIN pg_catalog.pg_class tc ON (c.reltoastrelid = tc.oid)\nLEFT JOIN pg_catalog.pg_am am ON (c.relam = am.oid)\nWHERE c.oid = '16384';"
    );
    assert!(r.queries[2]
        .starts_with("SELECT a.attname,\n  pg_catalog.format_type(a.atttypid, a.atttypmod)"));
    assert!(r.queries[2].contains("a.attidentity"));
    assert!(r.queries[2].contains("a.attgenerated"));
    assert!(r.queries[3].starts_with("SELECT true as sametable"));
    assert!(r.queries[4].starts_with("SELECT conname, conrelid::pg_catalog.regclass AS ontable"));
    assert!(r.queries[5].contains("FROM pg_catalog.pg_policy pol"));
    assert!(r.queries[6].starts_with("SELECT oid, stxrelid::pg_catalog.regclass"));
    assert!(r.queries[7].starts_with("SELECT pubname\n     , NULL"));
    assert!(r.queries[8].starts_with(
        "SELECT c.oid::pg_catalog.regclass\nFROM pg_catalog.pg_class c, pg_catalog.pg_inherits i"
    ));

    // Missing relation returns PSQL_CMD_ERROR (ON_ERROR_STOP exit 3) while
    // quiet suppresses the message.
    let empty = |q: &str| {
        let mut f = describe_responder(q);
        if q.to_ascii_lowercase()
            .starts_with("select c.oid,\n  n.nspname")
        {
            f.rows.clear();
        }
        f
    };
    let r = run("\\d missing\n", empty);
    assert_eq!(r.err, "Did not find any relation named \"missing\".\n");
    let r = run_full("\\d missing\n", &["-q"], &[], empty);
    assert_eq!((r.rc, r.err.as_str()), (0, ""));
    let r = run_full(
        "\\set ON_ERROR_STOP on\n\\d missing\n\\echo after\n",
        &[],
        &[],
        empty,
    );
    assert_eq!(r.rc, 3);
    assert!(!r.out.contains("after"));

    // Sequence branch uses the pg_sequence query and owned-by footer.
    let seq_resp = |q: &str| {
        let ql = q.to_ascii_lowercase();
        if ql.starts_with("select c.relchecks") {
            return tup(
                &[
                    ("relchecks", 21),
                    ("relkind", 18),
                    ("relhasindex", 16),
                    ("relhasrules", 16),
                    ("relhastriggers", 16),
                    ("relrowsecurity", 16),
                    ("relforcerowsecurity", 16),
                    ("relhasoids", 16),
                    ("relispartition", 16),
                    ("reloptions", 25),
                    ("reltablespace", 26),
                    ("reloftype", 25),
                    ("relpersistence", 18),
                    ("relreplident", 18),
                    ("amname", 25),
                ],
                &[&[
                    "0", "S", "f", "f", "f", "f", "f", "f", "f", "", "0", "", "u", "d", "",
                ]],
            );
        }
        if ql.contains("inner join pg_catalog.pg_depend") {
            return tup(
                &[("owning", 25), ("deptype", 18)],
                &[&["public.t1.id", "a"]],
            );
        }
        describe_responder(q)
    };
    let r = run("\\d public.seq1\n", seq_resp);
    assert_eq!((r.rc, r.err.as_str()), (0, ""));
    assert_eq!(
        r.out,
        "                  Unlogged sequence \"public.t1\"\n  Type  | Start | Minimum | Maximum | Increment | Cycles? | Cache \n--------+-------+---------+---------+-----------+---------+-------\n bigint |     1 |       1 |      10 |         1 | no      |     1\nOwned by: public.t1.id\n\n"
    );
    assert_eq!(
        r.queries[2],
        "SELECT pg_catalog.format_type(seqtypid, NULL) AS \"Type\",\n       seqstart AS \"Start\",\n       seqmin AS \"Minimum\",\n       seqmax AS \"Maximum\",\n       seqincrement AS \"Increment\",\n       CASE WHEN seqcycle THEN 'yes' ELSE 'no' END AS \"Cycles?\",\n       seqcache AS \"Cache\"\nFROM pg_catalog.pg_sequence\nWHERE seqrelid = '16384';"
    );
}

#[test]
fn describe_default_acls_functions_and_operators() {
    let r = run("\\ddp\n", describe_responder);
    assert_eq!((r.rc, r.err.as_str()), (0, ""));
    assert!(r.queries[0].contains(
        "SELECT pg_catalog.pg_get_userbyid(d.defaclrole) AS \"Owner\",\n  n.nspname AS \"Schema\",\n  CASE d.defaclobjtype"
    ));
    assert!(r.queries[0].ends_with("\nFROM pg_catalog.pg_default_acl d\n     LEFT JOIN pg_catalog.pg_namespace n ON n.oid = d.defaclnamespace\nORDER BY 1, 2, 3;"));
    assert!(r.out.contains("Default access privileges\n"));
    assert!(r.out.contains("alice"));
    assert!(r.out.contains("postgres=arwdDxt/alice"));

    let r = run("\\dfn f int\n", describe_responder);
    assert_eq!((r.rc, r.err.as_str()), (0, ""));
    assert!(r.queries[0].starts_with(
        "SELECT n.nspname as \"Schema\",\n  p.proname as \"Name\",\n  pg_catalog.pg_get_function_result(p.oid) as \"Result data type\""
    ));
    assert!(r.queries[0].contains("p.prokind <> 'a'\n"));
    assert!(r.queries[0].contains(
        "LEFT JOIN pg_catalog.pg_type t0 ON t0.oid = p.proargtypes[0]\n     LEFT JOIN pg_catalog.pg_namespace nt0 ON nt0.oid = t0.typnamespace\n"
    ));
    assert!(r.queries[0]
        .contains("p.proname OPERATOR(pg_catalog.~) '^(f)$' COLLATE pg_catalog.default"));
    assert!(r.queries[0]
        .contains("t0.typname OPERATOR(pg_catalog.~) '^(integer)$' COLLATE pg_catalog.default"));
    assert!(r.queries[0].contains("pg_catalog.pg_type_is_visible(t0.oid)"));
    assert!(r.out.contains("List of functions\n"));

    let r = run("\\df+ f int\n", describe_responder);
    assert_eq!((r.rc, r.err.as_str()), (0, ""));
    assert!(r.queries[0].contains("Volatility"));
    assert!(r.queries[0].contains("Leakproof?"));
    assert!(r.queries[0].contains("pg_catalog.pg_language l ON l.oid = p.prolang"));

    let r = run("\\do + int\n", describe_responder);
    assert_eq!((r.rc, r.err.as_str()), (0, ""));
    assert!(r.queries[0].contains(
        "LEFT JOIN pg_catalog.pg_type t0 ON t0.oid = o.oprright\n     LEFT JOIN pg_catalog.pg_namespace nt0 ON nt0.oid = t0.typnamespace\n"
    ));
    assert!(r.queries[0].contains("o.oprleft = 0\n"));
    assert!(r.queries[0]
        .contains("t0.typname OPERATOR(pg_catalog.~) '^(integer)$' COLLATE pg_catalog.default"));
    assert!(r.out.contains("List of operators\n"));

    // \df validates option letters and argument patterns like C.
    let r = run("\\dfnz\n", describe_responder);
    assert_eq!(r.err, "\\df only takes [anptwSx+] as options\n");
    assert!(r.queries.is_empty());
    let r = run("\\do + \"int\"\n", describe_responder);
    assert_eq!((r.rc, r.err.as_str()), (0, ""));
    assert!(r.queries[0].contains(r"nt0.nspname OPERATOR(pg_catalog.~) '^(.*)$'") == false);
    assert!(r.queries[0]
        .contains("t0.typname OPERATOR(pg_catalog.~) '^(int)$' COLLATE pg_catalog.default"));
    assert!(r.queries[0]
        .contains("pg_catalog.format_type(t0.oid, NULL) OPERATOR(pg_catalog.~) '^(int)$'"));
}

#[test]
fn describe_unsupported_families_stay_clear() {
    let r = run("\\dd foo\n\\dAc\n\\dl\n\\dF+\n", describe_responder);
    assert_eq!(r.rc, 0);
    assert!(r.queries.is_empty());
    assert_eq!(
        r.err,
        "\\dd: not supported by this psql port yet\n\\dAc: not supported by this psql port yet\n\\dl: not supported by this psql port yet\n\\dF+: not supported by this psql port yet\n"
    );
    let r = run_full(
        "\\set ON_ERROR_STOP on\n\\dd foo\n\\echo after\n",
        &[],
        &[],
        describe_responder,
    );
    assert_eq!(r.rc, 3);
    assert!(!r.out.contains("after"));
}
