//! The \d family, \l, \z, \conninfo: catalog queries cribbed from psql's
//! describe.c (PostgreSQL 18) so titles, headers, row content and footers
//! match real psql. Queries and generated SQL are kept byte-for-byte aligned
//! with describe.c/fe_utils/string_utils.c where possible; validation errors
//! follow validateSQLNamePattern/processSQLNamePattern.

use std::io::Write as _;

use crate::commands::append_sql_string_literal;
use crate::print::{self, PrintOptions, Table};
use crate::proto::{ExecStatus, QueryResult};
use crate::{result_to_table, PsqlState};

/// PSQLexec-alike: echo the hidden query for ECHO_HIDDEN, run one catalog
/// query over the simple protocol, and print any server error the way
/// psql's PSQLexec/AcceptResult does. Returns Err(()) on failure after the
/// diagnostic has been printed.
fn run(st: &mut PsqlState, sql: &str) -> Result<QueryResult, ()> {
    let Some(conn) = st.conn.as_mut() else {
        eprintln!("You are currently not connected to a database.");
        return Err(());
    };
    if let Some(mode) = st.vars.get("ECHO_HIDDEN") {
        let mode = mode.to_ascii_lowercase();
        let noexec = mode == "noexec";
        let on = if noexec {
            false
        } else {
            crate::commands::parse_bool_value(&mode).unwrap_or(false)
        };
        if noexec || on {
            println!("/******** QUERY *********/");
            println!("{sql}");
            println!("/************************/");
            println!();
            let _ = std::io::stdout().flush();
            if noexec {
                return Err(());
            }
        }
    }
    conn.send_query(sql).map_err(|_| ())?;
    let mut last: Option<QueryResult> = None;
    let mut err: Option<String> = None;
    let mut err_diag = None;
    loop {
        match conn.get_result() {
            Err(e) => {
                eprintln!("{e}");
                return Err(());
            }
            Ok(None) => break,
            Ok(Some(r)) => {
                if r.status == ExecStatus::Error {
                    let msg = match &r.diag {
                        Some(f) => crate::errmsg::build_message(f, Some(sql), true),
                        None => format!("{}\n", r.conn_err),
                    };
                    err_diag = r.diag.clone();
                    err = Some(msg);
                } else {
                    last = Some(r);
                }
            }
        }
    }
    if let Some(e) = err {
        crate::save_last_error(st, err_diag.as_ref(), Some(sql));
        eprintln!("{}", e.trim_end());
        return Err(());
    }
    last.ok_or_else(|| {
        eprintln!("ERROR:  (not available)");
    })
}

fn server_version(st: &PsqlState) -> i32 {
    st.conn.as_ref().map_or(0, |c| c.server_version_num())
}

fn format_pg_version(st: &PsqlState) -> String {
    let v = server_version(st);
    if v >= 100000 {
        format!("{}", v / 10000)
    } else {
        format!("{}.{}", v / 10000, (v / 100) % 100)
    }
}

fn hide_tableam(st: &PsqlState) -> bool {
    st.vars
        .get("HIDE_TABLEAM")
        .and_then(|v| crate::commands::parse_bool_value(v))
        .unwrap_or(false)
}

fn print_result(st: &mut PsqlState, r: &QueryResult, title: &str) -> Result<(), ()> {
    let mut t = result_to_table(r);
    if !title.is_empty() {
        t.title = Some(title.to_string());
    }
    print_result_mut(st, t, st.popt.clone())
}

fn print_result_mut(st: &mut PsqlState, mut t: Table, opt: PrintOptions) -> Result<(), ()> {
    print::apply_numeric_locale(&mut t, &opt);
    let mut buf = Vec::new();
    if print::print_table(&t, &opt, &mut buf).is_err() {
        eprintln!("could not print result table");
        return Err(());
    }
    if st.query_out.write_all(&buf).is_err() {
        eprintln!("could not print result table");
        return Err(());
    }
    let _ = st.query_out.flush();
    Ok(())
}

fn cell(r: &QueryResult, i: usize, j: usize) -> String {
    r.rows
        .get(i)
        .and_then(|row| row.get(j))
        .and_then(|v| v.as_ref())
        .map(|b| String::from_utf8_lossy(b).into_owned())
        .unwrap_or_default()
}

fn cell_opt(r: &QueryResult, i: usize, j: usize) -> Option<String> {
    r.rows
        .get(i)
        .and_then(|row| row.get(j))
        .and_then(|v| v.as_ref())
        .map(|b| String::from_utf8_lossy(b).into_owned())
}

fn acl_column(colname: &str) -> String {
    format!(
        "CASE WHEN pg_catalog.array_length({colname}, 1) = 0 THEN '(none)' ELSE pg_catalog.array_to_string({colname}, E'\\n') END AS \"Access privileges\""
    )
}

// ----------------------------------------------------- pattern processing

/// Port of patternToSQLRegex (fe_utils/string_utils.c).
struct ParsedPattern {
    name: String,
    schema: Option<String>,
    dbname_literal: String,
    dotcnt: usize,
}

fn pattern_to_sql_regex(pattern: &str, has_schema: bool, force_escape: bool) -> ParsedPattern {
    let max_idx = if has_schema { 2 } else { 0 };
    let mut bufs: Vec<String> = vec!["^(".to_string()];
    let mut cur = 0usize;
    let mut left = has_schema;
    let mut left_literal = String::new();
    let mut inquotes = false;
    let chars: Vec<char> = pattern.chars().collect();
    let mut dotcnt = 0usize;
    let mut i = 0usize;
    while i < chars.len() {
        let ch = chars[i];
        if ch == '"' {
            if inquotes && i + 1 < chars.len() && chars[i + 1] == '"' {
                bufs[cur].push('"');
                if left {
                    left_literal.push('"');
                }
                i += 2;
            } else {
                inquotes = !inquotes;
                i += 1;
            }
        } else if !inquotes && ch.is_ascii_uppercase() {
            let lower = ch.to_ascii_lowercase();
            bufs[cur].push(lower);
            if left {
                left_literal.push(lower);
            }
            i += 1;
        } else if !inquotes && ch == '*' {
            bufs[cur].push_str(".*");
            if left {
                left_literal.push('*');
            }
            i += 1;
        } else if !inquotes && ch == '?' {
            bufs[cur].push('.');
            if left {
                left_literal.push('?');
            }
            i += 1;
        } else if !inquotes && ch == '.' {
            left = false;
            dotcnt += 1;
            if cur < max_idx {
                bufs[cur].push_str(")$");
                cur += 1;
                bufs.push("^(".to_string());
                i += 1;
            } else {
                bufs[cur].push('.');
                i += 1;
            }
        } else if ch == '$' {
            bufs[cur].push_str("\\$");
            if left {
                left_literal.push('$');
            }
            i += 1;
        } else {
            if (inquotes || force_escape) && "|*+?()[]{}.^$\\".contains(ch) {
                bufs[cur].push('\\');
            } else if ch == '[' && i + 1 < chars.len() && chars[i + 1] == ']' {
                bufs[cur].push('\\');
            }
            bufs[cur].push(ch);
            if left {
                left_literal.push(ch);
            }
            i += 1;
        }
    }
    bufs[cur].push_str(")$");
    let name = bufs[cur].clone();
    let schema = if has_schema && cur >= 1 {
        Some(bufs[cur - 1].clone())
    } else {
        None
    };
    let dbname_literal = if has_schema && cur >= 2 {
        left_literal
    } else {
        String::new()
    };
    ParsedPattern {
        name,
        schema,
        dbname_literal,
        dotcnt,
    }
}

struct ProcessedPattern {
    dotcnt: usize,
    dbname: String,
    added: bool,
}

fn where_and(sql: &mut String, have_where: &mut bool, added: &mut bool, text: &str) {
    if *have_where {
        sql.push_str("  AND ");
    } else {
        sql.push_str("WHERE ");
        *have_where = true;
    }
    sql.push_str(text);
    *added = true;
}

/// Port of processSQLNamePattern (fe_utils/string_utils.c).
fn process_sql_name_pattern(
    st: &PsqlState,
    sql: &mut String,
    pattern: Option<&str>,
    mut have_where: bool,
    force_escape: bool,
    schemavar: Option<&str>,
    namevar: &str,
    altnamevar: Option<&str>,
    visibilityrule: Option<&str>,
) -> ProcessedPattern {
    let mut added = false;
    let Some(pattern) = pattern else {
        if let Some(vis) = visibilityrule {
            where_and(sql, &mut have_where, &mut added, &format!("{vis}\n"));
        }
        return ProcessedPattern {
            dotcnt: 0,
            dbname: String::new(),
            added,
        };
    };
    let pp = pattern_to_sql_regex(pattern, schemavar.is_some(), force_escape);
    let collate = if server_version(st) >= 120000 {
        " COLLATE pg_catalog.default"
    } else {
        ""
    };
    if namevar.len() > 0 && pp.name.len() > 2 && pp.name != "^(.*)$" {
        let mut lit = String::new();
        append_sql_string_literal(&mut lit, &pp.name);
        let text = if let Some(alt) = altnamevar {
            format!(
                "({namevar} OPERATOR(pg_catalog.~) {lit}{collate}\n        OR {alt} OPERATOR(pg_catalog.~) {lit}{collate})\n"
            )
        } else {
            format!("{namevar} OPERATOR(pg_catalog.~) {lit}{collate}\n")
        };
        where_and(sql, &mut have_where, &mut added, &text);
    }
    let mut schema_clause_done = false;
    if let Some(sv) = schemavar {
        if let Some(sb) = pp.schema.as_deref() {
            if sb.len() > 2 {
                schema_clause_done = true;
                if sb != "^(.*)$" {
                    let mut lit = String::new();
                    append_sql_string_literal(&mut lit, sb);
                    let text = format!("{sv} OPERATOR(pg_catalog.~) {lit}{collate}\n");
                    where_and(sql, &mut have_where, &mut added, &text);
                }
            }
        }
    }
    if !schema_clause_done {
        if let Some(vis) = visibilityrule {
            where_and(sql, &mut have_where, &mut added, &format!("{vis}\n"));
        }
    }
    ProcessedPattern {
        dotcnt: pp.dotcnt,
        dbname: pp.dbname_literal,
        added,
    }
}

/// Port of validateSQLNamePattern (describe.c).
#[allow(clippy::too_many_arguments)]
fn validate_sql_name_pattern(
    st: &PsqlState,
    sql: &mut String,
    pattern: Option<&str>,
    have_where: bool,
    force_escape: bool,
    schemavar: Option<&str>,
    namevar: &str,
    altnamevar: Option<&str>,
    visibilityrule: Option<&str>,
    maxparts: i32,
) -> Result<ProcessedPattern, ()> {
    let processed = process_sql_name_pattern(
        st,
        sql,
        pattern,
        have_where,
        force_escape,
        schemavar,
        namevar,
        altnamevar,
        visibilityrule,
    );
    let pstr = pattern.unwrap_or("");
    if processed.dotcnt as i32 >= maxparts {
        eprintln!("improper qualified name (too many dotted names): {pstr}");
        return Err(());
    }
    if maxparts > 1 && processed.dotcnt as i32 == maxparts - 1 {
        if st.conn.is_none() {
            eprintln!("You are currently not connected to a database.");
            return Err(());
        }
        if st.cparams.dbname != processed.dbname {
            eprintln!("cross-database references are not implemented: {pstr}");
            return Err(());
        }
    }
    Ok(processed)
}

/// Map grammar-accepted type names to canonical names (map_typename_pattern).
fn map_typename_pattern(pattern: &str) -> String {
    const MAP: &[(&str, &str)] = &[
        ("decimal", "numeric"),
        ("float", "double precision"),
        ("int", "integer"),
        ("bool[]", "boolean[]"),
        ("decimal[]", "numeric[]"),
        ("float[]", "double precision[]"),
        ("float4[]", "real[]"),
        ("float8[]", "double precision[]"),
        ("int[]", "integer[]"),
        ("int2[]", "smallint[]"),
        ("int4[]", "integer[]"),
        ("int8[]", "bigint[]"),
        ("time[]", "time without time zone[]"),
        ("timetz[]", "time with time zone[]"),
        ("timestamp[]", "timestamp without time zone[]"),
        ("timestamptz[]", "timestamp with time zone[]"),
        ("varbit[]", "bit varying[]"),
        ("varchar[]", "character varying[]"),
    ];
    for (from, to) in MAP {
        if pattern.eq_ignore_ascii_case(from) {
            return (*to).to_string();
        }
    }
    pattern.to_string()
}

// ------------------------------------------------------------------ \l

pub fn list_databases(st: &mut PsqlState, pattern: Option<&str>, plus: bool) -> Result<(), ()> {
    let ver = server_version(st);
    let mut sql = String::from(
        "SELECT\n  d.datname as \"Name\",\n  pg_catalog.pg_get_userbyid(d.datdba) as \"Owner\",\n  pg_catalog.pg_encoding_to_char(d.encoding) as \"Encoding\",\n",
    );
    if ver >= 150000 {
        sql.push_str(
            "  CASE d.datlocprovider WHEN 'b' THEN 'builtin' WHEN 'c' THEN 'libc' WHEN 'i' THEN 'icu' END AS \"Locale Provider\",\n",
        );
    } else {
        sql.push_str("  'libc' AS \"Locale Provider\",\n");
    }
    sql.push_str("  d.datcollate as \"Collate\",\n  d.datctype as \"Ctype\",\n");
    if ver >= 170000 {
        sql.push_str("  d.datlocale as \"Locale\",\n");
    } else if ver >= 150000 {
        sql.push_str("  d.daticulocale as \"Locale\",\n");
    } else {
        sql.push_str("  NULL as \"Locale\",\n");
    }
    if ver >= 160000 {
        sql.push_str("  d.daticurules as \"ICU Rules\",\n");
    } else {
        sql.push_str("  NULL as \"ICU Rules\",\n");
    }
    sql.push_str("  ");
    sql.push_str(&acl_column("d.datacl"));
    if plus {
        sql.push_str(
            ",\n  CASE WHEN pg_catalog.has_database_privilege(d.datname, 'CONNECT')\n       ",
        );
        if ver >= 100000 {
            sql.push_str("OR pg_catalog.pg_has_role('pg_read_all_stats', 'USAGE')\n");
        }
        sql.push_str(
            "       THEN pg_catalog.pg_size_pretty(pg_catalog.pg_database_size(d.datname))\n       ELSE 'No Access'\n  END as \"Size\",\n  t.spcname as \"Tablespace\",\n  pg_catalog.shobj_description(d.oid, 'pg_database') as \"Description\"",
        );
    }
    sql.push_str("\nFROM pg_catalog.pg_database d\n");
    if plus {
        sql.push_str("  JOIN pg_catalog.pg_tablespace t on d.dattablespace = t.oid\n");
    }
    if pattern.is_some() {
        validate_sql_name_pattern(
            st,
            &mut sql,
            pattern,
            false,
            false,
            None,
            "d.datname",
            None,
            None,
            1,
        )?;
    }
    sql.push_str("ORDER BY 1;");
    let r = run(st, &sql)?;
    print_result(st, &r, "List of databases")
}

// ------------------------------------------------------------------ \dn

pub fn list_schemas(
    st: &mut PsqlState,
    pattern: Option<&str>,
    verbose: bool,
    show_system: bool,
) -> Result<(), ()> {
    let mut sql = String::from(
        "SELECT n.nspname AS \"Name\",\n  pg_catalog.pg_get_userbyid(n.nspowner) AS \"Owner\"",
    );
    if verbose {
        sql.push_str(",\n  ");
        sql.push_str(&acl_column("n.nspacl"));
        sql.push_str(",\n  pg_catalog.obj_description(n.oid, 'pg_namespace') AS \"Description\"");
    }
    sql.push_str("\nFROM pg_catalog.pg_namespace n\n");
    let have_where = !show_system && pattern.is_none();
    if have_where {
        sql.push_str("WHERE n.nspname !~ '^pg_' AND n.nspname <> 'information_schema'\n");
    }
    validate_sql_name_pattern(
        st,
        &mut sql,
        pattern,
        have_where,
        false,
        None,
        "n.nspname",
        None,
        None,
        2,
    )?;
    sql.push_str("ORDER BY 1;");
    let r = run(st, &sql)?;
    let mut footers: Option<Vec<String>> = None;
    if let Some(pat) = pattern {
        if server_version(st) >= 150000 {
            let pub_sql = format!(
                "SELECT pubname \nFROM pg_catalog.pg_publication p\n     JOIN pg_catalog.pg_publication_namespace pn ON p.oid = pn.pnpubid\n     JOIN pg_catalog.pg_namespace n ON n.oid = pn.pnnspid \nWHERE n.nspname = '{pat}'\nORDER BY 1"
            );
            let pubs = run(st, &pub_sql)?;
            if !pubs.rows.is_empty() {
                let mut fs = vec!["Publications:".to_string()];
                for i in 0..pubs.rows.len() {
                    fs.push(format!("    \"{}\"", cell(&pubs, i, 0)));
                }
                footers = Some(fs);
            }
        }
    }
    let mut t = result_to_table(&r);
    t.title = Some("List of schemas".to_string());
    t.footers = footers;
    print_result_mut(st, t, st.popt.clone())
}

