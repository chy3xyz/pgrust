//! PQconninfoParse's scanner, URI form, service file and defaults ladder
//! (explicit > service file > environment > compiled default), adapted from
//! the pgclient crate so the bundled psql accepts libpq conninfo/URI strings
//! and the same PG* environment variables (sslmode, sslrootcert, ...).
//!
//! The parser and validation error texts mirror fe-connect.c. Connection
//! options that this psql transport does not implement yet (for example
//! .pgpass lookup or GSSAPI) are accepted only where libpq accepts them and
//! are otherwise left unused; TLS transport options are validated and
//! enforced by secure.rs.

pub struct ConnOption {
    pub keyword: &'static str,
    pub envvar: Option<&'static str>,
    pub compiled: Option<&'static str>,
    // libpq dispchar ("*" secure, "D" debug); kept with the table for
    // fidelity/reference even though psql does not map FDW options.
    #[allow(dead_code)]
    pub dispchar: &'static str,
}

macro_rules! conn_options {
    ($(($kw:literal, $env:expr, $def:expr, $disp:literal),)*) => {
        pub const CONNINFO_OPTIONS: &[ConnOption] = &[
            $(ConnOption { keyword: $kw, envvar: $env, compiled: $def, dispchar: $disp },)*
        ];
    };
}

conn_options! {
    ("service", Some("PGSERVICE"), None, ""),
    ("user", Some("PGUSER"), None, ""),
    ("password", Some("PGPASSWORD"), None, "*"),
    ("passfile", Some("PGPASSFILE"), None, ""),
    ("channel_binding", Some("PGCHANNELBINDING"), Some("prefer"), ""),
    ("connect_timeout", Some("PGCONNECT_TIMEOUT"), None, ""),
    ("dbname", Some("PGDATABASE"), None, ""),
    ("host", Some("PGHOST"), None, ""),
    ("hostaddr", Some("PGHOSTADDR"), None, ""),
    ("port", Some("PGPORT"), Some("5432"), ""),
    ("client_encoding", Some("PGCLIENTENCODING"), None, ""),
    ("options", Some("PGOPTIONS"), Some(""), ""),
    ("application_name", Some("PGAPPNAME"), None, ""),
    ("fallback_application_name", None, None, ""),
    ("keepalives", None, None, ""),
    ("keepalives_idle", None, None, ""),
    ("keepalives_interval", None, None, ""),
    ("keepalives_count", None, None, ""),
    ("tcp_user_timeout", None, None, ""),
    ("sslmode", Some("PGSSLMODE"), Some("prefer"), ""),
    ("sslnegotiation", Some("PGSSLNEGOTIATION"), Some("postgres"), ""),
    ("sslcompression", Some("PGSSLCOMPRESSION"), Some("0"), ""),
    ("sslcert", Some("PGSSLCERT"), None, ""),
    ("sslkey", Some("PGSSLKEY"), None, ""),
    ("sslcertmode", Some("PGSSLCERTMODE"), Some("allow"), ""),
    ("sslpassword", None, None, "*"),
    ("sslrootcert", Some("PGSSLROOTCERT"), None, ""),
    ("sslcrl", Some("PGSSLCRL"), None, ""),
    ("sslcrldir", Some("PGSSLCRLDIR"), None, ""),
    ("sslsni", Some("PGSSLSNI"), Some("1"), ""),
    ("requirepeer", Some("PGREQUIREPEER"), None, ""),
    ("require_auth", Some("PGREQUIREAUTH"), None, ""),
    ("min_protocol_version", Some("PGMINPROTOCOLVERSION"), None, ""),
    ("max_protocol_version", Some("PGMAXPROTOCOLVERSION"), None, ""),
    ("ssl_min_protocol_version", Some("PGSSLMINPROTOCOLVERSION"), Some("TLSv1.2"), ""),
    ("ssl_max_protocol_version", Some("PGSSLMAXPROTOCOLVERSION"), None, ""),
    ("gssencmode", Some("PGGSSENCMODE"), Some("disable"), ""),
    ("krbsrvname", Some("PGKRBSRVNAME"), Some("postgres"), ""),
    ("gsslib", Some("PGGSSLIB"), None, ""),
    ("gssdelegation", Some("PGGSSDELEGATION"), Some("0"), ""),
    ("replication", None, None, "D"),
    ("target_session_attrs", Some("PGTARGETSESSIONATTRS"), Some("any"), ""),
    ("load_balance_hosts", Some("PGLOADBALANCEHOSTS"), Some("disable"), ""),
    ("scram_client_key", None, None, "D"),
    ("scram_server_key", None, None, "D"),
    ("oauth_issuer", None, None, ""),
    ("oauth_client_id", None, None, ""),
    ("oauth_client_secret", None, None, "*"),
    ("oauth_scope", None, None, ""),
    ("sslkeylogfile", None, None, "D"),
}

pub fn lookup_option(keyword: &str) -> Option<&'static ConnOption> {
    CONNINFO_OPTIONS.iter().find(|o| o.keyword == keyword)
}

pub fn opt<'a>(opts: &'a [(String, String)], key: &str) -> Option<&'a str> {
    opts.iter().find(|(k, _)| k == key).map(|(_, v)| v.as_str())
}

// fe-connect.c getopt_long blank classification: C-locale isspace.
fn isspace_c_locale(b: u8) -> bool {
    matches!(b, b' ' | b'\t' | b'\n' | b'\x0b' | b'\x0c' | b'\r')
}

fn uri_prefix_length(s: &str) -> usize {
    const URI_DESIGNATOR: &str = "postgresql://";
    const SHORT_URI_DESIGNATOR: &str = "postgres://";
    if s.starts_with(URI_DESIGNATOR) {
        URI_DESIGNATOR.len()
    } else if s.starts_with(SHORT_URI_DESIGNATOR) {
        SHORT_URI_DESIGNATOR.len()
    } else {
        0
    }
}

/// libpq's dbname expansion: a URI designator or a keyword=value string is
/// connection info; anything else is a database name.
pub fn is_conninfo_string(s: &str) -> bool {
    uri_prefix_length(s) != 0 || s.contains('=')
}

fn store(opts: &mut Vec<(String, String)>, key: &str, val: String) {
    opts.retain(|(k, _)| k != key);
    opts.push((key.to_string(), val));
}

fn get_hexdigit(digit: u8) -> Option<u8> {
    match digit {
        b'0'..=b'9' => Some(digit - b'0'),
        b'A'..=b'F' => Some(digit - b'A' + 10),
        b'a'..=b'f' => Some(digit - b'a' + 10),
        _ => None,
    }
}

fn conninfo_uri_decode(s: &str) -> Result<String, String> {
    let b = s.as_bytes();
    let mut q = 0usize;
    while q < b.len() && b[q] == b' ' {
        q += 1;
    }
    let mut out: Vec<u8> = Vec::with_capacity(b.len());
    while q < b.len() && b[q] != b' ' {
        if b[q] != b'%' {
            out.push(b[q]);
            q += 1;
        } else {
            q += 1;
            let d1 = b.get(q).copied().unwrap_or(0);
            q += 1;
            let Some(hi) = get_hexdigit(d1) else {
                return Err(format!("invalid percent-encoded token: \"{s}\""));
            };
            let d2 = b.get(q).copied().unwrap_or(0);
            q += 1;
            let Some(lo) = get_hexdigit(d2) else {
                return Err(format!("invalid percent-encoded token: \"{s}\""));
            };
            let c = (hi << 4) | lo;
            if c == 0 {
                return Err(format!(
                    "forbidden value %00 in percent-encoded value: \"{s}\""
                ));
            }
            out.push(c);
        }
    }
    while q < b.len() && b[q] == b' ' {
        q += 1;
    }
    if q < b.len() {
        return Err(format!(
            "unexpected spaces found in \"{s}\", use percent-encoded spaces (%20) instead"
        ));
    }
    Ok(String::from_utf8_lossy(&out).into_owned())
}

fn store_uri_component(
    opts: &mut Vec<(String, String)>,
    keyword: &str,
    value_encoded: &str,
) -> Result<(), String> {
    let (keyword, value) = if keyword == "requiressl" {
        (
            "sslmode",
            if value_encoded.starts_with('1') {
                "require"
            } else {
                "prefer"
            }
            .to_string(),
        )
    } else {
        (keyword, conninfo_uri_decode(value_encoded)?)
    };
    if lookup_option(keyword).is_none() {
        return Err(format!("invalid connection option \"{keyword}\""));
    }
    store(opts, keyword, value);
    Ok(())
}

fn conninfo_uri_parse_params(params: &str, opts: &mut Vec<(String, String)>) -> Result<(), String> {
    let b = params.as_bytes();
    let mut p = 0usize;
    while p < b.len() {
        let kw_start = p;
        let mut eq: Option<usize> = None;
        let seg_end;
        loop {
            if p >= b.len() || b[p] == b'&' {
                seg_end = p;
                break;
            }
            if b[p] == b'=' {
                match eq {
                    None => eq = Some(p),
                    Some(first) => {
                        return Err(format!(
                            "extra key/value separator \"=\" in URI query parameter: \"{}\"",
                            &params[kw_start..first]
                        ))
                    }
                }
            }
            p += 1;
        }
        let Some(eqpos) = eq else {
            return Err(format!(
                "missing key/value separator \"=\" in URI query parameter: \"{}\"",
                &params[kw_start..seg_end]
            ));
        };
        if p < b.len() {
            p += 1;
        }
        let keyword = conninfo_uri_decode(&params[kw_start..eqpos])?;
        let value = conninfo_uri_decode(&params[eqpos + 1..seg_end])?;
        let (keyword, value) = if keyword == "ssl" && value == "true" {
            ("sslmode".to_string(), "require".to_string())
        } else {
            (keyword, value)
        };
        let (keyword, value) = if keyword == "requiressl" {
            (
                "sslmode".to_string(),
                if value.starts_with('1') {
                    "require"
                } else {
                    "prefer"
                }
                .to_string(),
            )
        } else {
            (keyword, value)
        };
        if lookup_option(&keyword).is_none() {
            return Err(format!("invalid URI query parameter: \"{keyword}\""));
        }
        store(opts, &keyword, value);
    }
    Ok(())
}