// --------------------------------------------------------- \dt \di \dv ...
pub fn list_relations(
    st: &mut PsqlState,
    kinds: &str,
    pattern: Option<&str>,
    verbose: bool,
    show_system: bool,
) -> Result<(), ()> {
    let mut show_tables = kinds.contains('t');
    let show_indexes = kinds.contains('i');
    let mut show_views = kinds.contains('v');
    let mut show_matviews = kinds.contains('m');
    let mut show_seq = kinds.contains('s');
    let mut show_foreign = kinds.contains('E');
    let mut ntypes = 0;
    for b in [
        show_tables,
        show_indexes,
        show_views,
        show_matviews,
        show_seq,
        show_foreign,
    ] {
        if b {
            ntypes += 1;
        }
    }
    if ntypes == 0 {
        show_tables = true;
        show_views = true;
        show_matviews = true;
        show_seq = true;
        show_foreign = true;
    }
    let ver = server_version(st);
    let hide_am = hide_tableam(st);
    let mut sql = String::from(
        "SELECT n.nspname as \"Schema\",\n  c.relname as \"Name\",\n  CASE c.relkind WHEN 'r' THEN 'table' WHEN 'v' THEN 'view' WHEN 'm' THEN 'materialized view' WHEN 'i' THEN 'index' WHEN 'S' THEN 'sequence' WHEN 't' THEN 'TOAST table' WHEN 'f' THEN 'foreign table' WHEN 'p' THEN 'partitioned table' WHEN 'I' THEN 'partitioned index' END as \"Type\",\n  pg_catalog.pg_get_userbyid(c.relowner) as \"Owner\"",
    );
    if show_indexes {
        sql.push_str(",\n  c2.relname as \"Table\"");
    }
    if verbose {
        sql.push_str(",\n  CASE c.relpersistence WHEN 'p' THEN 'permanent' WHEN 't' THEN 'temporary' WHEN 'u' THEN 'unlogged' END as \"Persistence\"");
        if ver >= 120000 && !hide_am && (show_tables || show_matviews || show_indexes) {
            sql.push_str(",\n  am.amname as \"Access method\"");
        }
        sql.push_str(
            ",\n  pg_catalog.pg_size_pretty(pg_catalog.pg_table_size(c.oid)) as \"Size\",\n  pg_catalog.obj_description(c.oid, 'pg_class') as \"Description\"",
        );
    }
    sql.push_str(
        "\nFROM pg_catalog.pg_class c\n     LEFT JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace",
    );
    if ver >= 120000 && !hide_am && (show_tables || show_matviews || show_indexes) {
        sql.push_str("\n     LEFT JOIN pg_catalog.pg_am am ON am.oid = c.relam");
    }
    if show_indexes {
        sql.push_str(
            "\n     LEFT JOIN pg_catalog.pg_index i ON i.indexrelid = c.oid\n     LEFT JOIN pg_catalog.pg_class c2 ON i.indrelid = c2.oid",
        );
    }
    sql.push_str("\nWHERE c.relkind IN (");
    if show_tables {
        sql.push_str("'r','p',");
        if show_system || pattern.is_some() {
            sql.push_str("'t',");
        }
    }
    if show_views {
        sql.push_str("'v',");
    }
    if show_matviews {
        sql.push_str("'m',");
    }
    if show_indexes {
        sql.push_str("'i','I',");
    }
    if show_seq {
        sql.push_str("'S',");
    }
    if show_system || pattern.is_some() {
        sql.push_str("'s',");
    }
    if show_foreign {
        sql.push_str("'f',");
    }
    sql.push_str("''");
    sql.push_str(")\n");
    if !show_system && pattern.is_none() {
        sql.push_str(
            "      AND n.nspname <> 'pg_catalog'\n      AND n.nspname !~ '^pg_toast'\n      AND n.nspname <> 'information_schema'\n",
        );
    }
    validate_sql_name_pattern(
        st,
        &mut sql,
        pattern,
        true,
        false,
        Some("n.nspname"),
        "c.relname",
        None,
        Some("pg_catalog.pg_table_is_visible(c.oid)"),
        3,
    )?;
    sql.push_str("ORDER BY 1,2;");
    let r = run(st, &sql)?;
    if r.rows.is_empty() && !st.quiet {
        let msg = if let Some(pat) = pattern {
            if ntypes != 1 {
                format!("Did not find any relations named \"{pat}\".")
            } else if show_tables {
                format!("Did not find any tables named \"{pat}\".")
            } else if show_indexes {
                format!("Did not find any indexes named \"{pat}\".")
            } else if show_views {
                format!("Did not find any views named \"{pat}\".")
            } else if show_matviews {
                format!("Did not find any materialized views named \"{pat}\".")
            } else if show_seq {
                format!("Did not find any sequences named \"{pat}\".")
            } else if show_foreign {
                format!("Did not find any foreign tables named \"{pat}\".")
            } else {
                format!("Did not find any relations named \"{pat}\".")
            }
        } else if ntypes != 1 {
            "Did not find any relations.".to_string()
        } else if show_tables {
            "Did not find any tables.".to_string()
        } else if show_indexes {
            "Did not find any indexes.".to_string()
        } else if show_views {
            "Did not find any views.".to_string()
        } else if show_matviews {
            "Did not find any materialized views.".to_string()
        } else if show_seq {
            "Did not find any sequences.".to_string()
        } else if show_foreign {
            "Did not find any foreign tables.".to_string()
        } else {
            "Did not find any relations.".to_string()
        };
        eprintln!("{msg}");
        return Ok(());
    }
    let title = if ntypes != 1 {
        "List of relations"
    } else if show_tables {
        "List of tables"
    } else if show_indexes {
        "List of indexes"
    } else if show_views {
        "List of views"
    } else if show_matviews {
        "List of materialized views"
    } else if show_seq {
        "List of sequences"
    } else if show_foreign {
        "List of foreign tables"
    } else {
        "List of relations"
    };
    print_result(st, &r, title)
}

// ------------------------------------------------------------- \dp and \z
pub fn list_permissions(
    st: &mut PsqlState,
    pattern: Option<&str>,
    show_system: bool,
) -> Result<(), ()> {
    let ver = server_version(st);
    let mut sql = String::from(
        "SELECT n.nspname as \"Schema\",\n  c.relname as \"Name\",\n  CASE c.relkind WHEN 'r' THEN 'table' WHEN 'v' THEN 'view' WHEN 'm' THEN 'materialized view' WHEN 'S' THEN 'sequence' WHEN 'f' THEN 'foreign table' WHEN 'p' THEN 'partitioned table' END as \"Type\",\n  ",
    );
    sql.push_str(&acl_column("c.relacl"));
    sql.push_str(
        ",\n  pg_catalog.array_to_string(ARRAY(\n    SELECT attname || E':\\n  ' || pg_catalog.array_to_string(attacl, E'\\n  ')\n    FROM pg_catalog.pg_attribute a\n    WHERE attrelid = c.oid AND NOT attisdropped AND attacl IS NOT NULL\n  ), E'\\n') AS \"Column privileges\"",
    );
    if ver >= 90500 && ver < 100000 {
        sql.push_str(
            ",\n  pg_catalog.array_to_string(ARRAY(\n    SELECT polname\n    || CASE WHEN polcmd != '*' THEN\n           E' (' || polcmd::pg_catalog.text || E'):'\n       ELSE E':'\n       END\n    || CASE WHEN polqual IS NOT NULL THEN\n           E'\\n  (u): ' || pg_catalog.pg_get_expr(polqual, polrelid)\n       ELSE E''\n       END\n    || CASE WHEN polwithcheck IS NOT NULL THEN\n           E'\\n  (c): ' || pg_catalog.pg_get_expr(polwithcheck, polrelid)\n       ELSE E''\n       END    || CASE WHEN polroles <> '{0}' THEN\n           E'\\n  to: ' || pg_catalog.array_to_string(\n               ARRAY(\n                   SELECT rolname\n                   FROM pg_catalog.pg_roles\n                   WHERE oid = ANY (polroles)\n                   ORDER BY 1\n               ), E', ')\n       ELSE E''\n       END\n    FROM pg_catalog.pg_policy pol\n    WHERE polrelid = c.oid), E'\\n')\n    AS \"Policies\"",
        );
    }
    if ver >= 100000 {
        sql.push_str(
            ",\n  pg_catalog.array_to_string(ARRAY(\n    SELECT polname\n    || CASE WHEN NOT polpermissive THEN\n       E' (RESTRICTIVE)'\n       ELSE '' END\n    || CASE WHEN polcmd != '*' THEN\n           E' (' || polcmd::pg_catalog.text || E'):'\n       ELSE E':'\n       END\n    || CASE WHEN polqual IS NOT NULL THEN\n           E'\\n  (u): ' || pg_catalog.pg_get_expr(polqual, polrelid)\n       ELSE E''\n       END\n    || CASE WHEN polwithcheck IS NOT NULL THEN\n           E'\\n  (c): ' || pg_catalog.pg_get_expr(polwithcheck, polrelid)\n       ELSE E''\n       END    || CASE WHEN polroles <> '{0}' THEN\n           E'\\n  to: ' || pg_catalog.array_to_string(\n               ARRAY(\n                   SELECT rolname\n                   FROM pg_catalog.pg_roles\n                   WHERE oid = ANY (polroles)\n                   ORDER BY 1\n               ), E', ')\n       ELSE E''\n       END\n    FROM pg_catalog.pg_policy pol\n    WHERE polrelid = c.oid), E'\\n')\n    AS \"Policies\"",
        );
    }
    sql.push_str(
        "\nFROM pg_catalog.pg_class c\n     LEFT JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace\nWHERE c.relkind IN ('r','v','m','S','f','p')\n",
    );
    if !show_system && pattern.is_none() {
        sql.push_str(
            "      AND n.nspname <> 'pg_catalog'\n      AND n.nspname <> 'information_schema'\n",
        );
    }
    validate_sql_name_pattern(
        st,
        &mut sql,
        pattern,
        true,
        false,
        Some("n.nspname"),
        "c.relname",
        None,
        Some("pg_catalog.pg_table_is_visible(c.oid)"),
        3,
    )?;
    sql.push_str("ORDER BY 1, 2;");
    let r = run(st, &sql)?;
    print_result(st, &r, "Access privileges")
}

pub fn z_command(st: &mut PsqlState, cmd: &str, pattern: Option<&str>) -> Result<(), ()> {
    let show_system = cmd.contains('S');
    let save_expanded = st.popt.expanded;
    if cmd.contains('x') {
        st.popt.expanded = 1;
    }
    let res = list_permissions(st, pattern, show_system);
    st.popt.expanded = save_expanded;
    res
}

// ------------------------------------------------------------------ \ddp
pub fn list_default_acls(st: &mut PsqlState, pattern: Option<&str>) -> Result<(), ()> {
    let mut sql = String::from(
        "SELECT pg_catalog.pg_get_userbyid(d.defaclrole) AS \"Owner\",\n  n.nspname AS \"Schema\",\n  CASE d.defaclobjtype     WHEN 'r' THEN 'table' WHEN 'S' THEN 'sequence' WHEN 'f' THEN 'function'    WHEN 'T' THEN 'type' WHEN 'n' THEN 'schema' WHEN 'L' THEN 'large object' END AS \"Type\",\n  ",
    );
    sql.push_str(&acl_column("d.defaclacl"));
    sql.push_str(
        "\nFROM pg_catalog.pg_default_acl d\n     LEFT JOIN pg_catalog.pg_namespace n ON n.oid = d.defaclnamespace\n",
    );
    validate_sql_name_pattern(
        st,
        &mut sql,
        pattern,
        false,
        false,
        None,
        "n.nspname",
        Some("pg_catalog.pg_get_userbyid(d.defaclrole)"),
        None,
        3,
    )?;
    sql.push_str("ORDER BY 1, 2, 3;");
    let r = run(st, &sql)?;
    print_result(st, &r, "Default access privileges")
}

// ------------------------------------------------------------- \du \dg
pub fn describe_roles(
    st: &mut PsqlState,
    pattern: Option<&str>,
    verbose: bool,
    show_system: bool,
) -> Result<(), ()> {
    let ver = server_version(st);
    let mut sql = String::from(
        "SELECT r.rolname, r.rolsuper, r.rolinherit,\n  r.rolcreaterole, r.rolcreatedb, r.rolcanlogin,\n  r.rolconnlimit, r.rolvaliduntil",
    );
    if verbose {
        sql.push_str("\n, pg_catalog.shobj_description(r.oid, 'pg_authid') AS description");
    }
    sql.push_str("\n, r.rolreplication");
    if ver >= 90500 {
        sql.push_str("\n, r.rolbypassrls");
    }
    sql.push_str("\nFROM pg_catalog.pg_roles r\n");
    let have_where = !show_system && pattern.is_none();
    if have_where {
        sql.push_str("WHERE r.rolname !~ '^pg_'\n");
    }
    validate_sql_name_pattern(
        st,
        &mut sql,
        pattern,
        have_where,
        false,
        None,
        "r.rolname",
        None,
        None,
        1,
    )?;
    sql.push_str("ORDER BY 1;");
    let r = run(st, &sql)?;
    let mut headers = vec!["Role name".to_string(), "Attributes".to_string()];
    if verbose {
        headers.push("Description".to_string());
    }
    let mut cells: Vec<Vec<Option<String>>> = Vec::new();
    for i in 0..r.rows.len() {
        let mut attr: Vec<String> = Vec::new();
        if cell(&r, i, 1) == "t" {
            attr.push("Superuser".to_string());
        }
        if cell(&r, i, 2) != "t" {
            attr.push("No inheritance".to_string());
        }
        if cell(&r, i, 3) == "t" {
            attr.push("Create role".to_string());
        }
        if cell(&r, i, 4) == "t" {
            attr.push("Create DB".to_string());
        }
        if cell(&r, i, 5) != "t" {
            attr.push("Cannot login".to_string());
        }
        let repl_idx = if verbose { 9 } else { 8 };
        if cell(&r, i, repl_idx) == "t" {
            attr.push("Replication".to_string());
        }
        if ver >= 90500 {
            let bypass_idx = if verbose { 10 } else { 9 };
            if cell(&r, i, bypass_idx) == "t" {
                attr.push("Bypass RLS".to_string());
            }
        }
        let mut buf = attr.join(", ");
        let conns: i32 = cell(&r, i, 6).parse().unwrap_or(0);
        if conns >= 0 {
            if !buf.is_empty() {
                buf.push('\n');
            }
            if conns == 0 {
                buf.push_str("No connections");
            } else if conns == 1 {
                buf.push_str("1 connection");
            } else {
                buf.push_str(&format!("{conns} connections"));
            }
        }
        let valid = cell(&r, i, 7);
        if !valid.is_empty() {
            if !buf.is_empty() {
                buf.push('\n');
            }
            buf.push_str("Password valid until ");
            buf.push_str(&valid);
        }
        let mut row = vec![Some(cell(&r, i, 0)), Some(buf)];
        if verbose {
            row.push(Some(cell(&r, i, 8)));
        }
        cells.push(row);
    }
    let t = Table {
        title: Some("List of roles".to_string()),
        headers,
        aligns: vec!['l'; if verbose { 3 } else { 2 }],
        cells,
        footers: Some(Vec::new()),
    };
    print_result_mut(st, t, st.popt.clone())
}

// ------------------------------------------------------------- \dx \dx+
pub fn list_extensions(st: &mut PsqlState, pattern: Option<&str>) -> Result<(), ()> {
    let mut sql = String::from(
        "SELECT e.extname AS \"Name\", e.extversion AS \"Version\", ae.default_version AS \"Default version\",n.nspname AS \"Schema\", d.description AS \"Description\"\nFROM pg_catalog.pg_extension e LEFT JOIN pg_catalog.pg_namespace n ON n.oid = e.extnamespace LEFT JOIN pg_catalog.pg_description d ON d.objoid = e.oid AND d.classoid = 'pg_catalog.pg_extension'::pg_catalog.regclass LEFT JOIN pg_catalog.pg_available_extensions() ae(name, default_version, comment) ON ae.name = e.extname\n",
    );
    validate_sql_name_pattern(
        st,
        &mut sql,
        pattern,
        false,
        false,
        None,
        "e.extname",
        None,
        None,
        1,
    )?;
    sql.push_str("ORDER BY 1;");
    let r = run(st, &sql)?;
    print_result(st, &r, "List of installed extensions")
}

pub fn list_extension_contents(st: &mut PsqlState, pattern: Option<&str>) -> Result<(), ()> {
    let mut sql = String::from("SELECT e.extname, e.oid\nFROM pg_catalog.pg_extension e\n");
    validate_sql_name_pattern(
        st,
        &mut sql,
        pattern,
        false,
        false,
        None,
        "e.extname",
        None,
        None,
        1,
    )?;
    sql.push_str("ORDER BY 1;");
    let r = run(st, &sql)?;
    if r.rows.is_empty() {
        if !st.quiet {
            if let Some(p) = pattern {
                eprintln!("Did not find any extension named \"{p}\".");
            } else {
                eprintln!("Did not find any extensions.");
            }
        }
        return Err(());
    }
    for i in 0..r.rows.len() {
        let extname = cell(&r, i, 0);
        let oid = cell(&r, i, 1);
        let q = format!(
            "SELECT pg_catalog.pg_describe_object(classid, objid, 0) AS \"Object description\"\nFROM pg_catalog.pg_depend\nWHERE refclassid = 'pg_catalog.pg_extension'::pg_catalog.regclass AND refobjid = '{oid}' AND deptype = 'e'\nORDER BY 1;"
        );
        let res = run(st, &q)?;
        print_result(st, &res, &format!("Objects in extension \"{extname}\""))?;
    }
    Ok(())
}

// ------------------------------------------------------------------ \dy
pub fn list_event_triggers(
    st: &mut PsqlState,
    pattern: Option<&str>,
    verbose: bool,
) -> Result<(), ()> {
    if server_version(st) < 90300 {
        eprintln!(
            "The server (version {}) does not support event triggers.",
            format_pg_version(st)
        );
        return Ok(());
    }
    let mut sql = String::from(
        "SELECT evtname as \"Name\", evtevent as \"Event\", pg_catalog.pg_get_userbyid(e.evtowner) as \"Owner\",\n case evtenabled when 'O' then 'enabled'  when 'R' then 'replica'  when 'A' then 'always'  when 'D' then 'disabled' end as \"Enabled\",\n e.evtfoid::pg_catalog.regproc as \"Function\", pg_catalog.array_to_string(array(select x from pg_catalog.unnest(evttags) as t(x)), ', ') as \"Tags\"",
    );
    if verbose {
        sql.push_str(",\npg_catalog.obj_description(e.oid, 'pg_event_trigger') as \"Description\"");
    }
    sql.push_str("\nFROM pg_catalog.pg_event_trigger e ");
    validate_sql_name_pattern(
        st, &mut sql, pattern, false, false, None, "evtname", None, None, 1,
    )?;
    sql.push_str("ORDER BY 1");
    let r = run(st, &sql)?;
    print_result(st, &r, "List of event triggers")
}

// ------------------------------------------------------------------ \dL
pub fn list_languages(
    st: &mut PsqlState,
    pattern: Option<&str>,
    verbose: bool,
    show_system: bool,
) -> Result<(), ()> {
    let mut sql = String::from(
        "SELECT l.lanname AS \"Name\",\n       pg_catalog.pg_get_userbyid(l.lanowner) as \"Owner\",\n       l.lanpltrusted AS \"Trusted\"",
    );
    if verbose {
        sql.push_str(",\n       NOT l.lanispl AS \"Internal language\",\n       l.lanplcallfoid::pg_catalog.regprocedure AS \"Call handler\",\n       l.lanvalidator::pg_catalog.regprocedure AS \"Validator\",\n       l.laninline::pg_catalog.regprocedure AS \"Inline handler\",\n       ");
        sql.push_str(&acl_column("l.lanacl"));
    }
    sql.push_str(
        ",\n       d.description AS \"Description\"\nFROM pg_catalog.pg_language l\nLEFT JOIN pg_catalog.pg_description d\n  ON d.classoid = l.tableoid AND d.objoid = l.oid\n  AND d.objsubid = 0\n",
    );
    if pattern.is_some() {
        validate_sql_name_pattern(
            st,
            &mut sql,
            pattern,
            false,
            false,
            None,
            "l.lanname",
            None,
            None,
            2,
        )?;
    }
    if !show_system && pattern.is_none() {
        sql.push_str("WHERE l.lanplcallfoid != 0\n");
    }
    sql.push_str("ORDER BY 1;");
    let r = run(st, &sql)?;
    print_result(st, &r, "List of languages")
}