fn conninfo_uri_parse(uri: &str) -> Result<Vec<(String, String)>, String> {
    let mut opts: Vec<(String, String)> = Vec::new();
    let b = uri.as_bytes();
    let prefix_len = uri_prefix_length(uri);
    if prefix_len == 0 {
        return Err(format!(
            "invalid URI propagated to internal parser routine: \"{uri}\""
        ));
    }
    let start = prefix_len;
    let mut p = start;

    while p < b.len() && b[p] != b'@' && b[p] != b'/' {
        p += 1;
    }
    if p < b.len() && b[p] == b'@' {
        let at = p;
        let mut e = start;
        while b[e] != b':' && b[e] != b'@' {
            e += 1;
        }
        let user = &uri[start..e];
        if !user.is_empty() {
            store_uri_component(&mut opts, "user", user)?;
        }
        if b[e] == b':' {
            let pw_start = e + 1;
            let password = &uri[pw_start..at];
            if !password.is_empty() {
                store_uri_component(&mut opts, "password", password)?;
            }
        }
        p = at + 1;
    } else {
        p = start;
    }

    let mut hostbuf = String::new();
    let mut portbuf = String::new();
    let mut prevchar: u8;
    loop {
        let host_start;
        let host_end;
        if p < b.len() && b[p] == b'[' {
            p += 1;
            host_start = p;
            while p < b.len() && b[p] != b']' {
                p += 1;
            }
            if p >= b.len() {
                return Err(format!(
                    "end of string reached when looking for matching \"]\" in IPv6 host address in URI: \"{uri}\""
                ));
            }
            if p == host_start {
                return Err(format!(
                    "IPv6 host address may not be empty in URI: \"{uri}\""
                ));
            }
            host_end = p;
            p += 1;
            if p < b.len() && b[p] != b':' && b[p] != b'/' && b[p] != b'?' && b[p] != b',' {
                return Err(format!(
                    "unexpected character \"{}\" at position {} in URI (expected \":\" or \"/\"): \"{uri}\"",
                    b[p] as char,
                    p + 1
                ));
            }
        } else {
            host_start = p;
            while p < b.len() && b[p] != b':' && b[p] != b'/' && b[p] != b'?' && b[p] != b',' {
                p += 1;
            }
            host_end = p;
        }
        prevchar = b.get(p).copied().unwrap_or(0);
        hostbuf.push_str(&uri[host_start..host_end]);

        if prevchar == b':' {
            p += 1;
            let port_start = p;
            while p < b.len() && b[p] != b'/' && b[p] != b'?' && b[p] != b',' {
                p += 1;
            }
            prevchar = b.get(p).copied().unwrap_or(0);
            portbuf.push_str(&uri[port_start..p]);
        }

        if prevchar != b',' {
            break;
        }
        p += 1;
        hostbuf.push(',');
        portbuf.push(',');
    }

    if !hostbuf.is_empty() {
        store_uri_component(&mut opts, "host", &hostbuf)?;
    }
    if !portbuf.is_empty() {
        store_uri_component(&mut opts, "port", &portbuf)?;
    }

    if prevchar != 0 && prevchar != b'?' {
        p += 1;
        let db_start = p;
        while p < b.len() && b[p] != b'?' {
            p += 1;
        }
        prevchar = b.get(p).copied().unwrap_or(0);
        let dbname = &uri[db_start..p];
        if !dbname.is_empty() {
            store_uri_component(&mut opts, "dbname", dbname)?;
        }
    }

    if prevchar != 0 {
        p += 1;
        conninfo_uri_parse_params(&uri[p..], &mut opts)?;
    }
    Ok(opts)
}

/// Parse a conninfo keyword=value string or a postgres:// URI.
pub fn parse_conninfo(s: &str) -> Result<Vec<(String, String)>, String> {
    if uri_prefix_length(s) != 0 {
        return conninfo_uri_parse(s);
    }
    let b = s.as_bytes();
    let mut i = 0;
    let mut opts: Vec<(String, String)> = Vec::new();
    loop {
        while i < b.len() && isspace_c_locale(b[i]) {
            i += 1;
        }
        if i >= b.len() {
            return Ok(opts);
        }
        let kstart = i;
        while i < b.len() && b[i] != b'=' && !isspace_c_locale(b[i]) {
            i += 1;
        }
        let key = s[kstart..i].to_string();
        while i < b.len() && isspace_c_locale(b[i]) {
            i += 1;
        }
        if i >= b.len() || b[i] != b'=' {
            return Err(format!(
                "missing \"=\" after \"{key}\" in connection info string"
            ));
        }
        i += 1;
        while i < b.len() && isspace_c_locale(b[i]) {
            i += 1;
        }
        let mut val = Vec::new();
        if i < b.len() && b[i] == b'\'' {
            i += 1;
            loop {
                if i >= b.len() {
                    return Err("unterminated quoted string in connection info string".into());
                }
                match b[i] {
                    b'\'' => {
                        i += 1;
                        break;
                    }
                    b'\\' if i + 1 < b.len() => {
                        val.push(b[i + 1]);
                        i += 2;
                    }
                    c => {
                        val.push(c);
                        i += 1;
                    }
                }
            }
        } else {
            while i < b.len() && !isspace_c_locale(b[i]) {
                if b[i] == b'\\' {
                    i += 1;
                    if i < b.len() {
                        val.push(b[i]);
                        i += 1;
                    }
                } else {
                    val.push(b[i]);
                    i += 1;
                }
            }
        }
        let val = String::from_utf8_lossy(&val).into_owned();
        let (key, val) = if key == "requiressl" {
            let v = if val.starts_with('1') {
                "require"
            } else {
                "prefer"
            };
            ("sslmode".to_string(), v.to_string())
        } else {
            (key, val)
        };
        if lookup_option(&key).is_none() {
            return Err(format!("invalid connection option \"{key}\""));
        }
        store(&mut opts, &key, val);
    }
}

fn set_default(opts: &mut Vec<(String, String)>, key: &str, val: &str) {
    if opt(opts, key).is_none() {
        opts.push((key.to_string(), val.to_string()));
    }
}

fn add_defaults(opts: &mut Vec<(String, String)>, getenv: &dyn Fn(&str) -> Option<String>) {
    let mut sslmode_default = false;
    for o in CONNINFO_OPTIONS {
        if opt(opts, o.keyword).is_some() {
            continue;
        }
        if let Some(env) = o.envvar {
            if let Some(v) = getenv(env) {
                opts.push((o.keyword.to_string(), v));
                continue;
            }
        }
        if o.keyword == "sslmode" && getenv("PGREQUIRESSL").is_some_and(|v| v.starts_with('1')) {
            opts.push((o.keyword.to_string(), "require".to_string()));
            continue;
        }
        if let Some(def) = o.compiled {
            opts.push((o.keyword.to_string(), def.to_string()));
            sslmode_default |= o.keyword == "sslmode";
            continue;
        }
        if o.keyword == "user" {
            opts.push((o.keyword.to_string(), crate::os_user()));
        }
    }
    if sslmode_default && opt(opts, "sslrootcert") == Some("system") {
        if let Some(m) = opts.iter_mut().find(|(k, _)| k == "sslmode") {
            m.1 = "verify-full".to_string();
        }
    }
}

fn parse_service_file(
    service_file: &str,
    service: &str,
    opts: &mut Vec<(String, String)>,
    group_found: &mut bool,
) -> Result<(), String> {
    *group_found = false;
    let content = match std::fs::read(service_file) {
        Ok(c) => c,
        Err(_) => return Err(format!("service file \"{service_file}\" not found")),
    };
    for (idx, raw) in content.split(|&c| c == b'\n').enumerate() {
        let linenr = idx + 1;
        if raw.len() >= 1022 {
            return Err(format!(
                "line {linenr} too long in service file \"{service_file}\""
            ));
        }
        let line = String::from_utf8_lossy(raw);
        let line = line.trim_matches(|c: char| c.is_ascii() && isspace_c_locale(c as u8));
        if line.is_empty() || line.starts_with('#') {
            continue;
        }
        if let Some(rest) = line.strip_prefix('[') {
            if *group_found {
                return Ok(());
            }
            *group_found = rest.strip_prefix(service).map(|t| t.starts_with(']')) == Some(true);
        } else if *group_found {
            let Some((key, val)) = line.split_once('=') else {
                return Err(format!(
                    "syntax error in service file \"{service_file}\", line {linenr}"
                ));
            };
            if key == "service" {
                return Err(format!(
                    "nested service specifications not supported in service file \"{service_file}\", line {linenr}"
                ));
            }
            if lookup_option(key).is_none() {
                return Err(format!(
                    "syntax error in service file \"{service_file}\", line {linenr}"
                ));
            }
            set_default(opts, key, val);
        }
    }
    Ok(())
}