// ------------------------------------------------------------------ \dD
pub fn list_domains(
    st: &mut PsqlState,
    pattern: Option<&str>,
    verbose: bool,
    show_system: bool,
) -> Result<(), ()> {
    let mut sql = String::from(
        "SELECT n.nspname as \"Schema\",\n       t.typname as \"Name\",\n       pg_catalog.format_type(t.typbasetype, t.typtypmod) as \"Type\",\n       (SELECT c.collname FROM pg_catalog.pg_collation c, pg_catalog.pg_type bt\n        WHERE c.oid = t.typcollation AND bt.oid = t.typbasetype AND t.typcollation <> bt.typcollation) as \"Collation\",\n       CASE WHEN t.typnotnull THEN 'not null' END as \"Nullable\",\n       t.typdefault as \"Default\",\n       pg_catalog.array_to_string(ARRAY(\n         SELECT pg_catalog.pg_get_constraintdef(r.oid, true) FROM pg_catalog.pg_constraint r WHERE t.oid = r.contypid AND r.contype = 'c' ORDER BY r.conname\n       ), ' ') as \"Check\"",
    );
    if verbose {
        sql.push_str(",\n  ");
        sql.push_str(&acl_column("t.typacl"));
        sql.push_str(",\n       d.description as \"Description\"");
    }
    sql.push_str(
        "\nFROM pg_catalog.pg_type t\n     LEFT JOIN pg_catalog.pg_namespace n ON n.oid = t.typnamespace\n",
    );
    if verbose {
        sql.push_str(
            "     LEFT JOIN pg_catalog.pg_description d ON d.classoid = t.tableoid AND d.objoid = t.oid AND d.objsubid = 0\n",
        );
    }
    sql.push_str("WHERE t.typtype = 'd'\n");
    if !show_system && pattern.is_none() {
        sql.push_str(
            "      AND n.nspname <> 'pg_catalog'\n      AND n.nspname <> 'information_schema'\n",
        );
    }
    validate_sql_name_pattern(
        st,
        &mut sql,
        pattern,
        true,
        false,
        Some("n.nspname"),
        "t.typname",
        None,
        Some("pg_catalog.pg_type_is_visible(t.oid)"),
        3,
    )?;
    sql.push_str("ORDER BY 1, 2;");
    let r = run(st, &sql)?;
    print_result(st, &r, "List of domains")
}

// ------------------------------------------------------------------ \dC
pub fn list_casts(st: &mut PsqlState, pattern: Option<&str>, verbose: bool) -> Result<(), ()> {
    let mut sql = String::from(
        "SELECT pg_catalog.format_type(castsource, NULL) AS \"Source type\",\n       pg_catalog.format_type(casttarget, NULL) AS \"Target type\",\n       CASE WHEN c.castmethod = 'b' THEN '(binary coercible)'\n            WHEN c.castmethod = 'i' THEN '(with inout)'\n            ELSE p.proname\n       END AS \"Function\",\n       CASE WHEN c.castcontext = 'e' THEN 'no'\n            WHEN c.castcontext = 'a' THEN 'in assignment'\n            ELSE 'yes'\n       END AS \"Implicit?\"",
    );
    if verbose {
        sql.push_str(
            ",\n       CASE WHEN p.proleakproof THEN 'yes'\n            ELSE 'no'\n       END AS \"Leakproof?\",\n       d.description AS \"Description\"",
        );
    }
    sql.push_str(
        "\nFROM pg_catalog.pg_cast c LEFT JOIN pg_catalog.pg_proc p\n     ON c.castfunc = p.oid\n     LEFT JOIN pg_catalog.pg_type ts\n     ON c.castsource = ts.oid\n     LEFT JOIN pg_catalog.pg_namespace ns\n     ON ns.oid = ts.typnamespace\n     LEFT JOIN pg_catalog.pg_type tt\n     ON c.casttarget = tt.oid\n     LEFT JOIN pg_catalog.pg_namespace nt\n     ON nt.oid = tt.typnamespace\n",
    );
    if verbose {
        sql.push_str(
            "     LEFT JOIN pg_catalog.pg_description d\n     ON d.classoid = c.tableoid AND d.objoid = c.oid AND d.objsubid = 0\n",
        );
    }
    sql.push_str("WHERE ( (true");
    validate_sql_name_pattern(
        st,
        &mut sql,
        pattern,
        true,
        false,
        Some("ns.nspname"),
        "ts.typname",
        Some("pg_catalog.format_type(ts.oid, NULL)"),
        Some("pg_catalog.pg_type_is_visible(ts.oid)"),
        3,
    )?;
    sql.push_str(") OR (true");
    validate_sql_name_pattern(
        st,
        &mut sql,
        pattern,
        true,
        false,
        Some("nt.nspname"),
        "tt.typname",
        Some("pg_catalog.format_type(tt.oid, NULL)"),
        Some("pg_catalog.pg_type_is_visible(tt.oid)"),
        3,
    )?;
    sql.push_str(") )\nORDER BY 1, 2;");
    let r = run(st, &sql)?;
    print_result(st, &r, "List of casts")
}

// ------------------------------------------------------------------ \dO
pub fn list_collations(
    st: &mut PsqlState,
    pattern: Option<&str>,
    verbose: bool,
    show_system: bool,
) -> Result<(), ()> {
    let ver = server_version(st);
    let mut sql = String::from("SELECT\n  n.nspname AS \"Schema\",\n  c.collname AS \"Name\",\n");
    if ver >= 100000 {
        sql.push_str(
            "  CASE c.collprovider WHEN 'd' THEN 'default' WHEN 'b' THEN 'builtin' WHEN 'c' THEN 'libc' WHEN 'i' THEN 'icu' END AS \"Provider\",\n",
        );
    } else {
        sql.push_str("  'libc' AS \"Provider\",\n");
    }
    sql.push_str("  c.collcollate AS \"Collate\",\n  c.collctype AS \"Ctype\",\n");
    if ver >= 170000 {
        sql.push_str("  c.colllocale AS \"Locale\",\n");
    } else if ver >= 150000 {
        sql.push_str("  c.colliculocale AS \"Locale\",\n");
    } else {
        sql.push_str("  c.collcollate AS \"Locale\",\n");
    }
    if ver >= 160000 {
        sql.push_str("  c.collicurules AS \"ICU Rules\",\n");
    } else {
        sql.push_str("  NULL AS \"ICU Rules\",\n");
    }
    if ver >= 120000 {
        sql.push_str(
            "  CASE WHEN c.collisdeterministic THEN 'yes' ELSE 'no' END AS \"Deterministic?\"",
        );
    } else {
        sql.push_str("  'yes' AS \"Deterministic?\"");
    }
    if verbose {
        sql.push_str(",\n  pg_catalog.obj_description(c.oid, 'pg_collation') AS \"Description\"");
    }
    sql.push_str(
        "\nFROM pg_catalog.pg_collation c, pg_catalog.pg_namespace n\nWHERE n.oid = c.collnamespace\n",
    );
    if !show_system && pattern.is_none() {
        sql.push_str(
            "      AND n.nspname <> 'pg_catalog'\n      AND n.nspname <> 'information_schema'\n",
        );
    }
    sql.push_str("      AND c.collencoding IN (-1, pg_catalog.pg_char_to_encoding(pg_catalog.getdatabaseencoding()))\n");
    validate_sql_name_pattern(
        st,
        &mut sql,
        pattern,
        true,
        false,
        Some("n.nspname"),
        "c.collname",
        None,
        Some("pg_catalog.pg_collation_is_visible(c.oid)"),
        3,
    )?;
    sql.push_str("ORDER BY 1, 2;");
    let r = run(st, &sql)?;
    print_result(st, &r, "List of collations")
}

// ------------------------------------------------------------------ \dc
pub fn list_conversions(
    st: &mut PsqlState,
    pattern: Option<&str>,
    verbose: bool,
    show_system: bool,
) -> Result<(), ()> {
    let mut sql = String::from(
        "SELECT n.nspname AS \"Schema\",\n       c.conname AS \"Name\",\n       pg_catalog.pg_encoding_to_char(c.conforencoding) AS \"Source\",\n       pg_catalog.pg_encoding_to_char(c.contoencoding) AS \"Destination\",\n       CASE WHEN c.condefault THEN 'yes'\n       ELSE 'no' END AS \"Default?\"",
    );
    if verbose {
        sql.push_str(",\n       d.description AS \"Description\"");
    }
    sql.push_str(
        "\nFROM pg_catalog.pg_conversion c\n     JOIN pg_catalog.pg_namespace n ON n.oid = c.connamespace\n",
    );
    if verbose {
        sql.push_str(
            "LEFT JOIN pg_catalog.pg_description d ON d.classoid = c.tableoid\n          AND d.objoid = c.oid AND d.objsubid = 0\n",
        );
    }
    sql.push_str("WHERE true\n");
    if !show_system && pattern.is_none() {
        sql.push_str("  AND n.nspname <> 'pg_catalog'\n  AND n.nspname <> 'information_schema'\n");
    }
    validate_sql_name_pattern(
        st,
        &mut sql,
        pattern,
        true,
        false,
        Some("n.nspname"),
        "c.conname",
        None,
        Some("pg_catalog.pg_conversion_is_visible(c.oid)"),
        3,
    )?;
    sql.push_str("ORDER BY 1, 2;");
    let r = run(st, &sql)?;
    print_result(st, &r, "List of conversions")
}

// ------------------------------------------------------------------ \dconfig
pub fn describe_configuration_parameters(
    st: &mut PsqlState,
    pattern: Option<&str>,
    verbose: bool,
) -> Result<(), ()> {
    let ver = server_version(st);
    let mut sql = String::from(
        "SELECT s.name AS \"Parameter\", pg_catalog.current_setting(s.name) AS \"Value\"",
    );
    if verbose {
        sql.push_str(", s.vartype AS \"Type\", s.context AS \"Context\", ");
        if ver >= 150000 {
            sql.push_str(&acl_column("p.paracl"));
        } else {
            sql.push_str("NULL AS \"Access privileges\"");
        }
    }
    sql.push_str("\nFROM pg_catalog.pg_settings s\n");
    if verbose && ver >= 150000 {
        sql.push_str(
            "  LEFT JOIN pg_catalog.pg_parameter_acl p\n  ON pg_catalog.lower(s.name) = p.parname\n",
        );
    }
    if pattern.is_some() {
        let _ = process_sql_name_pattern(
            st,
            &mut sql,
            pattern,
            false,
            false,
            None,
            "pg_catalog.lower(s.name)",
            None,
            None,
        );
    } else {
        sql.push_str(
            "WHERE s.source <> 'default' AND\n      s.setting IS DISTINCT FROM s.boot_val\n",
        );
    }
    sql.push_str("ORDER BY 1;");
    let r = run(st, &sql)?;
    let title = if pattern.is_some() {
        "List of configuration parameters"
    } else {
        "List of non-default configuration parameters"
    };
    print_result(st, &r, title)
}

// ------------------------------------------------------------------ \dA
pub fn describe_access_methods(
    st: &mut PsqlState,
    pattern: Option<&str>,
    verbose: bool,
) -> Result<(), ()> {
    if server_version(st) < 90600 {
        eprintln!(
            "The server (version {}) does not support access methods.",
            format_pg_version(st)
        );
        return Ok(());
    }
    let mut sql = String::from(
        "SELECT amname AS \"Name\",\n  CASE amtype WHEN 'i' THEN 'Index' WHEN 't' THEN 'Table' END AS \"Type\"",
    );
    if verbose {
        sql.push_str(
            ",\n  amhandler AS \"Handler\",\n  pg_catalog.obj_description(oid, 'pg_am') AS \"Description\"",
        );
    }
    sql.push_str("\nFROM pg_catalog.pg_am\n");
    validate_sql_name_pattern(
        st, &mut sql, pattern, false, false, None, "amname", None, None, 1,
    )?;
    sql.push_str("ORDER BY 1;");
    let r = run(st, &sql)?;
    print_result(st, &r, "List of access methods")
}

// ------------------------------------------------------------------ \db
pub fn describe_tablespaces(
    st: &mut PsqlState,
    pattern: Option<&str>,
    verbose: bool,
) -> Result<(), ()> {
    let mut sql = String::from(
        "SELECT spcname AS \"Name\",\n  pg_catalog.pg_get_userbyid(spcowner) AS \"Owner\",\n  pg_catalog.pg_tablespace_location(oid) AS \"Location\"",
    );
    if verbose {
        sql.push_str(",\n  ");
        sql.push_str(&acl_column("spcacl"));
        sql.push_str(
            ",\n  spcoptions AS \"Options\",\n  pg_catalog.pg_size_pretty(pg_catalog.pg_tablespace_size(oid)) AS \"Size\",\n  pg_catalog.shobj_description(oid, 'pg_tablespace') AS \"Description\"",
        );
    }
    sql.push_str("\nFROM pg_catalog.pg_tablespace\n");
    validate_sql_name_pattern(
        st, &mut sql, pattern, false, false, None, "spcname", None, None, 1,
    )?;
    sql.push_str("ORDER BY 1;");
    let r = run(st, &sql)?;
    print_result(st, &r, "List of tablespaces")
}

// ------------------------------------------------------------------ \da
pub fn describe_aggregates(
    st: &mut PsqlState,
    pattern: Option<&str>,
    _verbose: bool,
    show_system: bool,
) -> Result<(), ()> {
    let ver = server_version(st);
    let mut sql = String::from(
        "SELECT n.nspname as \"Schema\",\n  p.proname AS \"Name\",\n  pg_catalog.format_type(p.prorettype, NULL) AS \"Result data type\",\n  CASE WHEN p.pronargs = 0\n    THEN CAST('*' AS pg_catalog.text)\n    ELSE pg_catalog.pg_get_function_arguments(p.oid)\n  END AS \"Argument data types\",\n",
    );
    if ver >= 110000 {
        sql.push_str(
            "  pg_catalog.obj_description(p.oid, 'pg_proc') as \"Description\"\nFROM pg_catalog.pg_proc p\n     LEFT JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace\nWHERE p.prokind = 'a'\n",
        );
    } else {
        sql.push_str(
            "  pg_catalog.obj_description(p.oid, 'pg_proc') as \"Description\"\nFROM pg_catalog.pg_proc p\n     LEFT JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace\nWHERE p.proisagg\n",
        );
    }
    if !show_system && pattern.is_none() {
        sql.push_str(
            "      AND n.nspname <> 'pg_catalog'\n      AND n.nspname <> 'information_schema'\n",
        );
    }
    validate_sql_name_pattern(
        st,
        &mut sql,
        pattern,
        true,
        false,
        Some("n.nspname"),
        "p.proname",
        None,
        Some("pg_catalog.pg_function_is_visible(p.oid)"),
        3,
    )?;
    sql.push_str("ORDER BY 1, 2, 4;");
    let r = run(st, &sql)?;
    print_result(st, &r, "List of aggregate functions")
}

// ------------------------------------------------------------------ \dT
pub fn describe_types(
    st: &mut PsqlState,
    pattern: Option<&str>,
    verbose: bool,
    show_system: bool,
) -> Result<(), ()> {
    let mut sql = String::from(
        "SELECT n.nspname as \"Schema\",\n  pg_catalog.format_type(t.oid, NULL) AS \"Name\",\n",
    );
    if verbose {
        sql.push_str(
            "  t.typname AS \"Internal name\",\n  CASE WHEN t.typrelid != 0\n      THEN CAST('tuple' AS pg_catalog.text)\n    WHEN t.typlen < 0\n      THEN CAST('var' AS pg_catalog.text)\n    ELSE CAST(t.typlen AS pg_catalog.text)\n  END AS \"Size\",\n  pg_catalog.array_to_string(\n      ARRAY(\n          SELECT e.enumlabel\n          FROM pg_catalog.pg_enum e\n          WHERE e.enumtypid = t.oid\n          ORDER BY e.enumsortorder\n      ),\n      E'\\n'\n  ) AS \"Elements\",\n  pg_catalog.pg_get_userbyid(t.typowner) AS \"Owner\",\n",
        );
        sql.push_str(&acl_column("t.typacl"));
        sql.push_str(",\n  ");
    }
    sql.push_str(
        "  pg_catalog.obj_description(t.oid, 'pg_type') as \"Description\"\nFROM pg_catalog.pg_type t\n     LEFT JOIN pg_catalog.pg_namespace n ON n.oid = t.typnamespace\nWHERE (t.typrelid = 0 OR (SELECT c.relkind = 'c' FROM pg_catalog.pg_class c WHERE c.oid = t.typrelid))\n",
    );
    if pattern.map_or(true, |p| !p.contains("[]")) {
        sql.push_str(
            "  AND NOT EXISTS(SELECT 1 FROM pg_catalog.pg_type el WHERE el.oid = t.typelem AND el.typarray = t.oid)\n",
        );
    }
    if !show_system && pattern.is_none() {
        sql.push_str(
            "      AND n.nspname <> 'pg_catalog'\n      AND n.nspname <> 'information_schema'\n",
        );
    }
    let mapped = pattern.map(map_typename_pattern);
    validate_sql_name_pattern(
        st,
        &mut sql,
        mapped.as_deref().or(pattern),
        true,
        false,
        Some("n.nspname"),
        "t.typname",
        Some("pg_catalog.format_type(t.oid, NULL)"),
        Some("pg_catalog.pg_type_is_visible(t.oid)"),
        3,
    )?;
    sql.push_str("ORDER BY 1, 2;");
    let r = run(st, &sql)?;
    print_result(st, &r, "List of data types")
}

// ------------------------------------------------------------------ \df
pub fn describe_functions(
    st: &mut PsqlState,
    functypes: &str,
    pattern: Option<&str>,
    arg_patterns: &[String],
    verbose: bool,
    show_system: bool,
) -> Result<(), ()> {
    let ver = server_version(st);
    if !functypes.chars().all(|c| "anptwSx+".contains(c)) {
        eprintln!("\\df only takes [anptwSx+] as options");
        return Ok(());
    }
    let mut show_aggregate = functypes.contains('a');
    let mut show_normal = functypes.contains('n');
    let mut show_procedure = functypes.contains('p');
    let mut show_trigger = functypes.contains('t');
    let mut show_window = functypes.contains('w');
    if show_procedure && ver < 110000 {
        eprintln!(
            "\\df does not take a \"p\" option with server version {}",
            format_pg_version(st)
        );
        return Ok(());
    }
    if !show_aggregate && !show_normal && !show_procedure && !show_trigger && !show_window {
        show_aggregate = true;
        show_normal = true;
        show_trigger = true;
        show_window = true;
        if ver >= 110000 {
            show_procedure = true;
        }
    }
    let mut sql = String::from(
        "SELECT n.nspname as \"Schema\",\n  p.proname as \"Name\",\n  pg_catalog.pg_get_function_result(p.oid) as \"Result data type\",\n  pg_catalog.pg_get_function_arguments(p.oid) as \"Argument data types\",\n CASE p.prokind\n  WHEN 'a' THEN 'agg'\n  WHEN 'w' THEN 'window'\n  WHEN 'p' THEN 'proc'\n  ELSE 'func'\n END as \"Type\"",
    );
    if verbose {
        sql.push_str(
            ",\n CASE\n  WHEN p.provolatile = 'i' THEN 'immutable'\n  WHEN p.provolatile = 's' THEN 'stable'\n  WHEN p.provolatile = 'v' THEN 'volatile'\n END as \"Volatility\",\n CASE\n  WHEN p.proparallel = 'r' THEN 'restricted'\n  WHEN p.proparallel = 's' THEN 'safe'\n  WHEN p.proparallel = 'u' THEN 'unsafe'\n END as \"Parallel\",\n pg_catalog.pg_get_userbyid(p.proowner) as \"Owner\",\n CASE WHEN prosecdef THEN 'definer' ELSE 'invoker' END AS \"Security\",\n CASE WHEN p.proleakproof THEN 'yes' ELSE 'no' END as \"Leakproof?\",\n ",
        );
        sql.push_str(&acl_column("p.proacl"));
        sql.push_str(",\n l.lanname as \"Language\",\n CASE WHEN l.lanname IN ('internal', 'c') THEN p.prosrc END as \"Internal name\",\n pg_catalog.obj_description(p.oid, 'pg_proc') as \"Description\"");
    }
    sql.push_str(
        "\nFROM pg_catalog.pg_proc p\n     LEFT JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace\n",
    );
    for i in 0..arg_patterns.len() {
        sql.push_str(&format!(
            "     LEFT JOIN pg_catalog.pg_type t{i} ON t{i}.oid = p.proargtypes[{i}]\n     LEFT JOIN pg_catalog.pg_namespace nt{i} ON nt{i}.oid = t{i}.typnamespace\n"
        ));
    }
    if verbose {
        sql.push_str("     LEFT JOIN pg_catalog.pg_language l ON l.oid = p.prolang\n");
    }
    let mut have_where = false;
    if show_normal && show_aggregate && show_procedure && show_trigger && show_window {
        // no type filter
    } else if show_normal {
        if !show_aggregate {
            if have_where {
                sql.push_str("      AND ");
            } else {
                sql.push_str("WHERE ");
                have_where = true;
            }
            if ver >= 110000 {
                sql.push_str("p.prokind <> 'a'\n");
            } else {
                sql.push_str("NOT p.proisagg\n");
            }
        }
        if !show_procedure && ver >= 110000 {
            if have_where {
                sql.push_str("      AND ");
            } else {
                sql.push_str("WHERE ");
                have_where = true;
            }
            sql.push_str("p.prokind <> 'p'\n");
        }
        if !show_trigger {
            if have_where {
                sql.push_str("      AND ");
            } else {
                sql.push_str("WHERE ");
                have_where = true;
            }
            sql.push_str("p.prorettype <> 'pg_catalog.trigger'::pg_catalog.regtype\n");
        }
        if !show_window {
            if have_where {
                sql.push_str("      AND ");
            } else {
                sql.push_str("WHERE ");
                have_where = true;
            }
            if ver >= 110000 {
                sql.push_str("p.prokind <> 'w'\n");
            } else {
                sql.push_str("NOT p.proiswindow\n");
            }
        }
    } else {
        let mut needs_or = false;
        sql.push_str("WHERE (\n       ");
        have_where = true;
        if show_aggregate {
            sql.push_str("p.prokind = 'a'\n");
            needs_or = true;
        }
        if show_trigger {
            if needs_or {
                sql.push_str("       OR ");
            }
            sql.push_str("p.prorettype = 'pg_catalog.trigger'::pg_catalog.regtype\n");
            needs_or = true;
        }
        if show_procedure {
            if needs_or {
                sql.push_str("       OR ");
            }
            sql.push_str("p.prokind = 'p'\n");
            needs_or = true;
        }
        if show_window {
            if needs_or {
                sql.push_str("       OR ");
            }
            sql.push_str("p.prokind = 'w'\n");
        }
        sql.push_str("      )\n");
    }
    validate_sql_name_pattern(
        st,
        &mut sql,
        pattern,
        have_where,
        false,
        Some("n.nspname"),
        "p.proname",
        None,
        Some("pg_catalog.pg_function_is_visible(p.oid)"),
        3,
    )?;
    let mut have_where = true;
    for (i, ap) in arg_patterns.iter().enumerate() {
        if ap != "-" {
            let nspname = format!("nt{i}.nspname");
            let typname = format!("t{i}.typname");
            let ft = format!("pg_catalog.format_type(t{i}.oid, NULL)");
            let tiv = format!("pg_catalog.pg_type_is_visible(t{i}.oid)");
            let mapped = map_typename_pattern(ap);
            validate_sql_name_pattern(
                st,
                &mut sql,
                Some(&mapped),
                have_where,
                false,
                Some(&nspname),
                &typname,
                Some(&ft),
                Some(&tiv),
                3,
            )?;
            have_where = true;
        } else {
            sql.push_str(&format!("  AND t{i}.typname IS NULL\n"));
        }
    }
    if !show_system && pattern.is_none() {
        sql.push_str(
            "      AND n.nspname <> 'pg_catalog'\n      AND n.nspname <> 'information_schema'\n",
        );
    }
    sql.push_str("ORDER BY 1, 2, 4;");
    let r = run(st, &sql)?;
    print_result(st, &r, "List of functions")
}

// ------------------------------------------------------------------ \do
pub fn describe_operators(
    st: &mut PsqlState,
    pattern: Option<&str>,
    mut arg_patterns: &[String],
    verbose: bool,
    show_system: bool,
) -> Result<(), ()> {
    let mut sql = String::from(
        "SELECT n.nspname as \"Schema\",\n  o.oprname AS \"Name\",\n  CASE WHEN o.oprkind='l' THEN NULL ELSE pg_catalog.format_type(o.oprleft, NULL) END AS \"Left arg type\",\n  CASE WHEN o.oprkind='r' THEN NULL ELSE pg_catalog.format_type(o.oprright, NULL) END AS \"Right arg type\",\n  pg_catalog.format_type(o.oprresult, NULL) AS \"Result type\",\n",
    );
    if verbose {
        sql.push_str(
            "  o.oprcode AS \"Function\",\n  CASE WHEN p.proleakproof THEN 'yes' ELSE 'no' END AS \"Leakproof?\",\n",
        );
    }
    sql.push_str(
        "  coalesce(pg_catalog.obj_description(o.oid, 'pg_operator'),\n           pg_catalog.obj_description(o.oprcode, 'pg_proc')) AS \"Description\"\nFROM pg_catalog.pg_operator o\n     LEFT JOIN pg_catalog.pg_namespace n ON n.oid = o.oprnamespace\n",
    );
    if arg_patterns.len() >= 2 {
        arg_patterns = &arg_patterns[..2];
        sql.push_str(
            "     LEFT JOIN pg_catalog.pg_type t0 ON t0.oid = o.oprleft\n     LEFT JOIN pg_catalog.pg_namespace nt0 ON nt0.oid = t0.typnamespace\n     LEFT JOIN pg_catalog.pg_type t1 ON t1.oid = o.oprright\n     LEFT JOIN pg_catalog.pg_namespace nt1 ON nt1.oid = t1.typnamespace\n",
        );
    } else if arg_patterns.len() == 1 {
        sql.push_str(
            "     LEFT JOIN pg_catalog.pg_type t0 ON t0.oid = o.oprright\n     LEFT JOIN pg_catalog.pg_namespace nt0 ON nt0.oid = t0.typnamespace\n",
        );
    }
    if verbose {
        sql.push_str("     LEFT JOIN pg_catalog.pg_proc p ON p.oid = o.oprcode\n");
    }
    if !show_system && pattern.is_none() {
        sql.push_str(
            "WHERE n.nspname <> 'pg_catalog'\n      AND n.nspname <> 'information_schema'\n",
        );
    }
    validate_sql_name_pattern(
        st,
        &mut sql,
        pattern,
        !show_system && pattern.is_none(),
        true,
        Some("n.nspname"),
        "o.oprname",
        None,
        Some("pg_catalog.pg_operator_is_visible(o.oid)"),
        3,
    )?;
    if arg_patterns.len() == 1 {
        sql.push_str("  AND o.oprleft = 0\n");
    }
    for (i, ap) in arg_patterns.iter().enumerate() {
        if ap != "-" {
            let nspname = format!("nt{i}.nspname");
            let typname = format!("t{i}.typname");
            let ft = format!("pg_catalog.format_type(t{i}.oid, NULL)");
            let tiv = format!("pg_catalog.pg_type_is_visible(t{i}.oid)");
            let mapped = map_typename_pattern(ap);
            validate_sql_name_pattern(
                st,
                &mut sql,
                Some(&mapped),
                true,
                false,
                Some(&nspname),
                &typname,
                Some(&ft),
                Some(&tiv),
                3,
            )?;
        } else {
            sql.push_str(&format!("  AND t{i}.typname IS NULL\n"));
        }
    }
    sql.push_str("ORDER BY 1, 2, 3, 4;");
    let r = run(st, &sql)?;
    print_result(st, &r, "List of operators")
}

// ------------------------------------------------------------- \dRs \dRp
pub fn list_publications(st: &mut PsqlState, pattern: Option<&str>) -> Result<(), ()> {
    let ver = server_version(st);
    if ver < 100000 {
        eprintln!(
            "The server (version {}) does not support publications.",
            format_pg_version(st)
        );
        return Ok(());
    }
    let mut sql = String::from(
        "SELECT pubname AS \"Name\",\n  pg_catalog.pg_get_userbyid(pubowner) AS \"Owner\",\n  puballtables AS \"All tables\",\n  pubinsert AS \"Inserts\",\n  pubupdate AS \"Updates\",\n  pubdelete AS \"Deletes\"",
    );
    if ver >= 110000 {
        sql.push_str(",\n  pubtruncate AS \"Truncates\"");
    }
    if ver >= 180000 {
        sql.push_str(",\n (CASE pubgencols\n    WHEN 'n' THEN 'none'\n    WHEN 's' THEN 'stored'\n   END) AS \"Generated columns\"");
    }
    if ver >= 130000 {
        sql.push_str(",\n  pubviaroot AS \"Via root\"");
    }
    sql.push_str("\nFROM pg_catalog.pg_publication\n");
    validate_sql_name_pattern(
        st, &mut sql, pattern, false, false, None, "pubname", None, None, 1,
    )?;
    sql.push_str("ORDER BY 1;");
    let r = run(st, &sql)?;
    print_result(st, &r, "List of publications")
}

pub fn describe_publications(st: &mut PsqlState, pattern: Option<&str>) -> Result<(), ()> {
    let ver = server_version(st);
    if ver < 100000 {
        eprintln!(
            "The server (version {}) does not support publications.",
            format_pg_version(st)
        );
        return Ok(());
    }
    let has_truncate = ver >= 110000;
    let has_gencols = ver >= 180000;
    let has_viaroot = ver >= 130000;
    let mut sql = String::from(
        "SELECT oid, pubname,\n  pg_catalog.pg_get_userbyid(pubowner) AS owner,\n  puballtables, pubinsert, pubupdate, pubdelete",
    );
    if has_truncate {
        sql.push_str(", pubtruncate");
    } else {
        sql.push_str(", false AS pubtruncate");
    }
    if has_gencols {
        sql.push_str(", (CASE pubgencols\n    WHEN 'n' THEN 'none'\n    WHEN 's' THEN 'stored'\n   END) AS \"Generated columns\"\n");
    } else {
        sql.push_str(", 'none' AS pubgencols");
    }
    if has_viaroot {
        sql.push_str(", pubviaroot");
    } else {
        sql.push_str(", false AS pubviaroot");
    }
    sql.push_str("\nFROM pg_catalog.pg_publication\n");
    validate_sql_name_pattern(
        st, &mut sql, pattern, false, false, None, "pubname", None, None, 1,
    )?;
    sql.push_str("ORDER BY 2;");
    let r = run(st, &sql)?;
    if r.rows.is_empty() {
        if !st.quiet {
            if let Some(p) = pattern {
                eprintln!("Did not find any publication named \"{p}\".");
            } else {
                eprintln!("Did not find any publications.");
            }
        }
        return Err(());
    }
    for i in 0..r.rows.len() {
        let pubid = cell(&r, i, 0);
        let pubname = cell(&r, i, 1);
        let puballtables = cell(&r, i, 3) == "t";
        let mut headers = vec![
            "Owner".to_string(),
            "All tables".to_string(),
            "Inserts".to_string(),
            "Updates".to_string(),
            "Deletes".to_string(),
        ];
        if has_truncate {
            headers.push("Truncates".to_string());
        }
        if has_gencols {
            headers.push("Generated columns".to_string());
        }
        if has_viaroot {
            headers.push("Via root".to_string());
        }
        let mut row = vec![
            Some(cell(&r, i, 2)),
            Some(cell(&r, i, 3)),
            Some(cell(&r, i, 4)),
            Some(cell(&r, i, 5)),
            Some(cell(&r, i, 6)),
        ];
        if has_truncate {
            row.push(Some(cell(&r, i, 7)));
        }
        if has_gencols {
            row.push(Some(cell(&r, i, 8)));
        }
        if has_viaroot {
            row.push(Some(cell(&r, i, 9)));
        }
        let mut footers: Vec<String> = Vec::new();
        if !puballtables {
            let mut q = String::from("SELECT n.nspname, c.relname");
            if ver >= 150000 {
                q.push_str(", pg_get_expr(pr.prqual, c.oid), (CASE WHEN pr.prattrs IS NOT NULL THEN\n     pg_catalog.array_to_string(      ARRAY(SELECT attname\n              FROM\n                pg_catalog.generate_series(0, pg_catalog.array_upper(pr.prattrs::pg_catalog.int2[], 1)) s,\n                pg_catalog.pg_attribute\n        WHERE attrelid = c.oid AND attnum = prattrs[s]), ', ')\n       ELSE NULL END)");
            } else {
                q.push_str(", NULL, NULL");
            }
            q.push_str(&format!("\nFROM pg_catalog.pg_class c,\n     pg_catalog.pg_namespace n,\n     pg_catalog.pg_publication_rel pr\nWHERE c.relnamespace = n.oid\n  AND c.oid = pr.prrelid\n  AND pr.prpubid = '{pubid}'\nORDER BY 1,2"));
            let trows = run(st, &q)?;
            if !trows.rows.is_empty() {
                footers.push("Tables:".to_string());
                for k in 0..trows.rows.len() {
                    let nsp = cell(&trows, k, 0);
                    let rel = cell(&trows, k, 1);
                    let mut line = format!("    \"{nsp}.{rel}\"");
                    if let Some(attrs) = cell_opt(&trows, k, 3) {
                        line.push_str(&format!(" ({attrs})"));
                    }
                    if let Some(qual) = cell_opt(&trows, k, 2) {
                        line.push_str(&format!(" WHERE {qual}"));
                    }
                    footers.push(line);
                }
            }
            if ver >= 150000 {
                let sq = format!(
                    "SELECT n.nspname\nFROM pg_catalog.pg_namespace n\n     JOIN pg_catalog.pg_publication_namespace pn ON n.oid = pn.pnnspid\nWHERE pn.pnpubid = '{pubid}'\nORDER BY 1"
                );
                let srows = run(st, &sq)?;
                if !srows.rows.is_empty() {
                    footers.push("Tables from schemas:".to_string());
                    for k in 0..srows.rows.len() {
                        footers.push(format!("    \"{}\"", cell(&srows, k, 0)));
                    }
                }
            }
        }
        let t = Table {
            title: Some(format!("Publication {pubname}")),
            headers,
            aligns: vec!['l'; row.len()],
            cells: vec![row],
            footers: if footers.is_empty() {
                None
            } else {
                Some(footers)
            },
        };
        print_result_mut(st, t, st.popt.clone())?;
    }
    Ok(())
}

pub fn describe_subscriptions(
    st: &mut PsqlState,
    pattern: Option<&str>,
    verbose: bool,
) -> Result<(), ()> {
    let ver = server_version(st);
    if ver < 100000 {
        eprintln!(
            "The server (version {}) does not support subscriptions.",
            format_pg_version(st)
        );
        return Ok(());
    }
    let mut sql = String::from(
        "SELECT subname AS \"Name\"\n,  pg_catalog.pg_get_userbyid(subowner) AS \"Owner\"\n,  subenabled AS \"Enabled\"\n,  subpublications AS \"Publication\"\n",
    );
    if verbose {
        if ver >= 140000 {
            sql.push_str(", subbinary AS \"Binary\"\n");
            if ver >= 160000 {
                sql.push_str(", (CASE substream\n    WHEN 'f' THEN 'off'\n    WHEN 't' THEN 'on'\n    WHEN 'p' THEN 'parallel'\n   END) AS \"Streaming\"\n");
            } else {
                sql.push_str(", substream AS \"Streaming\"\n");
            }
        }
        if ver >= 150000 {
            sql.push_str(", subtwophasestate AS \"Two-phase commit\"\n, subdisableonerr AS \"Disable on error\"\n");
        }
        if ver >= 160000 {
            sql.push_str(", suborigin AS \"Origin\"\n, subpasswordrequired AS \"Password required\"\n, subrunasowner AS \"Run as owner?\"\n");
        }
        if ver >= 170000 {
            sql.push_str(", subfailover AS \"Failover\"\n");
        }
        sql.push_str(
            ",  subsynccommit AS \"Synchronous commit\"\n,  subconninfo AS \"Conninfo\"\n",
        );
        if ver >= 150000 {
            sql.push_str(", subskiplsn AS \"Skip LSN\"\n");
        }
    }
    sql.push_str(
        "FROM pg_catalog.pg_subscription\nWHERE subdbid = (SELECT oid\n                 FROM pg_catalog.pg_database\n                 WHERE datname = pg_catalog.current_database())",
    );
    validate_sql_name_pattern(
        st, &mut sql, pattern, true, false, None, "subname", None, None, 1,
    )?;
    sql.push_str("ORDER BY 1;");
    let r = run(st, &sql)?;
    print_result(st, &r, "List of subscriptions")
}

// ------------------------------------------------------------- \dF family
pub fn list_ts_parsers(st: &mut PsqlState, pattern: Option<&str>, verbose: bool) -> Result<(), ()> {
    if verbose {
        return unsupported_backslash("dFp+");
    }
    let mut sql = String::from(
        "SELECT\n  n.nspname as \"Schema\",\n  p.prsname as \"Name\",\n  pg_catalog.obj_description(p.oid, 'pg_ts_parser') as \"Description\"\nFROM pg_catalog.pg_ts_parser p\nLEFT JOIN pg_catalog.pg_namespace n ON n.oid = p.prsnamespace\n",
    );
    validate_sql_name_pattern(
        st,
        &mut sql,
        pattern,
        false,
        false,
        Some("n.nspname"),
        "p.prsname",
        None,
        Some("pg_catalog.pg_ts_parser_is_visible(p.oid)"),
        3,
    )?;
    sql.push_str("ORDER BY 1, 2;");
    let r = run(st, &sql)?;
    print_result(st, &r, "List of text search parsers")
}

pub fn list_ts_dictionaries(
    st: &mut PsqlState,
    pattern: Option<&str>,
    verbose: bool,
) -> Result<(), ()> {
    let mut sql = String::from("SELECT\n  n.nspname as \"Schema\",\n  d.dictname as \"Name\",\n");
    if verbose {
        sql.push_str(
            "  ( SELECT COALESCE(nt.nspname, '(null)')::pg_catalog.text || '.' || t.tmplname FROM\n    pg_catalog.pg_ts_template t\n    LEFT JOIN pg_catalog.pg_namespace nt ON nt.oid = t.tmplnamespace\n    WHERE d.dicttemplate = t.oid ) AS  \"Template\",\n  d.dictinitoption as \"Init options\",\n",
        );
    }
    sql.push_str(
        "  pg_catalog.obj_description(d.oid, 'pg_ts_dict') as \"Description\"\nFROM pg_catalog.pg_ts_dict d\nLEFT JOIN pg_catalog.pg_namespace n ON n.oid = d.dictnamespace\n",
    );
    validate_sql_name_pattern(
        st,
        &mut sql,
        pattern,
        false,
        false,
        Some("n.nspname"),
        "d.dictname",
        None,
        Some("pg_catalog.pg_ts_dict_is_visible(d.oid)"),
        3,
    )?;
    sql.push_str("ORDER BY 1, 2;");
    let r = run(st, &sql)?;
    print_result(st, &r, "List of text search dictionaries")
}