fn parse_service_info(opts: &mut Vec<(String, String)>) -> Result<(), String> {
    let service = match opt(opts, "service") {
        Some(s) => s.to_string(),
        None => match std::env::var("PGSERVICE") {
            Ok(s) => s,
            _ => return Ok(()),
        },
    };
    let mut group_found = false;
    if let Ok(f) = std::env::var("PGSERVICEFILE") {
        parse_service_file(&f, &service, opts, &mut group_found)?;
        if group_found {
            return Ok(());
        }
    } else if let Some(home) = crate::commands::home_dir() {
        let f = format!("{home}/.pg_service.conf");
        if std::fs::metadata(&f).is_ok() {
            parse_service_file(&f, &service, opts, &mut group_found)?;
            if group_found {
                return Ok(());
            }
        }
    }
    let sysconf = std::env::var("PGSYSCONFDIR").unwrap_or_else(|_| "/etc/postgresql-common".into());
    let f = format!("{sysconf}/pg_service.conf");
    if std::fs::metadata(&f).is_ok() {
        parse_service_file(&f, &service, opts, &mut group_found)?;
    }
    if !group_found {
        return Err(format!("definition of service \"{service}\" not found"));
    }
    Ok(())
}

/// Apply the libpq defaults ladder (service file, environment, compiled
/// defaults) to an option list built from CLI/conninfo input, and default
/// dbname to the user name.
pub fn resolve_options(mut opts: Vec<(String, String)>) -> Result<Vec<(String, String)>, String> {
    for (k, _) in &opts {
        if lookup_option(k).is_none() {
            return Err(format!("invalid connection option \"{k}\""));
        }
    }
    parse_service_info(&mut opts)?;
    add_defaults(&mut opts, &|name| std::env::var(name).ok());
    if opt(&opts, "dbname").is_none() {
        let user = opt(&opts, "user")
            .map(|s| s.to_string())
            .unwrap_or_else(crate::os_user);
        opts.push(("dbname".to_string(), user));
    }
    Ok(opts)
}

// ---------------------------------------------------------- TLS option rules

#[derive(Clone, Copy, PartialEq, Eq, Debug, Default)]
pub(crate) enum ChannelBinding {
    Disable,
    #[default]
    Prefer,
    Require,
}

fn check_sslmode(opts: &[(String, String)]) -> Result<(), String> {
    match opt(opts, "sslmode") {
        None | Some("disable") | Some("allow") | Some("prefer") => Ok(()),
        Some(m @ ("require" | "verify-ca" | "verify-full")) => {
            if cfg!(target_family = "wasm") {
                Err(format!(
                    "sslmode value \"{m}\" invalid when SSL support is not compiled in"
                ))
            } else {
                Ok(())
            }
        }
        Some(other) => Err(format!("invalid sslmode value: \"{other}\"")),
    }
}

fn check_channel_binding(opts: &[(String, String)]) -> Result<ChannelBinding, String> {
    match opt(opts, "channel_binding") {
        None | Some("prefer") => Ok(ChannelBinding::Prefer),
        Some("disable") => Ok(ChannelBinding::Disable),
        Some("require") => Ok(ChannelBinding::Require),
        Some(other) => Err(format!("invalid channel_binding value: \"{other}\"")),
    }
}

fn check_sslrootcert(opts: &[(String, String)]) -> Result<(), String> {
    if opt(opts, "sslrootcert") != Some("system") {
        return Ok(());
    }
    if cfg!(target_family = "wasm") {
        return Err(
            "sslrootcert value \"system\" invalid when SSL support is not compiled in".into(),
        );
    }
    match opt(opts, "sslmode") {
        None | Some("verify-full") => Ok(()),
        Some(m) => Err(format!(
            "weak sslmode \"{m}\" may not be used with sslrootcert=system (use \"verify-full\")"
        )),
    }
}

fn check_sslnegotiation(opts: &[(String, String)]) -> Result<(), String> {
    match opt(opts, "sslnegotiation") {
        None | Some("postgres") => Ok(()),
        Some("direct") => {
            if cfg!(target_family = "wasm") {
                return Err(
                    "sslnegotiation value \"direct\" invalid when SSL support is not compiled in"
                        .into(),
                );
            }
            let m = opt(opts, "sslmode").unwrap_or("prefer");
            if m.starts_with('r') || m.starts_with('v') {
                Ok(())
            } else {
                Err(format!(
                    "weak sslmode \"{m}\" may not be used with sslnegotiation=direct (use \"require\", \"verify-ca\", or \"verify-full\")"
                ))
            }
        }
        Some(other) => Err(format!("invalid sslnegotiation value: \"{other}\"")),
    }
}

fn ssl_protocol_version_ok(v: &str) -> bool {
    v.is_empty()
        || ["TLSv1", "TLSv1.1", "TLSv1.2", "TLSv1.3"]
            .iter()
            .any(|k| k.eq_ignore_ascii_case(v))
}

fn ssl_protocol_range_ok(min: &str, max: &str) -> bool {
    if min.is_empty() || max.is_empty() || min.eq_ignore_ascii_case("TLSv1") {
        return true;
    }
    if max.eq_ignore_ascii_case("TLSv1") {
        return false;
    }
    min.to_ascii_lowercase() <= max.to_ascii_lowercase()
}

fn check_ssl_protocol_versions(opts: &[(String, String)]) -> Result<(), String> {
    let min = opt(opts, "ssl_min_protocol_version").unwrap_or("");
    let max = opt(opts, "ssl_max_protocol_version").unwrap_or("");
    for (name, v) in [
        ("ssl_min_protocol_version", min),
        ("ssl_max_protocol_version", max),
    ] {
        if !ssl_protocol_version_ok(v) {
            return Err(format!("invalid \"{name}\" value: \"{v}\""));
        }
    }
    if !ssl_protocol_range_ok(min, max) {
        return Err("invalid SSL protocol version range".into());
    }
    Ok(())
}

fn check_sslcertmode(opts: &[(String, String)]) -> Result<(), String> {
    match opt(opts, "sslcertmode") {
        None | Some("disable") | Some("allow") => Ok(()),
        Some("require") => {
            if cfg!(target_family = "wasm") {
                Err(
                    "sslcertmode value \"require\" invalid when SSL support is not compiled in"
                        .into(),
                )
            } else {
                Ok(())
            }
        }
        Some(other) => Err(format!("invalid sslcertmode value: \"{other}\"")),
    }
}

fn check_gssencmode(opts: &[(String, String)]) -> Result<(), String> {
    match opt(opts, "gssencmode") {
        None | Some("disable") | Some("prefer") => Ok(()),
        Some("require") => Err(
            "gssencmode value \"require\" invalid when GSSAPI support is not compiled in".into(),
        ),
        Some(other) => Err(format!("invalid gssencmode value: \"{other}\"")),
    }
}

/// Options this psql port parses (so conninfo/URI/env syntax matches libpq)
/// but does not implement are refused when explicitly requested rather than
/// silently ignored, especially security-relevant ones.
fn check_supported_options(opts: &[(String, String)]) -> Result<(), String> {
    for key in ["scram_client_key", "scram_server_key"] {
        if opt(opts, key).is_some_and(|v| !v.is_empty()) {
            return Err(format!(
                "connection option \"{key}\" is not supported by this psql port"
            ));
        }
    }
    if let Some(v) = opt(opts, "target_session_attrs") {
        match v {
            "" | "any" | "read-write" | "read-only" | "primary" | "standby" | "prefer-standby" => {}
            other => return Err(format!("invalid target_session_attrs value: \"{other}\"")),
        }
    }
    if let Some(v) = opt(opts, "load_balance_hosts") {
        match v {
            "disable" | "random" => {}
            other => return Err(format!("invalid load_balance_hosts value: \"{other}\"")),
        }
    }
    if opt(opts, "replication").is_some_and(|v| !v.is_empty()) {
        return Err("replication connections are not supported by this psql port".into());
    }
    Ok(())
}

/// fe-connect.c `pqParseIntParam`: base-10 signed int with optional leading
/// and trailing C-locale whitespace, rejecting overflow/garbage with libpq's
/// message.
pub(crate) fn parse_int_param(value: &str, context: &str) -> Result<i32, String> {
    let err = || format!("invalid integer value \"{value}\" for connection option \"{context}\"");
    let b = value.as_bytes();
    let mut i = 0usize;
    while i < b.len() && isspace_c_locale(b[i]) {
        i += 1;
    }
    let start = i;
    if i < b.len() && (b[i] == b'+' || b[i] == b'-') {
        i += 1;
    }
    let digits = i;
    while i < b.len() && b[i].is_ascii_digit() {
        i += 1;
    }
    if i == digits {
        return Err(err());
    }
    let num: i64 = value[start..i].parse().map_err(|_| err())?;
    while i < b.len() && isspace_c_locale(b[i]) {
        i += 1;
    }
    if i != b.len() {
        return Err(err());
    }
    if num < i32::MIN as i64 || num > i32::MAX as i64 {
        return Err(err());
    }
    Ok(num as i32)
}