pub fn list_ts_templates(
    st: &mut PsqlState,
    pattern: Option<&str>,
    verbose: bool,
) -> Result<(), ()> {
    let mut sql = String::from("SELECT\n");
    if verbose {
        sql.push_str(
            "  n.nspname AS \"Schema\",\n  t.tmplname AS \"Name\",\n  t.tmplinit::pg_catalog.regproc AS \"Init\",\n  t.tmpllexize::pg_catalog.regproc AS \"Lexize\",\n  pg_catalog.obj_description(t.oid, 'pg_ts_template') AS \"Description\"\n",
        );
    } else {
        sql.push_str(
            "  n.nspname AS \"Schema\",\n  t.tmplname AS \"Name\",\n  pg_catalog.obj_description(t.oid, 'pg_ts_template') AS \"Description\"\n",
        );
    }
    sql.push_str(
        "FROM pg_catalog.pg_ts_template t\nLEFT JOIN pg_catalog.pg_namespace n ON n.oid = t.tmplnamespace\n",
    );
    validate_sql_name_pattern(
        st,
        &mut sql,
        pattern,
        false,
        false,
        Some("n.nspname"),
        "t.tmplname",
        None,
        Some("pg_catalog.pg_ts_template_is_visible(t.oid)"),
        3,
    )?;
    sql.push_str("ORDER BY 1, 2;");
    let r = run(st, &sql)?;
    print_result(st, &r, "List of text search templates")
}

pub fn list_ts_configs(st: &mut PsqlState, pattern: Option<&str>, verbose: bool) -> Result<(), ()> {
    if verbose {
        return unsupported_backslash("dF+");
    }
    let mut sql = String::from(
        "SELECT\n   n.nspname as \"Schema\",\n   c.cfgname as \"Name\",\n   pg_catalog.obj_description(c.oid, 'pg_ts_config') as \"Description\"\nFROM pg_catalog.pg_ts_config c\nLEFT JOIN pg_catalog.pg_namespace n ON n.oid = c.cfgnamespace\n",
    );
    validate_sql_name_pattern(
        st,
        &mut sql,
        pattern,
        false,
        false,
        Some("n.nspname"),
        "c.cfgname",
        None,
        Some("pg_catalog.pg_ts_config_is_visible(c.oid)"),
        3,
    )?;
    sql.push_str("ORDER BY 1, 2;");
    let r = run(st, &sql)?;
    print_result(st, &r, "List of text search configurations")
}

// ------------------------------------------------------------- \de family
pub fn list_foreign_data_wrappers(
    st: &mut PsqlState,
    pattern: Option<&str>,
    verbose: bool,
) -> Result<(), ()> {
    let mut sql = String::from(
        "SELECT fdw.fdwname AS \"Name\",\n  pg_catalog.pg_get_userbyid(fdw.fdwowner) AS \"Owner\",\n  fdw.fdwhandler::pg_catalog.regproc AS \"Handler\",\n  fdw.fdwvalidator::pg_catalog.regproc AS \"Validator\"",
    );
    if verbose {
        sql.push_str(",\n  ");
        sql.push_str(&acl_column("fdwacl"));
        sql.push_str(",\n CASE WHEN fdwoptions IS NULL THEN '' ELSE   '(' || pg_catalog.array_to_string(ARRAY(SELECT   pg_catalog.quote_ident(option_name) ||  ' ' ||   pg_catalog.quote_literal(option_value)  FROM   pg_catalog.pg_options_to_table(fdwoptions)),  ', ') || ')'   END AS \"FDW options\",\n  d.description AS \"Description\" ");
    }
    sql.push_str("\nFROM pg_catalog.pg_foreign_data_wrapper fdw\n");
    if verbose {
        sql.push_str(
            "LEFT JOIN pg_catalog.pg_description d\n       ON d.classoid = fdw.tableoid AND d.objoid = fdw.oid AND d.objsubid = 0\n",
        );
    }
    validate_sql_name_pattern(
        st, &mut sql, pattern, false, false, None, "fdwname", None, None, 1,
    )?;
    sql.push_str("ORDER BY 1;");
    let r = run(st, &sql)?;
    print_result(st, &r, "List of foreign-data wrappers")
}

pub fn list_foreign_servers(
    st: &mut PsqlState,
    pattern: Option<&str>,
    verbose: bool,
) -> Result<(), ()> {
    let mut sql = String::from(
        "SELECT s.srvname AS \"Name\",\n  pg_catalog.pg_get_userbyid(s.srvowner) AS \"Owner\",\n  f.fdwname AS \"Foreign-data wrapper\"",
    );
    if verbose {
        sql.push_str(",\n  ");
        sql.push_str(&acl_column("s.srvacl"));
        sql.push_str(",\n  s.srvtype AS \"Type\",\n  s.srvversion AS \"Version\",\n  CASE WHEN srvoptions IS NULL THEN '' ELSE   '(' || pg_catalog.array_to_string(ARRAY(SELECT   pg_catalog.quote_ident(option_name) ||  ' ' ||   pg_catalog.quote_literal(option_value)  FROM   pg_catalog.pg_options_to_table(srvoptions)),  ', ') || ')'   END AS \"FDW options\",\n  d.description AS \"Description\"");
    }
    sql.push_str(
        "\nFROM pg_catalog.pg_foreign_server s\n     JOIN pg_catalog.pg_foreign_data_wrapper f ON f.oid=s.srvfdw\n",
    );
    if verbose {
        sql.push_str(
            "LEFT JOIN pg_catalog.pg_description d\n       ON d.classoid = s.tableoid AND d.objoid = s.oid AND d.objsubid = 0\n",
        );
    }
    validate_sql_name_pattern(
        st,
        &mut sql,
        pattern,
        false,
        false,
        None,
        "s.srvname",
        None,
        None,
        1,
    )?;
    sql.push_str("ORDER BY 1;");
    let r = run(st, &sql)?;
    print_result(st, &r, "List of foreign servers")
}

pub fn list_user_mappings(
    st: &mut PsqlState,
    pattern: Option<&str>,
    verbose: bool,
) -> Result<(), ()> {
    let mut sql = String::from("SELECT um.srvname AS \"Server\",\n  um.usename AS \"User name\"");
    if verbose {
        sql.push_str(",\n CASE WHEN umoptions IS NULL THEN '' ELSE   '(' || pg_catalog.array_to_string(ARRAY(SELECT   pg_catalog.quote_ident(option_name) ||  ' ' ||   pg_catalog.quote_literal(option_value)  FROM   pg_catalog.pg_options_to_table(umoptions)),  ', ') || ')'   END AS \"FDW options\"");
    }
    sql.push_str("\nFROM pg_catalog.pg_user_mappings um\n");
    validate_sql_name_pattern(
        st,
        &mut sql,
        pattern,
        false,
        false,
        None,
        "um.srvname",
        Some("um.usename"),
        None,
        1,
    )?;
    sql.push_str("ORDER BY 1, 2;");
    let r = run(st, &sql)?;
    print_result(st, &r, "List of user mappings")
}

pub fn list_foreign_tables(
    st: &mut PsqlState,
    pattern: Option<&str>,
    verbose: bool,
) -> Result<(), ()> {
    let mut sql = String::from(
        "SELECT n.nspname AS \"Schema\",\n  c.relname AS \"Table\",\n  s.srvname AS \"Server\"",
    );
    if verbose {
        sql.push_str(",\n CASE WHEN ftoptions IS NULL THEN '' ELSE   '(' || pg_catalog.array_to_string(ARRAY(SELECT   pg_catalog.quote_ident(option_name) ||  ' ' ||   pg_catalog.quote_literal(option_value)  FROM   pg_catalog.pg_options_to_table(ftoptions)),  ', ') || ')'   END AS \"FDW options\",\n  d.description AS \"Description\"");
    }
    sql.push_str(
        "\nFROM pg_catalog.pg_foreign_table ft\n  INNER JOIN pg_catalog.pg_class c ON c.oid = ft.ftrelid\n  INNER JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace\n  INNER JOIN pg_catalog.pg_foreign_server s ON s.oid = ft.ftserver\n",
    );
    if verbose {
        sql.push_str(
            "   LEFT JOIN pg_catalog.pg_description d\n          ON d.classoid = c.tableoid AND d.objoid = c.oid AND d.objsubid = 0\n",
        );
    }
    validate_sql_name_pattern(
        st,
        &mut sql,
        pattern,
        false,
        false,
        Some("n.nspname"),
        "c.relname",
        None,
        Some("pg_catalog.pg_table_is_visible(c.oid)"),
        3,
    )?;
    sql.push_str("ORDER BY 1, 2;");
    let r = run(st, &sql)?;
    print_result(st, &r, "List of foreign tables")
}

// ------------------------------------------------------------- \dX \drds \drg \dP
pub fn list_extended_stats(st: &mut PsqlState, pattern: Option<&str>) -> Result<(), ()> {
    let ver = server_version(st);
    if ver < 100000 {
        eprintln!(
            "The server (version {}) does not support extended statistics.",
            format_pg_version(st)
        );
        return Ok(());
    }
    let mut sql = String::from(
        "SELECT \nes.stxnamespace::pg_catalog.regnamespace::pg_catalog.text AS \"Schema\", \nes.stxname AS \"Name\", \n",
    );
    if ver >= 140000 {
        sql.push_str(
            "pg_catalog.format('%s FROM %s', \n  pg_catalog.pg_get_statisticsobjdef_columns(es.oid), \n  es.stxrelid::pg_catalog.regclass) AS \"Definition\"",
        );
    } else {
        sql.push_str(
            "pg_catalog.format('%s FROM %s', \n  (SELECT pg_catalog.string_agg(pg_catalog.quote_ident(a.attname),', ') \n   FROM pg_catalog.unnest(es.stxkeys) s(attnum) \n   JOIN pg_catalog.pg_attribute a \n   ON (es.stxrelid = a.attrelid \n   AND a.attnum = s.attnum \n   AND NOT a.attisdropped)), \nes.stxrelid::pg_catalog.regclass) AS \"Definition\"",
        );
    }
    sql.push_str(
        ",\nCASE WHEN 'd' = any(es.stxkind) THEN 'defined' \nEND AS \"Ndistinct\", \nCASE WHEN 'f' = any(es.stxkind) THEN 'defined' \nEND AS \"Dependencies\"",
    );
    if ver >= 120000 {
        sql.push_str(",\nCASE WHEN 'm' = any(es.stxkind) THEN 'defined' \nEND AS \"MCV\" ");
    }
    sql.push_str(" \nFROM pg_catalog.pg_statistic_ext es \n");
    validate_sql_name_pattern(
        st,
        &mut sql,
        pattern,
        false,
        false,
        Some("es.stxnamespace::pg_catalog.regnamespace::pg_catalog.text"),
        "es.stxname",
        None,
        Some("pg_catalog.pg_statistics_obj_is_visible(es.oid)"),
        3,
    )?;
    sql.push_str("ORDER BY 1, 2;");
    let r = run(st, &sql)?;
    print_result(st, &r, "List of extended statistics")
}

pub fn list_db_role_settings(
    st: &mut PsqlState,
    pattern: Option<&str>,
    pattern2: Option<&str>,
) -> Result<(), ()> {
    let mut sql = String::from(
        "SELECT rolname AS \"Role\", datname AS \"Database\",\npg_catalog.array_to_string(setconfig, E'\\n') AS \"Settings\"\nFROM pg_catalog.pg_db_role_setting s\nLEFT JOIN pg_catalog.pg_database d ON d.oid = setdatabase\nLEFT JOIN pg_catalog.pg_roles r ON r.oid = setrole\n",
    );
    let p1 = validate_sql_name_pattern(
        st,
        &mut sql,
        pattern,
        false,
        false,
        None,
        "r.rolname",
        None,
        None,
        1,
    )?;
    let havewhere = p1.added;
    validate_sql_name_pattern(
        st,
        &mut sql,
        pattern2,
        havewhere,
        false,
        None,
        "d.datname",
        None,
        None,
        1,
    )?;
    sql.push_str("ORDER BY 1, 2;");
    let r = run(st, &sql)?;
    if r.rows.is_empty() && !st.quiet {
        if pattern.is_some() && pattern2.is_some() {
            eprintln!(
                "Did not find any settings for role \"{}\" and database \"{}\".",
                pattern.unwrap_or(""),
                pattern2.unwrap_or("")
            );
        } else if let Some(p) = pattern {
            eprintln!("Did not find any settings for role \"{p}\".");
        } else {
            eprintln!("Did not find any settings.");
        }
        Ok(())
    } else {
        print_result(st, &r, "List of settings")
    }
}

pub fn describe_role_grants(
    st: &mut PsqlState,
    pattern: Option<&str>,
    show_system: bool,
) -> Result<(), ()> {
    let ver = server_version(st);
    let mut sql = String::from(
        "SELECT m.rolname AS \"Role name\", r.rolname AS \"Member of\",\n  pg_catalog.concat_ws(', ',\n",
    );
    if ver >= 160000 {
        sql.push_str(
            "    CASE WHEN pam.admin_option THEN 'ADMIN' END,\n    CASE WHEN pam.inherit_option THEN 'INHERIT' END,\n    CASE WHEN pam.set_option THEN 'SET' END\n",
        );
    } else {
        sql.push_str(
            "    CASE WHEN pam.admin_option THEN 'ADMIN' END,\n    CASE WHEN m.rolinherit THEN 'INHERIT' END,\n    'SET'\n",
        );
    }
    sql.push_str(
        "  ) AS \"Options\",\n  g.rolname AS \"Grantor\"\nFROM pg_catalog.pg_roles m\n     JOIN pg_catalog.pg_auth_members pam ON (pam.member = m.oid)\n     LEFT JOIN pg_catalog.pg_roles r ON (pam.roleid = r.oid)\n     LEFT JOIN pg_catalog.pg_roles g ON (pam.grantor = g.oid)\n",
    );
    let have_where = !show_system && pattern.is_none();
    if have_where {
        sql.push_str("WHERE m.rolname !~ '^pg_'\n");
    }
    validate_sql_name_pattern(
        st,
        &mut sql,
        pattern,
        have_where,
        false,
        None,
        "m.rolname",
        None,
        None,
        1,
    )?;
    sql.push_str("ORDER BY 1, 2, 4;\n");
    let r = run(st, &sql)?;
    print_result(st, &r, "List of role grants")
}

pub fn list_partitioned_tables(
    st: &mut PsqlState,
    reltypes: &str,
    pattern: Option<&str>,
    verbose: bool,
) -> Result<(), ()> {
    if server_version(st) < 100000 {
        eprintln!(
            "The server (version {}) does not support declarative table partitioning.",
            format_pg_version(st)
        );
        return Ok(());
    }
    let mut show_tables = reltypes.contains('t');
    let mut show_indexes = reltypes.contains('i');
    let show_nested = reltypes.contains('n');
    if !show_tables && !show_indexes {
        show_tables = true;
        show_indexes = true;
    }
    let (tabletitle, mixed_output) = if show_indexes && !show_tables {
        ("List of partitioned indexes", false)
    } else if show_tables && !show_indexes {
        ("List of partitioned tables", false)
    } else {
        ("List of partitioned relations", true)
    };
    let mut sql = String::from(
        "SELECT n.nspname as \"Schema\",\n  c.relname as \"Name\",\n  pg_catalog.pg_get_userbyid(c.relowner) as \"Owner\"",
    );
    if mixed_output {
        sql.push_str(",\n  CASE c.relkind WHEN 'p' THEN 'partitioned table' WHEN 'I' THEN 'partitioned index' END as \"Type\"");
    }
    if show_nested || pattern.is_some() {
        sql.push_str(",\n  inh.inhparent::pg_catalog.regclass as \"Parent name\"");
    }
    if show_indexes {
        sql.push_str(",\n c2.oid::pg_catalog.regclass as \"Table\"");
    }
    if verbose {
        sql.push_str(",\n  am.amname as \"Access method\"");
        if show_nested {
            sql.push_str(",\n  s.dps as \"Leaf partition size\"");
            sql.push_str(",\n  s.tps as \"Total size\"");
        } else {
            sql.push_str(",\n  s.tps as \"Total size\"");
        }
        sql.push_str(",\n  pg_catalog.obj_description(c.oid, 'pg_class') as \"Description\"");
    }
    sql.push_str(
        "\nFROM pg_catalog.pg_class c\n     LEFT JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace",
    );
    if show_indexes {
        sql.push_str(
            "\n     LEFT JOIN pg_catalog.pg_index i ON i.indexrelid = c.oid\n     LEFT JOIN pg_catalog.pg_class c2 ON i.indrelid = c2.oid",
        );
    }
    if show_nested || pattern.is_some() {
        sql.push_str("\n     LEFT JOIN pg_catalog.pg_inherits inh ON c.oid = inh.inhrelid");
    }
    if verbose {
        sql.push_str("\n     LEFT JOIN pg_catalog.pg_am am ON c.relam = am.oid");
        if server_version(st) >= 120000 {
            sql.push_str(",\n     LATERAL (SELECT pg_catalog.pg_size_pretty(sum(\n                 CASE WHEN ppt.isleaf AND ppt.level = 1\n                      THEN pg_catalog.pg_table_size(ppt.relid) ELSE 0 END)) AS dps,\n                     pg_catalog.pg_size_pretty(sum(pg_catalog.pg_table_size(ppt.relid))) AS tps\n              FROM pg_catalog.pg_partition_tree(c.oid) ppt) s");
        } else {
            sql.push_str(",\n     LATERAL (WITH RECURSIVE d\n                AS (SELECT inhrelid AS oid, 1 AS level\n                      FROM pg_catalog.pg_inherits\n                     WHERE inhparent = c.oid\n                    UNION ALL\n                    SELECT inhrelid, level + 1\n                      FROM pg_catalog.pg_inherits i\n                           JOIN d ON i.inhparent = d.oid)\n                SELECT pg_catalog.pg_size_pretty(sum(pg_catalog.pg_table_size(d.oid))) AS tps,\n                       pg_catalog.pg_size_pretty(sum(\n             CASE WHEN d.level = 1 THEN pg_catalog.pg_table_size(d.oid) ELSE 0 END)) AS dps\n               FROM d) s");
        }
    }
    sql.push_str("\nWHERE c.relkind IN (");
    if show_tables {
        sql.push_str("'p',");
    }
    if show_indexes {
        sql.push_str("'I',");
    }
    sql.push_str("'')\n");
    if !show_nested && pattern.is_none() {
        sql.push_str(" AND NOT c.relispartition\n");
    }
    if pattern.is_none() {
        sql.push_str(
            "      AND n.nspname <> 'pg_catalog'\n      AND n.nspname !~ '^pg_toast'\n      AND n.nspname <> 'information_schema'\n",
        );
    }
    validate_sql_name_pattern(
        st,
        &mut sql,
        pattern,
        true,
        false,
        Some("n.nspname"),
        "c.relname",
        None,
        Some("pg_catalog.pg_table_is_visible(c.oid)"),
        3,
    )?;
    sql.push_str(&format!(
        "ORDER BY \"Schema\", {}\"Name\";",
        if mixed_output { "\"Type\" DESC, " } else { "" }
    ));
    // C emits Parent name in ORDER BY when showNested||pattern.
    if show_nested || pattern.is_some() {
        let pos = sql.rfind("\"Name\";").unwrap_or(sql.len());
        let _ = pos;
        // Replace tail with C's exact order by.
        let tail = format!(
            "ORDER BY \"Schema\", {}\"Parent name\" NULLS FIRST, \"Name\";",
            if mixed_output { "\"Type\" DESC, " } else { "" }
        );
        if let Some(i) = sql.rfind("ORDER BY \"Schema\", ") {
            sql.truncate(i);
            sql.push_str(&tail);
        }
    }
    let r = run(st, &sql)?;
    print_result(st, &r, tabletitle)
}

pub fn unsupported_backslash(cmd: &str) -> Result<(), ()> {
    eprintln!("\\{cmd}: not supported by this psql port yet");
    Err(())
}

// --------------------------------------------------------- \d relation details
pub fn describe_table_details(
    st: &mut PsqlState,
    pattern: Option<&str>,
    plus: bool,
    show_system: bool,
) -> Result<(), ()> {
    let mut sql = String::from(
        "SELECT c.oid,\n  n.nspname,\n  c.relname\nFROM pg_catalog.pg_class c\n     LEFT JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace\n",
    );
    let have_where = !show_system && pattern.is_none();
    if have_where {
        sql.push_str(
            "WHERE n.nspname <> 'pg_catalog'\n      AND n.nspname <> 'information_schema'\n",
        );
    }
    validate_sql_name_pattern(
        st,
        &mut sql,
        pattern,
        have_where,
        false,
        Some("n.nspname"),
        "c.relname",
        None,
        Some("pg_catalog.pg_table_is_visible(c.oid)"),
        3,
    )?;
    sql.push_str("ORDER BY 2, 3;");
    let r = run(st, &sql)?;
    if r.rows.is_empty() {
        if !st.quiet {
            if let Some(pat) = pattern {
                eprintln!("Did not find any relation named \"{pat}\".");
            } else {
                eprintln!("Did not find any relations.");
            }
        }
        return Err(());
    }
    for i in 0..r.rows.len() {
        let oid = cell(&r, i, 0);
        let nsp = cell(&r, i, 1);
        let name = cell(&r, i, 2);
        describe_one(st, &oid, &nsp, &name, plus)?;
    }
    Ok(())
}

fn is_null(r: &QueryResult, i: usize, j: usize) -> bool {
    r.rows
        .get(i)
        .and_then(|row| row.get(j))
        .map(|v| v.is_none())
        .unwrap_or(true)
}

fn after_pattern<'a>(s: &'a str, pat: &str) -> &'a str {
    match s.find(pat) {
        Some(i) => &s[i + pat.len()..],
        None => s,
    }
}

fn add_tablespace_footer(
    st: &mut PsqlState,
    footers: &mut Vec<String>,
    relkind: &str,
    tablespace: u32,
    newline: bool,
) -> Result<(), ()> {
    if matches!(relkind, "r" | "m" | "i" | "p" | "I" | "t") && tablespace != 0 {
        let sql =
            format!("SELECT spcname FROM pg_catalog.pg_tablespace\nWHERE oid = '{tablespace}';");
        let r = run(st, &sql)?;
        if !r.rows.is_empty() {
            let spc = cell(&r, 0, 0);
            if newline {
                footers.push(format!("Tablespace: \"{spc}\""));
            } else if let Some(last) = footers.last_mut() {
                last.push_str(&format!(", tablespace \"{spc}\""));
            }
        }
    }
    Ok(())
}

fn hide_compression(st: &PsqlState) -> bool {
    st.vars
        .get("HIDE_TOAST_COMPRESSION")
        .and_then(|v| crate::commands::parse_bool_value(v))
        .unwrap_or(false)
}