/// connectOptions2's transport-security validation in libpq's order.
pub(crate) fn check_transport_options(opts: &[(String, String)]) -> Result<ChannelBinding, String> {
    crate::auth::AuthPolicy::parse(opt(opts, "require_auth"))?;
    let channel_binding = check_channel_binding(opts)?;
    check_sslmode(opts)?;
    check_sslnegotiation(opts)?;
    check_sslrootcert(opts)?;
    check_ssl_protocol_versions(opts)?;
    check_sslcertmode(opts)?;
    check_gssencmode(opts)?;
    check_supported_options(opts)?;
    Ok(channel_binding)
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub(crate) enum Encryption {
    Plain,
    Ssl,
}

/// init_allowed_encryption_methods + select_next_encryption_method
/// (fe-connect.c): SSL and plaintext in sslmode's order; a Unix socket is
/// never encrypted.
pub(crate) fn encryption_methods(opts: &[(String, String)], unix: bool) -> Vec<Encryption> {
    if unix {
        return vec![Encryption::Plain];
    }
    let sslmode = opt(opts, "sslmode").unwrap_or("prefer");
    let ssl = cfg!(not(target_family = "wasm")) && sslmode != "disable";
    let plain = matches!(sslmode, "disable" | "allow" | "prefer");
    let mut methods = Vec::with_capacity(2);
    if sslmode == "allow" && plain {
        methods.push(Encryption::Plain);
    }
    if ssl {
        methods.push(Encryption::Ssl);
    }
    if sslmode != "allow" && plain {
        methods.push(Encryption::Plain);
    }
    methods
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn conninfo_and_uri_forms_parse_ssl_options() {
        let o = parse_conninfo(
            "host=localhost hostaddr=127.0.0.1 port=5433 user=alice dbname=db sslmode=verify-full sslrootcert=/ca.crt sslsni=0",
        )
        .unwrap();
        assert_eq!(opt(&o, "sslmode"), Some("verify-full"));
        assert_eq!(opt(&o, "sslrootcert"), Some("/ca.crt"));
        assert_eq!(opt(&o, "sslsni"), Some("0"));
        let u = parse_conninfo(
            "postgresql://alice:pw@localhost:5433/db?sslmode=verify-full&sslrootcert=%2Fca.crt&sslnegotiation=direct",
        )
        .unwrap();
        assert_eq!(opt(&u, "user"), Some("alice"));
        assert_eq!(opt(&u, "password"), Some("pw"));
        assert_eq!(opt(&u, "host"), Some("localhost"));
        assert_eq!(opt(&u, "port"), Some("5433"));
        assert_eq!(opt(&u, "dbname"), Some("db"));
        assert_eq!(opt(&u, "sslmode"), Some("verify-full"));
        assert_eq!(opt(&u, "sslrootcert"), Some("/ca.crt"));
        assert_eq!(opt(&u, "sslnegotiation"), Some("direct"));

        // load_balance_hosts parses from conninfo, URI query and
        // PGLOADBALANCEHOSTS defaults, and rejects only unknown values.
        let lb = parse_conninfo("host=a,b load_balance_hosts=random").unwrap();
        assert_eq!(opt(&lb, "load_balance_hosts"), Some("random"));
        let lb_uri = parse_conninfo("postgresql://localhost/db?load_balance_hosts=random").unwrap();
        assert_eq!(opt(&lb_uri, "load_balance_hosts"), Some("random"));
        let mut lb_env = vec![("host".to_string(), "a,b".to_string())];
        add_defaults(&mut lb_env, &|name| {
            (name == "PGLOADBALANCEHOSTS").then(|| "random".to_string())
        });
        assert_eq!(opt(&lb_env, "load_balance_hosts"), Some("random"));
        let resolved =
            resolve_options(parse_conninfo("host=a load_balance_hosts=bogus").unwrap()).unwrap();
        assert_eq!(
            check_transport_options(&resolved).unwrap_err(),
            "invalid load_balance_hosts value: \"bogus\""
        );
    }

    #[test]
    fn quoted_values_and_requiressl() {
        let o = parse_conninfo("host=/tmp dbname='my db' requiressl=1").unwrap();
        assert_eq!(opt(&o, "dbname"), Some("my db"));
        assert_eq!(opt(&o, "sslmode"), Some("require"));
        assert_eq!(
            parse_conninfo("host").unwrap_err(),
            "missing \"=\" after \"host\" in connection info string"
        );
        assert_eq!(
            parse_conninfo("sslmode=bogus").unwrap(),
            vec![("sslmode".to_string(), "bogus".to_string())]
        );
        assert_eq!(
            parse_conninfo("bogus=x").unwrap_err(),
            "invalid connection option \"bogus\""
        );
    }

    #[test]
    fn transport_validation_matches_libpq() {
        let o = |k: &str, v: &str| vec![(k.to_string(), v.to_string())];
        let two = |k1: &str, v1: &str, k2: &str, v2: &str| {
            vec![
                (k1.to_string(), v1.to_string()),
                (k2.to_string(), v2.to_string()),
            ]
        };
        assert_eq!(
            check_transport_options(&o("sslnegotiation", "direct")).unwrap_err(),
            "weak sslmode \"prefer\" may not be used with sslnegotiation=direct (use \"require\", \"verify-ca\", or \"verify-full\")"
        );
        assert_eq!(
            check_transport_options(&two("sslrootcert", "system", "sslmode", "require")).unwrap_err(),
            "weak sslmode \"require\" may not be used with sslrootcert=system (use \"verify-full\")"
        );
        assert_eq!(
            check_transport_options(&o("sslmode", "bogus")).unwrap_err(),
            "invalid sslmode value: \"bogus\""
        );
        assert_eq!(
            check_transport_options(&o("gssencmode", "require")).unwrap_err(),
            "gssencmode value \"require\" invalid when GSSAPI support is not compiled in"
        );
        assert_eq!(
            check_transport_options(&o("ssl_min_protocol_version", "TLSv1.3")),
            Ok(ChannelBinding::Prefer)
        );
        assert_eq!(
            check_transport_options(&two(
                "ssl_min_protocol_version",
                "TLSv1.3",
                "ssl_max_protocol_version",
                "TLSv1.2"
            ))
            .unwrap_err(),
            "invalid SSL protocol version range"
        );
        assert_eq!(
            check_transport_options(&two(
                "ssl_min_protocol_version",
                "TLSv1.3",
                "channel_binding",
                "require"
            )),
            Ok(ChannelBinding::Require)
        );
        assert_eq!(
            check_transport_options(&o("require_auth", "scram-sha-256")),
            Ok(ChannelBinding::Prefer)
        );
        assert_eq!(
            check_transport_options(&o("require_auth", "")),
            Ok(ChannelBinding::Prefer)
        );
        assert_eq!(
            check_transport_options(&o("require_auth", "bogus")).unwrap_err(),
            "invalid require_auth value: \"bogus\""
        );
        assert_eq!(
            check_transport_options(&o("require_auth", "password,!md5")).unwrap_err(),
            "negative require_auth method \"!md5\" cannot be mixed with non-negative methods"
        );
        assert_eq!(
            check_transport_options(&o("require_auth", "!password,md5")).unwrap_err(),
            "require_auth method \"md5\" cannot be mixed with negative methods"
        );
        assert_eq!(
            check_transport_options(&o("require_auth", "password,password")).unwrap_err(),
            "require_auth method \"password\" is specified more than once"
        );
        // require_auth is validated before channel_binding (libpq order).
        assert_eq!(
            check_transport_options(&two("require_auth", "bogus", "channel_binding", "bogus"))
                .unwrap_err(),
            "invalid require_auth value: \"bogus\""
        );
        assert_eq!(
            check_transport_options(&o("requirepeer", "postgres")),
            Ok(ChannelBinding::Prefer)
        );
        assert_eq!(
            check_transport_options(&o("requirepeer", "")),
            Ok(ChannelBinding::Prefer)
        );
        assert_eq!(
            check_transport_options(&o("host", "a,b")),
            Ok(ChannelBinding::Prefer)
        );
        assert_eq!(
            check_transport_options(&o("target_session_attrs", "read-write")),
            Ok(ChannelBinding::Prefer)
        );
        assert_eq!(
            check_transport_options(&o("target_session_attrs", "bogus")).unwrap_err(),
            "invalid target_session_attrs value: \"bogus\""
        );
        assert_eq!(
            check_transport_options(&o("load_balance_hosts", "bogus")).unwrap_err(),
            "invalid load_balance_hosts value: \"bogus\""
        );
        assert_eq!(
            check_transport_options(&o("load_balance_hosts", "disable")),
            Ok(ChannelBinding::Prefer)
        );
        assert_eq!(
            check_transport_options(&o("load_balance_hosts", "random")),
            Ok(ChannelBinding::Prefer)
        );
        // Explicit empty value is invalid in libpq (only absent/default or
        // "disable"/"random" are accepted).
        assert_eq!(
            check_transport_options(&o("load_balance_hosts", "")).unwrap_err(),
            "invalid load_balance_hosts value: \"\""
        );
        assert_eq!(parse_int_param(" 42 ", "connect_timeout"), Ok(42));
        assert_eq!(
            parse_int_param("4x", "connect_timeout").unwrap_err(),
            "invalid integer value \"4x\" for connection option \"connect_timeout\""
        );
    }

    #[test]
    fn encryption_order_follows_sslmode() {
        let o = |m: &str| vec![("sslmode".to_string(), m.to_string())];
        assert_eq!(
            encryption_methods(&o("disable"), false),
            vec![Encryption::Plain]
        );
        assert_eq!(
            encryption_methods(&o("allow"), false),
            vec![Encryption::Plain, Encryption::Ssl]
        );
        assert_eq!(
            encryption_methods(&o("prefer"), false),
            vec![Encryption::Ssl, Encryption::Plain]
        );
        for m in ["require", "verify-ca", "verify-full"] {
            assert_eq!(
                encryption_methods(&o(m), false),
                vec![Encryption::Ssl],
                "{m}"
            );
        }
        assert_eq!(
            encryption_methods(&o("require"), true),
            vec![Encryption::Plain]
        );
    }

    #[test]
    fn defaults_ladder_handles_sslrootcert_system() {
        let mut o = parse_conninfo("sslrootcert=system").unwrap();
        add_defaults(&mut o, &|_| None);
        assert_eq!(opt(&o, "sslmode"), Some("verify-full"));
        let mut o = parse_conninfo("sslrootcert=system sslmode=require").unwrap();
        add_defaults(&mut o, &|_| None);
        assert_eq!(opt(&o, "sslmode"), Some("require"));
        assert_eq!(
            check_transport_options(&o).unwrap_err(),
            "weak sslmode \"require\" may not be used with sslrootcert=system (use \"verify-full\")"
        );
        let mut o = parse_conninfo("host=x").unwrap();
        add_defaults(&mut o, &|name| {
            (name == "PGSSLMODE").then(|| "require".to_string())
        });
        assert_eq!(opt(&o, "sslmode"), Some("require"));
    }
}