fn describe_one(
    st: &mut PsqlState,
    oid: &str,
    schemaname: &str,
    relationname: &str,
    verbose: bool,
) -> Result<(), ()> {
    let ver = server_version(st);
    let hide_am = hide_tableam(st);
    let hide_comp = hide_compression(st);
    let mut sql = String::new();
    let reloptions_expr = if verbose {
        "pg_catalog.array_to_string(c.reloptions || array(select 'toast.' || x from pg_catalog.unnest(tc.reloptions) x), ', ')\n"
    } else {
        "''"
    };
    if ver >= 120000 {
        sql.push_str(&format!(
            "SELECT c.relchecks, c.relkind, c.relhasindex, c.relhasrules, c.relhastriggers, c.relrowsecurity, c.relforcerowsecurity, false AS relhasoids, c.relispartition, {reloptions_expr}, c.reltablespace, CASE WHEN c.reloftype = 0 THEN '' ELSE c.reloftype::pg_catalog.regtype::pg_catalog.text END, c.relpersistence, c.relreplident, am.amname\nFROM pg_catalog.pg_class c\n LEFT JOIN pg_catalog.pg_class tc ON (c.reltoastrelid = tc.oid)\nLEFT JOIN pg_catalog.pg_am am ON (c.relam = am.oid)\nWHERE c.oid = '{oid}';"
        ));
    } else {
        // Pre-12 servers (kept for completeness; PG18 walks the branch above).
        sql.push_str(&format!(
            "SELECT c.relchecks, c.relkind, c.relhasindex, c.relhasrules, c.relhastriggers, c.relrowsecurity, c.relforcerowsecurity, c.relhasoids, c.relispartition, {reloptions_expr}, c.reltablespace, CASE WHEN c.reloftype = 0 THEN '' ELSE c.reloftype::pg_catalog.regtype::pg_catalog.text END, c.relpersistence, c.relreplident\nFROM pg_catalog.pg_class c\n LEFT JOIN pg_catalog.pg_class tc ON (c.reltoastrelid = tc.oid)\nWHERE c.oid = '{oid}';"
        ));
    }
    let info = run(st, &sql)?;
    if info.rows.is_empty() {
        if !st.quiet {
            eprintln!("Did not find any relation with OID {oid}.");
        }
        return Err(());
    }
    let checks: i32 = cell(&info, 0, 0).parse().unwrap_or(0);
    let relkind = cell(&info, 0, 1);
    let hasindex = cell(&info, 0, 2) == "t";
    let hasrules = cell(&info, 0, 3) == "t";
    let hastriggers = cell(&info, 0, 4) == "t";
    let rowsecurity = cell(&info, 0, 5) == "t";
    let forcerowsecurity = cell(&info, 0, 6) == "t";
    let hasoids = cell(&info, 0, 7) == "t";
    let ispartition = cell(&info, 0, 8) == "t";
    let reloptions = cell(&info, 0, 9);
    let tablespace: u32 = cell(&info, 0, 10).parse().unwrap_or(0);
    let reloftype = cell(&info, 0, 11);
    let relpersistence = cell(&info, 0, 12);
    let relreplident = cell(&info, 0, 13);
    let relam = if ver >= 120000 {
        if is_null(&info, 0, 14) {
            None
        } else {
            Some(cell(&info, 0, 14))
        }
    } else {
        None
    };

    if relkind == "S" {
        return describe_sequence(st, oid, schemaname, relationname, &relpersistence);
    }

    let show_column_details = matches!(relkind.as_str(), "r" | "v" | "m" | "f" | "c" | "p");
    let mut csql = String::from("SELECT a.attname");
    let mut next_col = 0usize;
    let attname_col = next_col;
    next_col += 1;
    csql.push_str(",\n  pg_catalog.format_type(a.atttypid, a.atttypmod)");
    let atttype_col = next_col;
    next_col += 1;
    let mut attdef_col: Option<usize> = None;
    let mut attnotnull_col: Option<usize> = None;
    let mut attcoll_col: Option<usize> = None;
    let mut attidentity_col: Option<usize> = None;
    let mut attgenerated_col: Option<usize> = None;
    if show_column_details {
        csql.push_str(
            ",\n  (SELECT pg_catalog.pg_get_expr(d.adbin, d.adrelid, true)\n   FROM pg_catalog.pg_attrdef d\n   WHERE d.adrelid = a.attrelid AND d.adnum = a.attnum AND a.atthasdef),\n  a.attnotnull,\n  (SELECT c.collname FROM pg_catalog.pg_collation c, pg_catalog.pg_type t\n   WHERE c.oid = a.attcollation AND t.oid = a.atttypid AND a.attcollation <> t.typcollation) AS attcollation",
        );
        attdef_col = Some(next_col);
        next_col += 1;
        attnotnull_col = Some(next_col);
        next_col += 1;
        attcoll_col = Some(next_col);
        next_col += 1;
        if ver >= 100000 {
            csql.push_str(",\n  a.attidentity");
        } else {
            csql.push_str(",\n  ''::pg_catalog.char AS attidentity");
        }
        attidentity_col = Some(next_col);
        next_col += 1;
        if ver >= 120000 {
            csql.push_str(",\n  a.attgenerated");
        } else {
            csql.push_str(",\n  ''::pg_catalog.char AS attgenerated");
        }
        attgenerated_col = Some(next_col);
        next_col += 1;
    }
    let mut isindexkey_col: Option<usize> = None;
    let mut indexdef_col: Option<usize> = None;
    if relkind == "i" || relkind == "I" {
        if ver >= 110000 {
            csql.push_str(&format!(
                ",\n  CASE WHEN a.attnum <= (SELECT i.indnkeyatts FROM pg_catalog.pg_index i WHERE i.indexrelid = '{oid}') THEN 'yes' ELSE 'no' END AS is_key"
            ));
            isindexkey_col = Some(next_col);
            next_col += 1;
        }
        csql.push_str(",\n  pg_catalog.pg_get_indexdef(a.attrelid, a.attnum, TRUE) AS indexdef");
        indexdef_col = Some(next_col);
        next_col += 1;
    }
    let mut fdwopts_col: Option<usize> = None;
    if relkind == "f" {
        csql.push_str(",\n  CASE WHEN attfdwoptions IS NULL THEN '' ELSE   '(' || pg_catalog.array_to_string(ARRAY(SELECT pg_catalog.quote_ident(option_name) || ' ' || pg_catalog.quote_literal(option_value)  FROM   pg_catalog.pg_options_to_table(attfdwoptions)), ', ') || ')' END AS attfdwoptions");
        fdwopts_col = Some(next_col);
        next_col += 1;
    }
    let mut attstorage_col: Option<usize> = None;
    let mut attcompression_col: Option<usize> = None;
    let mut attstattarget_col: Option<usize> = None;
    let mut attdescr_col: Option<usize> = None;
    if verbose {
        csql.push_str(",\n  a.attstorage");
        attstorage_col = Some(next_col);
        next_col += 1;
        if ver >= 140000 && !hide_comp && matches!(relkind.as_str(), "r" | "p" | "m") {
            csql.push_str(",\n  a.attcompression AS attcompression");
            attcompression_col = Some(next_col);
            next_col += 1;
        }
        if matches!(relkind.as_str(), "r" | "i" | "I" | "m" | "f" | "p") {
            csql.push_str(",\n  CASE WHEN a.attstattarget=-1 THEN NULL ELSE a.attstattarget END AS attstattarget");
            attstattarget_col = Some(next_col);
            next_col += 1;
        }
        if matches!(relkind.as_str(), "r" | "v" | "m" | "f" | "c" | "p") {
            csql.push_str(",\n  pg_catalog.col_description(a.attrelid, a.attnum)");
            attdescr_col = Some(next_col);
        }
    }
    csql.push_str("\nFROM pg_catalog.pg_attribute a");
    csql.push_str(&format!(
        "\nWHERE a.attrelid = '{oid}' AND a.attnum > 0 AND NOT a.attisdropped"
    ));
    csql.push_str("\nORDER BY a.attnum;");
    let cols = run(st, &csql)?;

    let title = match relkind.as_str() {
        "r" => {
            if relpersistence == "u" {
                format!("Unlogged table \"{schemaname}.{relationname}\"")
            } else {
                format!("Table \"{schemaname}.{relationname}\"")
            }
        }
        "v" => format!("View \"{schemaname}.{relationname}\""),
        "m" => format!("Materialized view \"{schemaname}.{relationname}\""),
        "i" => {
            if relpersistence == "u" {
                format!("Unlogged index \"{schemaname}.{relationname}\"")
            } else {
                format!("Index \"{schemaname}.{relationname}\"")
            }
        }
        "I" => {
            if relpersistence == "u" {
                format!("Unlogged partitioned index \"{schemaname}.{relationname}\"")
            } else {
                format!("Partitioned index \"{schemaname}.{relationname}\"")
            }
        }
        "t" => format!("TOAST table \"{schemaname}.{relationname}\""),
        "c" => format!("Composite type \"{schemaname}.{relationname}\""),
        "f" => format!("Foreign table \"{schemaname}.{relationname}\""),
        "p" => {
            if relpersistence == "u" {
                format!("Unlogged partitioned table \"{schemaname}.{relationname}\"")
            } else {
                format!("Partitioned table \"{schemaname}.{relationname}\"")
            }
        }
        other => format!("?{other}? \"{schemaname}.{relationname}\""),
    };

    let mut headers: Vec<String> = vec!["Column".into(), "Type".into()];
    if show_column_details {
        headers.push("Collation".into());
        headers.push("Nullable".into());
        headers.push("Default".into());
    }
    if isindexkey_col.is_some() {
        headers.push("Key?".into());
    }
    if indexdef_col.is_some() {
        headers.push("Definition".into());
    }
    if fdwopts_col.is_some() {
        headers.push("FDW options".into());
    }
    if attstorage_col.is_some() {
        headers.push("Storage".into());
    }
    if attcompression_col.is_some() {
        headers.push("Compression".into());
    }
    if attstattarget_col.is_some() {
        headers.push("Stats target".into());
    }
    if attdescr_col.is_some() {
        headers.push("Description".into());
    }

    let mut cells: Vec<Vec<Option<String>>> = Vec::new();
    for i in 0..cols.rows.len() {
        let mut row: Vec<Option<String>> = Vec::new();
        row.push(Some(cell(&cols, i, attname_col)));
        row.push(Some(cell(&cols, i, atttype_col)));
        if show_column_details {
            row.push(Some(cell(&cols, i, attcoll_col.unwrap_or(0))));
            row.push(Some(
                if cell(&cols, i, attnotnull_col.unwrap_or(0)) == "t" {
                    "not null".to_string()
                } else {
                    String::new()
                },
            ));
            let identity = cell(&cols, i, attidentity_col.unwrap_or(0));
            let generated = cell(&cols, i, attgenerated_col.unwrap_or(0));
            let attrdef = cell(&cols, i, attdef_col.unwrap_or(0));
            let default_str = if identity.starts_with('a') {
                "generated always as identity".to_string()
            } else if identity.starts_with('d') {
                "generated by default as identity".to_string()
            } else if generated.starts_with('s') {
                format!("generated always as ({attrdef}) stored")
            } else if generated.starts_with('v') {
                format!("generated always as ({attrdef})")
            } else {
                attrdef
            };
            row.push(Some(default_str));
        }
        if let Some(c) = isindexkey_col {
            row.push(Some(cell(&cols, i, c)));
        }
        if let Some(c) = indexdef_col {
            row.push(Some(cell(&cols, i, c)));
        }
        if let Some(c) = fdwopts_col {
            row.push(Some(cell(&cols, i, c)));
        }
        if let Some(c) = attstorage_col {
            let storage = cell(&cols, i, c);
            let v = match storage.as_bytes().first() {
                Some(b'p') => "plain",
                Some(b'm') => "main",
                Some(b'x') => "extended",
                Some(b'e') => "external",
                _ => "???",
            };
            row.push(Some(v.to_string()));
        }
        if let Some(c) = attcompression_col {
            let compression = cell(&cols, i, c);
            let v = match compression.as_bytes().first() {
                Some(b'p') => "pglz",
                Some(b'l') => "lz4",
                None => "",
                _ => "???",
            };
            row.push(Some(v.to_string()));
        }
        if let Some(c) = attstattarget_col {
            row.push(Some(cell(&cols, i, c)));
        }
        if let Some(c) = attdescr_col {
            row.push(Some(cell(&cols, i, c)));
        }
        cells.push(row);
    }

    let mut footers: Vec<String> = Vec::new();

    if ispartition {
        let partconstraint = if verbose {
            ",\n  pg_catalog.pg_get_partition_constraintdef(c.oid)"
        } else {
            ""
        };
        let q = format!(
            "SELECT inhparent::pg_catalog.regclass,\n  pg_catalog.pg_get_expr(c.relpartbound, c.oid),\n  inhdetachpending{partconstraint}\nFROM pg_catalog.pg_class c JOIN pg_catalog.pg_inherits i ON c.oid = inhrelid\nWHERE c.oid = '{oid}';"
        );
        let r = run(st, &q)?;
        if !r.rows.is_empty() {
            let parent_name = cell(&r, 0, 0);
            let partdef = cell(&r, 0, 1);
            let detached = cell(&r, 0, 2);
            footers.push(format!(
                "Partition of: {parent_name} {partdef}{}",
                if detached == "t" {
                    " DETACH PENDING"
                } else {
                    ""
                }
            ));
            if verbose {
                let pcd = if is_null(&r, 0, 3) {
                    String::new()
                } else {
                    cell(&r, 0, 3)
                };
                if pcd.is_empty() {
                    footers.push("No partition constraint".to_string());
                } else {
                    footers.push(format!("Partition constraint: {pcd}"));
                }
            }
        }
    }

    if relkind == "p" {
        let q = format!("SELECT pg_catalog.pg_get_partkeydef('{oid}'::pg_catalog.oid);");
        let r = run(st, &q)?;
        if r.rows.len() == 1 {
            footers.push(format!("Partition key: {}", cell(&r, 0, 0)));
        }
    }

    if relkind == "t" {
        let q = format!(
            "SELECT n.nspname, c.relname\nFROM pg_catalog.pg_class c JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace\nWHERE reltoastrelid = '{oid}';"
        );
        let r = run(st, &q)?;
        if r.rows.len() == 1 {
            footers.push(format!(
                "Owning table: \"{}.{}\"",
                cell(&r, 0, 0),
                cell(&r, 0, 1)
            ));
        }
    }

    if relkind == "i" || relkind == "I" {
        let q = format!(
            "SELECT i.indisunique, i.indisprimary, i.indisclustered, i.indisvalid,\n  (NOT i.indimmediate) AND EXISTS (SELECT 1 FROM pg_catalog.pg_constraint WHERE conrelid = i.indrelid AND conindid = i.indexrelid AND contype IN ('p','u','x') AND condeferrable) AS condeferrable,\n  (NOT i.indimmediate) AND EXISTS (SELECT 1 FROM pg_catalog.pg_constraint WHERE conrelid = i.indrelid AND conindid = i.indexrelid AND contype IN ('p','u','x') AND condeferred) AS condeferred,\ni.indisreplident,\ni.indnullsnotdistinct,\n  a.amname, c2.relname, pg_catalog.pg_get_expr(i.indpred, i.indrelid, true)\nFROM pg_catalog.pg_index i, pg_catalog.pg_class c, pg_catalog.pg_class c2, pg_catalog.pg_am a\nWHERE i.indexrelid = c.oid AND c.oid = '{oid}' AND c.relam = a.oid\nAND i.indrelid = c2.oid;"
        );
        let r = run(st, &q)?;
        if r.rows.len() != 1 {
            return Err(());
        }
        let indisunique = cell(&r, 0, 0);
        let indisprimary = cell(&r, 0, 1);
        let indisclustered = cell(&r, 0, 2);
        let indisvalid = cell(&r, 0, 3);
        let deferrable = cell(&r, 0, 4);
        let deferred = cell(&r, 0, 5);
        let indisreplident = cell(&r, 0, 6);
        let indnullsnotdistinct = cell(&r, 0, 7);
        let indamname = cell(&r, 0, 8);
        let indtable = cell(&r, 0, 9);
        let indpred = cell(&r, 0, 10);
        let mut line = if indisprimary == "t" {
            "primary key, ".to_string()
        } else if indisunique == "t" {
            let mut s = "unique".to_string();
            if indnullsnotdistinct == "t" {
                s.push_str(" nulls not distinct");
            }
            s.push_str(", ");
            s
        } else {
            String::new()
        };
        line.push_str(&format!("{indamname}, "));
        line.push_str(&format!("for table \"{schemaname}.{indtable}\""));
        if !indpred.is_empty() {
            line.push_str(&format!(", predicate ({indpred})"));
        }
        if indisclustered == "t" {
            line.push_str(", clustered");
        }
        if indisvalid != "t" {
            line.push_str(", invalid");
        }
        if deferrable == "t" {
            line.push_str(", deferrable");
        }
        if deferred == "t" {
            line.push_str(", initially deferred");
        }
        if indisreplident == "t" {
            line.push_str(", replica identity");
        }
        footers.push(line);
        if relkind == "i" {
            add_tablespace_footer(st, &mut footers, &relkind, tablespace, true)?;
        }
    } else if matches!(relkind.as_str(), "r" | "m" | "f" | "p" | "I" | "t") {
        if hasindex {
            let q = format!(
                "SELECT c2.relname, i.indisprimary, i.indisunique, i.indisclustered, i.indisvalid, pg_catalog.pg_get_indexdef(i.indexrelid, 0, true),\n  pg_catalog.pg_get_constraintdef(con.oid, true), contype, condeferrable, condeferred, i.indisreplident, c2.reltablespace, con.conperiod\nFROM pg_catalog.pg_class c, pg_catalog.pg_class c2, pg_catalog.pg_index i\n  LEFT JOIN pg_catalog.pg_constraint con ON (conrelid = i.indrelid AND conindid = i.indexrelid AND contype IN ('p','u','x'))\nWHERE c.oid = '{oid}' AND c.oid = i.indrelid AND i.indexrelid = c2.oid\nORDER BY i.indisprimary DESC, c2.relname;"
            );
            let r = run(st, &q)?;
            if !r.rows.is_empty() {
                footers.push("Indexes:".to_string());
                for i in 0..r.rows.len() {
                    let mut line = format!("    \"{}\"", cell(&r, i, 0));
                    if cell(&r, i, 7) == "x" || cell(&r, i, 12) == "t" {
                        line.push_str(&format!(" {}", cell(&r, i, 6)));
                    } else {
                        if cell(&r, i, 1) == "t" {
                            line.push_str(" PRIMARY KEY,");
                        } else if cell(&r, i, 2) == "t" {
                            if cell(&r, i, 7) == "u" {
                                line.push_str(" UNIQUE CONSTRAINT,");
                            } else {
                                line.push_str(" UNIQUE,");
                            }
                        }
                        let indexdef = cell(&r, i, 5);
                        let tail = after_pattern(&indexdef, " USING ");
                        line.push(' ');
                        line.push_str(tail);
                        if cell(&r, i, 8) == "t" {
                            line.push_str(" DEFERRABLE");
                        }
                        if cell(&r, i, 9) == "t" {
                            line.push_str(" INITIALLY DEFERRED");
                        }
                    }
                    if cell(&r, i, 3) == "t" {
                        line.push_str(" CLUSTER");
                    }
                    if cell(&r, i, 4) != "t" {
                        line.push_str(" INVALID");
                    }
                    if cell(&r, i, 10) == "t" {
                        line.push_str(" REPLICA IDENTITY");
                    }
                    footers.push(line);
                    let ts: u32 = cell(&r, i, 11).parse().unwrap_or(0);
                    add_tablespace_footer(st, &mut footers, "i", ts, false)?;
                }
            }
        }
        if checks != 0 {
            let q = format!(
                "SELECT r.conname, pg_catalog.pg_get_constraintdef(r.oid, true)\nFROM pg_catalog.pg_constraint r\nWHERE r.conrelid = '{oid}' AND r.contype = 'c'\nORDER BY 1;"
            );
            let r = run(st, &q)?;
            if !r.rows.is_empty() {
                footers.push("Check constraints:".to_string());
                for i in 0..r.rows.len() {
                    footers.push(format!("    \"{}\" {}", cell(&r, i, 0), cell(&r, i, 1)));
                }
            }
        }
        let q = if ver >= 120000 && (ispartition || relkind == "p") {
            format!(
                "SELECT conrelid = '{oid}'::pg_catalog.regclass AS sametable,\n       conname,\n       pg_catalog.pg_get_constraintdef(oid, true) AS condef,\n       conrelid::pg_catalog.regclass AS ontable\n  FROM pg_catalog.pg_constraint,\n       pg_catalog.pg_partition_ancestors('{oid}')\n WHERE conrelid = relid AND contype = 'f' AND conparentid = 0\nORDER BY sametable DESC, conname;"
            )
        } else {
            format!(
                "SELECT true as sametable, conname,\n  pg_catalog.pg_get_constraintdef(r.oid, true) as condef,\n  conrelid::pg_catalog.regclass AS ontable\nFROM pg_catalog.pg_constraint r\nWHERE r.conrelid = '{oid}' AND r.contype = 'f'\n     AND conparentid = 0\nORDER BY conname"
            )
        };
        let r = run(st, &q)?;
        if !r.rows.is_empty() {
            footers.push("Foreign-key constraints:".to_string());
            for i in 0..r.rows.len() {
                if cell(&r, i, 0) == "f" {
                    footers.push(format!(
                        "    TABLE \"{}\" CONSTRAINT \"{}\" {}",
                        cell(&r, i, 3),
                        cell(&r, i, 1),
                        cell(&r, i, 2)
                    ));
                } else {
                    footers.push(format!("    \"{}\" {}", cell(&r, i, 1), cell(&r, i, 2)));
                }
            }
        }
        let q = if ver >= 120000 {
            format!(
                "SELECT conname, conrelid::pg_catalog.regclass AS ontable,\n       pg_catalog.pg_get_constraintdef(oid, true) AS condef\n  FROM pg_catalog.pg_constraint c\n WHERE confrelid IN (SELECT pg_catalog.pg_partition_ancestors('{oid}')\n                     UNION ALL VALUES ('{oid}'::pg_catalog.regclass))\n       AND contype = 'f' AND conparentid = 0\nORDER BY conname;"
            )
        } else {
            format!(
                "SELECT conname, conrelid::pg_catalog.regclass AS ontable,\n       pg_catalog.pg_get_constraintdef(oid, true) AS condef\n  FROM pg_catalog.pg_constraint\n WHERE confrelid = {oid} AND contype = 'f'\nORDER BY conname;"
            )
        };
        let r = run(st, &q)?;
        if !r.rows.is_empty() {
            footers.push("Referenced by:".to_string());
            for i in 0..r.rows.len() {
                footers.push(format!(
                    "    TABLE \"{}\" CONSTRAINT \"{}\" {}",
                    cell(&r, i, 1),
                    cell(&r, i, 0),
                    cell(&r, i, 2)
                ));
            }
        }
        if ver >= 90500 {
            let q = format!(
                "SELECT pol.polname, pol.polpermissive,\n  CASE WHEN pol.polroles = '{{0}}' THEN NULL ELSE pg_catalog.array_to_string(array(select rolname from pg_catalog.pg_roles where oid = any (pol.polroles) order by 1),',') END,\n  pg_catalog.pg_get_expr(pol.polqual, pol.polrelid),\n  pg_catalog.pg_get_expr(pol.polwithcheck, pol.polrelid),\n  CASE pol.polcmd\n    WHEN 'r' THEN 'SELECT'\n    WHEN 'a' THEN 'INSERT'\n    WHEN 'w' THEN 'UPDATE'\n    WHEN 'd' THEN 'DELETE'\n    END AS cmd\nFROM pg_catalog.pg_policy pol\nWHERE pol.polrelid = '{oid}' ORDER BY 1;"
            );
            let r = run(st, &q)?;
            let tuples = r.rows.len();
            if rowsecurity && !forcerowsecurity && tuples > 0 {
                footers.push("Policies:".to_string());
            }
            if rowsecurity && forcerowsecurity && tuples > 0 {
                footers.push("Policies (forced row security enabled):".to_string());
            }
            if rowsecurity && !forcerowsecurity && tuples == 0 {
                footers.push("Policies (row security enabled): (none)".to_string());
            }
            if rowsecurity && forcerowsecurity && tuples == 0 {
                footers.push("Policies (forced row security enabled): (none)".to_string());
            }
            if !rowsecurity && tuples > 0 {
                footers.push("Policies (row security disabled):".to_string());
            }
            for i in 0..tuples {
                let mut line = format!("    POLICY \"{}\"", cell(&r, i, 0));
                if cell(&r, i, 1) == "f" {
                    line.push_str(" AS RESTRICTIVE");
                }
                if !is_null(&r, i, 5) {
                    line.push_str(&format!(" FOR {}", cell(&r, i, 5)));
                }
                if !is_null(&r, i, 2) {
                    line.push_str(&format!("\n      TO {}", cell(&r, i, 2)));
                }
                if !is_null(&r, i, 3) {
                    line.push_str(&format!("\n      USING ({})", cell(&r, i, 3)));
                }
                if !is_null(&r, i, 4) {
                    line.push_str(&format!("\n      WITH CHECK ({})", cell(&r, i, 4)));
                }
                footers.push(line);
            }
        }
        if ver >= 140000 {
            let q = format!(
                "SELECT oid, stxrelid::pg_catalog.regclass, stxnamespace::pg_catalog.regnamespace::pg_catalog.text AS nsp, stxname,\npg_catalog.pg_get_statisticsobjdef_columns(oid) AS columns,\n  'd' = any(stxkind) AS ndist_enabled,\n  'f' = any(stxkind) AS deps_enabled,\n  'm' = any(stxkind) AS mcv_enabled,\nstxstattarget\nFROM pg_catalog.pg_statistic_ext\nWHERE stxrelid = '{oid}'\nORDER BY nsp, stxname;"
            );
            let r = run(st, &q)?;
            if !r.rows.is_empty() {
                footers.push("Statistics objects:".to_string());
                for i in 0..r.rows.len() {
                    let has_ndistinct = cell(&r, i, 5) == "t";
                    let has_dependencies = cell(&r, i, 6) == "t";
                    let has_mcv = cell(&r, i, 7) == "t";
                    let mut line = format!("    \"{}.{}\"", cell(&r, i, 2), cell(&r, i, 3));
                    let has_all = has_ndistinct && has_dependencies && has_mcv;
                    let has_some = has_ndistinct || has_dependencies || has_mcv;
                    if has_some && !has_all {
                        let mut parts: Vec<&str> = Vec::new();
                        if has_ndistinct {
                            parts.push("ndistinct");
                        }
                        if has_dependencies {
                            parts.push("dependencies");
                        }
                        if has_mcv {
                            parts.push("mcv");
                        }
                        line.push_str(&format!(" ({})", parts.join(", ")));
                    }
                    line.push_str(&format!(" ON {} FROM {}", cell(&r, i, 4), cell(&r, i, 1)));
                    if !is_null(&r, i, 8) && cell(&r, i, 8) != "-1" {
                        line.push_str(&format!("; STATISTICS {}", cell(&r, i, 8)));
                    }
                    footers.push(line);
                }
            }
        }
        if hasrules && relkind != "m" {
            let q = format!(
                "SELECT r.rulename, trim(trailing ';' from pg_catalog.pg_get_ruledef(r.oid, true)), ev_enabled\nFROM pg_catalog.pg_rewrite r\nWHERE r.ev_class = '{oid}' ORDER BY 1;"
            );
            let r = run(st, &q)?;
            if !r.rows.is_empty() {
                for (cat, heading) in [
                    ("O", "Rules:"),
                    ("D", "Disabled rules:"),
                    ("A", "Rules firing always:"),
                    ("R", "Rules firing on replica only:"),
                ] {
                    let mut have_heading = false;
                    for i in 0..r.rows.len() {
                        let ev = cell(&r, i, 2);
                        if !ev.starts_with(cat) {
                            continue;
                        }
                        if !have_heading {
                            footers.push(heading.to_string());
                            have_heading = true;
                        }
                        let ruledef = cell(&r, i, 1);
                        let rest = if ruledef.len() >= 12 && ruledef.is_char_boundary(12) {
                            &ruledef[12..]
                        } else {
                            &ruledef
                        };
                        footers.push(format!("    {rest}"));
                    }
                }
            }
        }
        if ver >= 100000 {
            let q = if ver >= 150000 {
                format!(
                    "SELECT pubname\n     , NULL\n     , NULL\nFROM pg_catalog.pg_publication p\n     JOIN pg_catalog.pg_publication_namespace pn ON p.oid = pn.pnpubid\n     JOIN pg_catalog.pg_class pc ON pc.relnamespace = pn.pnnspid\nWHERE pc.oid ='{oid}' and pg_catalog.pg_relation_is_publishable('{oid}')\nUNION\nSELECT pubname\n     , pg_get_expr(pr.prqual, c.oid)\n     , (CASE WHEN pr.prattrs IS NOT NULL THEN\n         (SELECT string_agg(attname, ', ')\n           FROM pg_catalog.generate_series(0, pg_catalog.array_upper(pr.prattrs::pg_catalog.int2[], 1)) s,\n                pg_catalog.pg_attribute\n          WHERE attrelid = pr.prrelid AND attnum = prattrs[s])\n        ELSE NULL END) FROM pg_catalog.pg_publication p\n     JOIN pg_catalog.pg_publication_rel pr ON p.oid = pr.prpubid\n     JOIN pg_catalog.pg_class c ON c.oid = pr.prrelid\nWHERE pr.prrelid = '{oid}'\nUNION\nSELECT pubname\n     , NULL\n     , NULL\nFROM pg_catalog.pg_publication p\nWHERE p.puballtables AND pg_catalog.pg_relation_is_publishable('{oid}')\nORDER BY 1;"
                )
            } else {
                format!(
                    "SELECT pubname\n     , NULL\n     , NULL\nFROM pg_catalog.pg_publication p\nJOIN pg_catalog.pg_publication_rel pr ON p.oid = pr.prpubid\nWHERE pr.prrelid = '{oid}'\nUNION ALL\nSELECT pubname\n     , NULL\n     , NULL\nFROM pg_catalog.pg_publication p\nWHERE p.puballtables AND pg_catalog.pg_relation_is_publishable('{oid}')\nORDER BY 1;"
                )
            };
            let r = run(st, &q)?;
            if !r.rows.is_empty() {
                footers.push("Publications:".to_string());
                for i in 0..r.rows.len() {
                    let mut line = format!("    \"{}\"", cell(&r, i, 0));
                    if !is_null(&r, i, 2) {
                        line.push_str(&format!(" ({})", cell(&r, i, 2)));
                    }
                    if !is_null(&r, i, 1) {
                        line.push_str(&format!(" WHERE {}", cell(&r, i, 1)));
                    }
                    footers.push(line);
                }
            }
        }
        if verbose {
            let q = format!(
                "SELECT c.conname, a.attname, c.connoinherit,\n  c.conislocal, c.coninhcount <> 0,\n  c.convalidated\nFROM pg_catalog.pg_constraint c JOIN\n  pg_catalog.pg_attribute a ON\n    (a.attrelid = c.conrelid AND a.attnum = c.conkey[1])\nWHERE c.contype = 'n' AND\n  c.conrelid = '{oid}'::pg_catalog.regclass\nORDER BY a.attnum"
            );
            let r = run(st, &q)?;
            if !r.rows.is_empty() {
                footers.push("Not-null constraints:".to_string());
                for i in 0..r.rows.len() {
                    let islocal = cell(&r, i, 3) == "t";
                    let inherited = cell(&r, i, 4) == "t";
                    let validated = cell(&r, i, 5) == "t";
                    let suffix = if cell(&r, i, 2) == "t" {
                        " NO INHERIT".to_string()
                    } else if islocal && inherited {
                        " (local, inherited)".to_string()
                    } else if inherited {
                        " (inherited)".to_string()
                    } else {
                        String::new()
                    };
                    footers.push(format!(
                        "    \"{}\" NOT NULL \"{}\"{}{}",
                        cell(&r, i, 0),
                        cell(&r, i, 1),
                        suffix,
                        if validated { "" } else { " NOT VALID" }
                    ));
                }
            }
        }
    }

    let mut view_def: Option<String> = None;
    if (relkind == "v" || relkind == "m") && verbose {
        let q = format!("SELECT pg_catalog.pg_get_viewdef('{oid}'::pg_catalog.oid, true);");
        let r = run(st, &q)?;
        if !r.rows.is_empty() {
            view_def = Some(cell(&r, 0, 0));
        }
    }
    if let Some(vd) = view_def {
        footers.push("View definition:".to_string());
        footers.push(vd);
        if hasrules {
            let q = format!(
                "SELECT r.rulename, trim(trailing ';' from pg_catalog.pg_get_ruledef(r.oid, true))\nFROM pg_catalog.pg_rewrite r\nWHERE r.ev_class = '{oid}' AND r.rulename != '_RETURN' ORDER BY 1;"
            );
            let r = run(st, &q)?;
            if !r.rows.is_empty() {
                footers.push("Rules:".to_string());
                for i in 0..r.rows.len() {
                    let ruledef = cell(&r, i, 1);
                    let rest = if ruledef.len() >= 12 && ruledef.is_char_boundary(12) {
                        &ruledef[12..]
                    } else {
                        &ruledef
                    };
                    footers.push(format!(" {rest}"));
                }
            }
        }
    }

    if hastriggers {
        let q = format!(
            "SELECT t.tgname, pg_catalog.pg_get_triggerdef(t.oid, true), t.tgenabled, t.tgisinternal,\n  CASE WHEN t.tgparentid != 0 THEN\n    (SELECT u.tgrelid::pg_catalog.regclass\n     FROM pg_catalog.pg_trigger AS u,\n          pg_catalog.pg_partition_ancestors(t.tgrelid) WITH ORDINALITY AS a(relid, depth)\n     WHERE u.tgname = t.tgname AND u.tgrelid = a.relid\n           AND u.tgparentid = 0\n     ORDER BY a.depth LIMIT 1)\n  END AS parent\nFROM pg_catalog.pg_trigger t\nWHERE t.tgrelid = '{oid}' AND (NOT t.tgisinternal OR (t.tgisinternal AND t.tgenabled = 'D'))\nORDER BY 1;"
        );
        let r = run(st, &q)?;
        if !r.rows.is_empty() {
            for (cat, heading) in [
                (0usize, "Triggers:"),
                (1, "Disabled user triggers:"),
                (2, "Disabled internal triggers:"),
                (3, "Triggers firing always:"),
                (4, "Triggers firing on replica only:"),
            ] {
                let mut have_heading = false;
                for i in 0..r.rows.len() {
                    let enabled = cell(&r, i, 2);
                    let internal = cell(&r, i, 3);
                    let is_internal = internal == "t";
                    let list_trigger = match cat {
                        0 => enabled == "O" || enabled == "t",
                        1 => (enabled == "D" || enabled == "f") && !is_internal,
                        2 => (enabled == "D" || enabled == "f") && is_internal,
                        3 => enabled == "A",
                        _ => enabled == "R",
                    };
                    if !list_trigger {
                        continue;
                    }
                    if !have_heading {
                        footers.push(heading.to_string());
                        have_heading = true;
                    }
                    let tgdef = cell(&r, i, 1);
                    let rest = after_pattern(&tgdef, " TRIGGER ");
                    let mut line = format!("    {rest}");
                    if !is_null(&r, i, 4) {
                        line.push_str(&format!(", ON TABLE {}", cell(&r, i, 4)));
                    }
                    footers.push(line);
                }
            }
        }
    }

    if matches!(relkind.as_str(), "r" | "m" | "f" | "p" | "I" | "t") {
        let is_partitioned = relkind == "p" || relkind == "I";
        if relkind == "f" {
            let q = format!(
                "SELECT s.srvname,\n  pg_catalog.array_to_string(ARRAY(\n    SELECT pg_catalog.quote_ident(option_name) || ' ' || pg_catalog.quote_literal(option_value)\n    FROM pg_catalog.pg_options_to_table(ftoptions)),  ', ')\nFROM pg_catalog.pg_foreign_table f,\n     pg_catalog.pg_foreign_server s\nWHERE f.ftrelid = '{oid}' AND s.oid = f.ftserver;"
            );
            let r = run(st, &q)?;
            if r.rows.len() != 1 {
                return Err(());
            }
            footers.push(format!("Server: {}", cell(&r, 0, 0)));
            let ftoptions = cell(&r, 0, 1);
            if !ftoptions.is_empty() {
                footers.push(format!("FDW options: ({ftoptions})"));
            }
        }
        let q = format!(
            "SELECT c.oid::pg_catalog.regclass\nFROM pg_catalog.pg_class c, pg_catalog.pg_inherits i\nWHERE c.oid = i.inhparent AND i.inhrelid = '{oid}'\n  AND c.relkind != 'p' AND c.relkind != 'I'\nORDER BY inhseqno;"
        );
        let r = run(st, &q)?;
        for i in 0..r.rows.len() {
            let val = cell(&r, i, 0);
            let mut line = if i == 0 {
                format!("Inherits: {val}")
            } else {
                format!("{:8}  {val}", "")
            };
            if i + 1 < r.rows.len() {
                line.push(',');
            }
            footers.push(line);
        }
        let q = format!(
            "SELECT c.oid::pg_catalog.regclass, c.relkind, inhdetachpending, pg_catalog.pg_get_expr(c.relpartbound, c.oid)\nFROM pg_catalog.pg_class c, pg_catalog.pg_inherits i\nWHERE c.oid = i.inhrelid AND i.inhparent = '{oid}'\nORDER BY pg_catalog.pg_get_expr(c.relpartbound, c.oid) = 'DEFAULT', c.oid::pg_catalog.regclass::pg_catalog.text;"
        );
        let r = run(st, &q)?;
        let tuples = r.rows.len();
        if is_partitioned && tuples == 0 {
            footers.push("Number of partitions: 0".to_string());
        } else if !verbose {
            if tuples > 0 {
                if is_partitioned {
                    footers.push(format!(
                        "Number of partitions: {tuples} (Use \\d+ to list them.)"
                    ));
                } else {
                    footers.push(format!(
                        "Number of child tables: {tuples} (Use \\d+ to list them.)"
                    ));
                }
            }
        } else {
            let ct = if is_partitioned {
                "Partitions"
            } else {
                "Child tables"
            };
            let ctw = ct.len();
            for i in 0..tuples {
                let child_relkind = cell(&r, i, 1);
                let mut line = if i == 0 {
                    format!("{ct}: {}", cell(&r, i, 0))
                } else {
                    format!("{:width$}  {}", "", cell(&r, i, 0), width = ctw)
                };
                if !is_null(&r, i, 3) {
                    line.push_str(&format!(" {}", cell(&r, i, 3)));
                }
                if child_relkind == "p" || child_relkind == "I" {
                    line.push_str(", PARTITIONED");
                } else if child_relkind == "f" {
                    line.push_str(", FOREIGN");
                }
                if cell(&r, i, 2) == "t" {
                    line.push_str(" (DETACH PENDING)");
                }
                if i + 1 < tuples {
                    line.push(',');
                }
                footers.push(line);
            }
        }
        if !reloftype.is_empty() {
            footers.push(format!("Typed table of type: {reloftype}"));
        }
        if verbose
            && (relkind == "r" || relkind == "m")
            && relreplident != "i"
            && ((schemaname != "pg_catalog" && relreplident != "d")
                || (schemaname == "pg_catalog" && relreplident != "n"))
        {
            let val = if relreplident == "f" {
                "FULL"
            } else if relreplident == "n" {
                "NOTHING"
            } else {
                "???"
            };
            footers.push(format!("Replica Identity: {val}"));
        }
        if verbose && relkind != "m" && hasoids {
            footers.push("Has OIDs: yes".to_string());
        }
        add_tablespace_footer(st, &mut footers, &relkind, tablespace, true)?;
        if verbose {
            if let Some(am) = &relam {
                if !hide_am {
                    footers.push(format!("Access method: {am}"));
                }
            }
        }
    }

    if verbose && !reloptions.is_empty() {
        footers.push(format!("Options: {reloptions}"));
    }

    let mut opt = st.popt.clone();
    opt.expanded = 0;
    opt.default_footer = false;
    let nheaders = headers.len();
    let t = Table {
        title: Some(title),
        headers,
        aligns: vec!['l'; nheaders],
        cells,
        footers: Some(footers),
    };
    print_result_mut(st, t, opt)
}

fn describe_sequence(
    st: &mut PsqlState,
    oid: &str,
    nsp: &str,
    name: &str,
    relpersistence: &str,
) -> Result<(), ()> {
    let r = run(
        st,
        &format!(
            "SELECT pg_catalog.format_type(seqtypid, NULL) AS \"Type\",\n       seqstart AS \"Start\",\n       seqmin AS \"Minimum\",\n       seqmax AS \"Maximum\",\n       seqincrement AS \"Increment\",\n       CASE WHEN seqcycle THEN 'yes' ELSE 'no' END AS \"Cycles?\",\n       seqcache AS \"Cache\"\nFROM pg_catalog.pg_sequence\nWHERE seqrelid = '{oid}';"
        ),
    )?;
    let owned = run(
        st,
        &format!(
            "SELECT pg_catalog.quote_ident(nspname) || '.' ||\n   pg_catalog.quote_ident(relname) || '.' ||\n   pg_catalog.quote_ident(attname),\n   d.deptype\nFROM pg_catalog.pg_class c\nINNER JOIN pg_catalog.pg_depend d ON c.oid=d.refobjid\nINNER JOIN pg_catalog.pg_namespace n ON n.oid=c.relnamespace\nINNER JOIN pg_catalog.pg_attribute a ON (\n a.attrelid=c.oid AND\n a.attnum=d.refobjsubid)\nWHERE d.classid='pg_catalog.pg_class'::pg_catalog.regclass\n AND d.refclassid='pg_catalog.pg_class'::pg_catalog.regclass\n AND d.objid='{oid}'\n AND d.deptype IN ('a', 'i')"
        ),
    )?;
    let mut footers = Vec::new();
    if owned.rows.len() == 1 {
        let val = cell(&owned, 0, 0);
        match cell(&owned, 0, 1).as_str() {
            "a" => footers.push(format!("Owned by: {val}")),
            "i" => footers.push(format!("Sequence for identity column: {val}")),
            _ => {}
        }
    }
    let title = if relpersistence == "u" {
        format!("Unlogged sequence \"{nsp}.{name}\"")
    } else {
        format!("Sequence \"{nsp}.{name}\"")
    };
    let mut t = result_to_table(&r);
    t.title = Some(title);
    t.footers = Some(footers);
    let mut opt = st.popt.clone();
    opt.default_footer = false;
    print_result_mut(st, t, opt)
}

// ------------------------------------------------------------- \conninfo
pub fn conninfo(st: &mut PsqlState) {
    let Some(conn) = st.conn.as_ref() else {
        eprintln!("You are currently not connected to a database.");
        return;
    };
    let p = &st.cparams;
    let mut rows: Vec<(String, String)> = Vec::new();
    rows.push(("Database".into(), p.dbname.clone()));
    rows.push(("Client User".into(), p.user.clone()));
    if p.host.starts_with('/') {
        if !p.hostaddr.is_empty() {
            rows.push(("Host Address".into(), p.hostaddr.clone()));
        } else {
            rows.push(("Socket Directory".into(), p.host.clone()));
        }
    } else {
        rows.push(("Host".into(), p.host.clone()));
        if !p.hostaddr.is_empty() && p.hostaddr != p.host {
            rows.push(("Host Address".into(), p.hostaddr.clone()));
        }
    }
    rows.push(("Server Port".into(), p.port.clone()));
    rows.push(("Options".into(), String::new()));
    rows.push(("Protocol Version".into(), "3.0".into()));
    rows.push((
        "Password Used".into(),
        if conn.used_password { "true" } else { "false" }.into(),
    ));
    rows.push(("GSSAPI Authenticated".into(), "false".into()));
    rows.push(("Backend PID".into(), conn.be_pid.to_string()));
    rows.push((
        "SSL Connection".into(),
        if conn.ssl_in_use() { "true" } else { "false" }.into(),
    ));
    if let Some(info) = conn.ssl_info() {
        rows.push(("SSL Library".into(), info.library.to_string()));
        rows.push(("SSL Protocol".into(), info.protocol));
        rows.push(("SSL Key Bits".into(), info.key_bits));
        rows.push(("SSL Cipher".into(), info.cipher));
        rows.push((
            "SSL Compression".into(),
            if info.compression { "true" } else { "false" }.into(),
        ));
        rows.push((
            "ALPN".into(),
            info.alpn.unwrap_or_else(|| "none".to_string()),
        ));
    }
    rows.push((
        "Superuser".into(),
        conn.parameter_status("is_superuser")
            .unwrap_or("off")
            .to_string(),
    ));
    rows.push((
        "Hot Standby".into(),
        conn.parameter_status("in_hot_standby")
            .unwrap_or("off")
            .to_string(),
    ));
    let t = Table {
        title: Some("Connection Information".into()),
        headers: vec!["Parameter".into(), "Value".into()],
        aligns: vec!['l', 'l'],
        cells: rows
            .into_iter()
            .map(|(a, b)| vec![Some(a), Some(b)])
            .collect(),
        footers: None,
    };
    let _ = print_result_mut(st, t, st.popt.clone());
}

// ------------------------------------------------------------- \d dispatch
pub fn exec_d(st: &mut PsqlState, cmd: &str, opts: &[String]) -> Result<usize, ()> {
    let bytes = cmd.as_bytes();
    let verbose = cmd.contains('+');
    let show_system = cmd.contains('S');
    let save_expanded = st.popt.expanded;
    if cmd.len() > 1 && bytes.get(2..).is_some_and(|b| b.contains(&b'x')) {
        st.popt.expanded = 1;
    }
    let pattern = opts.first().map(|s| s.as_str());
    let mut consumed = 1usize;
    let c1 = if bytes.len() > 1 { bytes[1] } else { 0 };
    let c2 = if bytes.len() > 2 { bytes[2] } else { 0 };
    let res = match c1 {
        0 | b'+' | b'S' => {
            if pattern.is_some() {
                describe_table_details(st, pattern, verbose, show_system)
            } else {
                list_relations(st, "tvmsE", None, verbose, show_system)
            }
        }
        b'A' => match c2 {
            0 | b'+' | b'x' => describe_access_methods(st, pattern, verbose),
            b'c' | b'f' | b'o' | b'p' => unsupported_backslash(cmd),
            _ => invalid_d(st, cmd),
        },
        b'a' => describe_aggregates(st, pattern, verbose, show_system),
        b'b' => describe_tablespaces(st, pattern, verbose),
        b'c' => {
            if cmd.starts_with("dconfig") {
                describe_configuration_parameters(st, pattern, verbose)
            } else {
                list_conversions(st, pattern, verbose, show_system)
            }
        }
        b'C' => list_casts(st, pattern, verbose),
        b'd' => {
            if cmd.starts_with("ddp") {
                list_default_acls(st, pattern)
            } else {
                unsupported_backslash(cmd)
            }
        }
        b'D' => list_domains(st, pattern, verbose, show_system),
        b'f' => {
            if c2 != 0 && !matches!(c2, b'+' | b'S' | b'a' | b'n' | b'p' | b't' | b'w' | b'x') {
                invalid_d(st, cmd)
            } else {
                let args = if pattern.is_some() {
                    consumed = opts.len();
                    &opts[1..]
                } else {
                    &opts[..0]
                };
                let types = if cmd.len() > 2 { &cmd[2..] } else { "" };
                describe_functions(st, types, pattern, args, verbose, show_system)
            }
        }
        b'g' => describe_roles(st, pattern, verbose, show_system),
        b'l' => unsupported_backslash(cmd),
        b'L' => list_languages(st, pattern, verbose, show_system),
        b'n' => list_schemas(st, pattern, verbose, show_system),
        b'o' => {
            let args = if pattern.is_some() {
                consumed = opts.len();
                &opts[1..]
            } else {
                &opts[..0]
            };
            describe_operators(st, pattern, args, verbose, show_system)
        }
        b'O' => list_collations(st, pattern, verbose, show_system),
        b'p' => list_permissions(st, pattern, show_system),
        b'P' => match c2 {
            0 | b'+' | b't' | b'i' | b'n' | b'x' => {
                let types = if cmd.len() > 2 { &cmd[2..] } else { "" };
                list_partitioned_tables(st, types, pattern, verbose)
            }
            _ => invalid_d(st, cmd),
        },
        b'T' => describe_types(st, pattern, verbose, show_system),
        b't' | b'v' | b'm' | b'i' | b's' | b'E' => {
            let kinds = &cmd[1..];
            list_relations(st, kinds, pattern, verbose, show_system)
        }
        b'r' => {
            if cmd.starts_with("drds") {
                if pattern.is_some() {
                    consumed = 2;
                }
                let p2 = if pattern.is_some() {
                    opts.get(1).map(|s| s.as_str())
                } else {
                    None
                };
                list_db_role_settings(st, pattern, p2)
            } else if c2 == b'g' {
                describe_role_grants(st, pattern, show_system)
            } else {
                invalid_d(st, cmd)
            }
        }
        b'R' => match c2 {
            b'p' => {
                if verbose {
                    describe_publications(st, pattern)
                } else {
                    list_publications(st, pattern)
                }
            }
            b's' => describe_subscriptions(st, pattern, verbose),
            _ => invalid_d(st, cmd),
        },
        b'u' => describe_roles(st, pattern, verbose, show_system),
        b'F' => match c2 {
            0 | b'+' | b'x' => list_ts_configs(st, pattern, verbose),
            b'p' => list_ts_parsers(st, pattern, verbose),
            b'd' => list_ts_dictionaries(st, pattern, verbose),
            b't' => list_ts_templates(st, pattern, verbose),
            _ => invalid_d(st, cmd),
        },
        b'e' => match c2 {
            b's' => list_foreign_servers(st, pattern, verbose),
            b'u' => list_user_mappings(st, pattern, verbose),
            b'w' => list_foreign_data_wrappers(st, pattern, verbose),
            b't' => list_foreign_tables(st, pattern, verbose),
            _ => invalid_d(st, cmd),
        },
        b'x' => {
            if verbose {
                list_extension_contents(st, pattern)
            } else {
                list_extensions(st, pattern)
            }
        }
        b'X' => list_extended_stats(st, pattern),
        b'y' => list_event_triggers(st, pattern, verbose),
        _ => invalid_d(st, cmd),
    };
    st.popt.expanded = save_expanded;
    res?;
    Ok(consumed)
}

fn invalid_d(st: &mut PsqlState, cmd: &str) -> Result<(), ()> {
    eprintln!("invalid command \\{cmd}");
    if st.interactive {
        eprintln!("Try \\? for help.");
    }
    Err(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn pattern_to_sql_regex_matches_string_utils() {
        let p = pattern_to_sql_regex("Foo*", false, false);
        assert_eq!(p.name, "^(foo.*)$");
        assert_eq!(p.dotcnt, 0);
        assert!(p.schema.is_none());

        let p = pattern_to_sql_regex("MySchema.My*", true, false);
        assert_eq!(p.schema.as_deref(), Some("^(myschema)$"));
        assert_eq!(p.name, "^(my.*)$");
        assert_eq!(p.dotcnt, 1);
        assert_eq!(p.dbname_literal, "");

        let p = pattern_to_sql_regex("MyDB.MySch.t*", true, false);
        assert_eq!(p.dbname_literal, "mydb");
        assert_eq!(p.schema.as_deref(), Some("^(mysch)$"));
        assert_eq!(p.name, "^(t.*)$");
        assert_eq!(p.dotcnt, 2);

        // Extra dots beyond the buffer count are literal name text but still
        // counted for validateSQLNamePattern's maxparts check.
        let p = pattern_to_sql_regex("a.b.c.d", true, false);
        assert_eq!(p.dbname_literal, "a");
        assert_eq!(p.schema.as_deref(), Some("^(b)$"));
        assert_eq!(p.name, "^(c.d)$");
        assert_eq!(p.dotcnt, 3);
    }

    #[test]
    fn pattern_to_sql_regex_quotes_escapes_and_wildcards() {
        // Quoted letters keep case; quoted dots are escaped.
        let p = pattern_to_sql_regex("\"A.B\"", false, false);
        assert_eq!(p.name, r"^(A\.B)$");
        // Unquoted regex punctuation passes through unless force_escape is set.
        let p = pattern_to_sql_regex("a|b", false, false);
        assert_eq!(p.name, "^(a|b)$");
        let p = pattern_to_sql_regex("a|b", false, true);
        assert_eq!(p.name, r"^(a\|b)$");
        // Dollar is always escaped; [] is always escaped; ? is a wildcard.
        let p = pattern_to_sql_regex("a$b", false, false);
        assert_eq!(p.name, r"^(a\$b)$");
        let p = pattern_to_sql_regex("a[]", false, false);
        assert_eq!(p.name, r"^(a\[])$");
        let p = pattern_to_sql_regex("a?c", false, false);
        assert_eq!(p.name, "^(a.c)$");
        // Doubled quotes inside quotes emit one literal quote.
        let p = pattern_to_sql_regex("\"a\"\"b\"", false, false);
        assert_eq!(p.name, "^(a\"b)$");
        // Literal dbname preserves case and wildcard characters and drops quotes.
        let p = pattern_to_sql_regex("\"My*DB\".public.t", true, false);
        assert_eq!(p.dbname_literal, "My*DB");
        assert_eq!(p.schema.as_deref(), Some("^(public)$"));
        assert_eq!(p.name, "^(t)$");
    }

    #[test]
    fn typename_pattern_mapping_and_acl_column() {
        assert_eq!(map_typename_pattern("int"), "integer");
        assert_eq!(map_typename_pattern("INT"), "integer");
        assert_eq!(map_typename_pattern("Decimal[]"), "numeric[]");
        assert_eq!(
            map_typename_pattern("timestamptz[]"),
            "timestamp with time zone[]"
        );
        assert_eq!(map_typename_pattern("custom"), "custom");
        assert_eq!(
            acl_column("c.relacl"),
            "CASE WHEN pg_catalog.array_length(c.relacl, 1) = 0 THEN '(none)' ELSE pg_catalog.array_to_string(c.relacl, E'\\n') END AS \"Access privileges\""
        );
    }
}
