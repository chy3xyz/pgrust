//! libpq `.pgpass` / `passfile` lookup (fe-connect.c `passwordFromFile`,
//! `pwdfMatchesString` and `pgpassfileWarning`).
//!
//! Lines are `host:port:database:user:password`; the first four fields may
//! be `*` wildcards and `:` or `\` inside a field are escaped with `\`. The
//! file is ignored (with the same warnings as libpq) when it is not a plain
//! file or, on Unix, is accessible by group/world. Missing files are
//! silently non-fatal. Passwords are never included in diagnostics.

use std::io::Read;

const DEFAULT_HOSTNAME: &str = "localhost";
const DEFAULT_PORT: &str = "5432";

/// Default password file path (`~/.pgpass`, or `%APPDATA%\postgresql\
/// pgpass.conf` on Windows). `None` when no home directory can be found.
pub fn default_path() -> Option<String> {
    #[cfg(windows)]
    {
        if let Ok(appdata) = std::env::var("APPDATA") {
            if !appdata.is_empty() {
                return Some(format!(r"{appdata}\postgresql\pgpass.conf"));
            }
        }
        None
    }
    #[cfg(not(windows))]
    {
        crate::commands::home_dir().map(|h| format!("{h}/.pgpass"))
    }
}

/// Resolve the password file path from the `passfile` option (normally
/// populated from `PGPASSFILE` by conninfo defaults), falling back to the
/// platform default. An empty `passfile` means "use the default".
pub fn resolve_path(opts: &[(String, String)]) -> Option<String> {
    if let Some(p) = crate::conninfo::opt(opts, "passfile") {
        if !p.is_empty() {
            return Some(p.to_string());
        }
    }
    default_path()
}

pub struct PassFile {
    data: Vec<u8>,
}

impl PassFile {
    /// Open and read the passfile with libpq's permission checks. Missing or
    /// unreadable files return `None`; insecure files emit libpq's warning
    /// to stderr and are ignored.
    pub fn load(path: &str) -> Option<PassFile> {
        let mut f = std::fs::File::open(path).ok()?;
        let md = f.metadata().ok()?;
        if !md.is_file() {
            eprintln!("WARNING: password file \"{path}\" is not a plain file");
            return None;
        }
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            if md.permissions().mode() & 0o077 != 0 {
                eprintln!(
                    "WARNING: password file \"{path}\" has group or world access; permissions should be u=rw (0600) or less"
                );
                return None;
            }
        }
        let mut data = Vec::new();
        f.read_to_end(&mut data).ok()?;
        Some(PassFile { data })
    }

    /// Look up the first matching entry. `host`/`hostaddr` follow libpq:
    /// use `host` when specified, else `hostaddr`, else `localhost`; a Unix
    /// socket path equal to the platform default socket directory is
    /// treated as `localhost`, other socket paths match literally.
    pub fn lookup(
        &self,
        host: &str,
        hostaddr: &str,
        port: &str,
        dbname: &str,
        user: &str,
    ) -> Option<String> {
        let hostname = lookup_hostname(host, hostaddr);
        let port = if port.is_empty() { DEFAULT_PORT } else { port };
        if dbname.is_empty() || user.is_empty() {
            return None;
        }
        for raw in self.data.split(|&b| b == b'\n') {
            if raw.first() == Some(&b'#') {
                continue;
            }
            let mut line = raw;
            while matches!(line.last(), Some(b'\r') | Some(b'\n')) {
                line = &line[..line.len() - 1];
            }
            if line.is_empty() {
                continue;
            }
            let Some(rest) = pwdf_matches_string(line, hostname.as_bytes()) else {
                continue;
            };
            let Some(rest) = pwdf_matches_string(rest, port.as_bytes()) else {
                continue;
            };
            let Some(rest) = pwdf_matches_string(rest, dbname.as_bytes()) else {
                continue;
            };
            let Some(rest) = pwdf_matches_string(rest, user.as_bytes()) else {
                continue;
            };
            return Some(deescape_password(rest));
        }
        None
    }
}

/// Host key used for `passfile` matching. `host` is the connection host
/// slot after libpq's empty-host defaulting (`DEFAULT_PGSOCKET_DIR`), or
/// empty when only `hostaddr` was supplied.
pub fn lookup_hostname(host: &str, hostaddr: &str) -> String {
    let h = if !host.is_empty() {
        host
    } else if !hostaddr.is_empty() {
        hostaddr
    } else {
        DEFAULT_HOSTNAME
    };
    if h.starts_with('/') && h == crate::DEFAULT_PGSOCKET_DIR {
        DEFAULT_HOSTNAME.to_string()
    } else {
        h.to_string()
    }
}

/// fe-connect.c `pwdfMatchesString`: match one field at the start of `buf`
/// (which begins with the field and ends with `:` or end of line). Returns
/// the remainder after the terminating colon.
fn pwdf_matches_string<'a>(buf: &'a [u8], token: &[u8]) -> Option<&'a [u8]> {
    if buf.len() >= 2 && buf[0] == b'*' && buf[1] == b':' {
        return Some(&buf[2..]);
    }
    let mut tbuf = 0usize;
    let mut ttok = 0usize;
    let mut bslash = false;
    while tbuf < buf.len() {
        if buf[tbuf] == b'\\' && !bslash {
            tbuf += 1;
            bslash = true;
            if tbuf >= buf.len() {
                return None;
            }
        }
        if buf[tbuf] == b':' && ttok == token.len() && !bslash {
            return Some(&buf[tbuf + 1..]);
        }
        bslash = false;
        if ttok == token.len() || buf[tbuf] != token[ttok] {
            return None;
        }
        tbuf += 1;
        ttok += 1;
    }
    None
}

/// De-escape a password field: `\` escapes the next byte; an unescaped
/// `:` terminates the password (matching libpq's de-escape loop).
fn deescape_password(field: &[u8]) -> String {
    let mut out = Vec::with_capacity(field.len());
    let mut i = 0usize;
    while i < field.len() && field[i] != b':' {
        if field[i] == b'\\' && i + 1 < field.len() {
            i += 1;
        }
        out.push(field[i]);
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;
    use std::path::PathBuf;
    use std::sync::atomic::{AtomicUsize, Ordering};

    fn temp_file(tag: &str, content: &[u8], mode: u32) -> PathBuf {
        static N: AtomicUsize = AtomicUsize::new(0);
        let n = N.fetch_add(1, Ordering::Relaxed);
        let dir = std::env::temp_dir().join(format!(
            "pgrust-psql-passfile-{tag}-{}-{n}",
            std::process::id()
        ));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("pgpass");
        let mut f = std::fs::File::create(&path).unwrap();
        f.write_all(content).unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(&path, std::fs::Permissions::from_mode(mode)).unwrap();
        }
        #[cfg(not(unix))]
        let _ = mode;
        path
    }

    #[test]
    fn matches_fields_wildcards_comments_and_crlf() {
        let line = b"# comment:ignored\n\
            db.example:5432:mydb:alice:secret\r\n\
            *:5432:other:alice:wildpw\n\
            localhost:*:*:*:last\n";
        let pf = PassFile {
            data: line.to_vec(),
        };
        assert_eq!(
            pf.lookup("db.example", "", "5432", "mydb", "alice"),
            Some("secret".into())
        );
        assert_eq!(
            pf.lookup("anything", "", "5432", "other", "alice"),
            Some("wildpw".into())
        );
        // First matching line wins.
        assert_eq!(
            pf.lookup("db.example", "", "5432", "mydb", "alice"),
            Some("secret".into())
        );
        assert_eq!(
            pf.lookup("localhost", "", "9999", "db", "bob"),
            Some("last".into())
        );
        assert_eq!(pf.lookup("db.example", "", "5432", "mydb", "bob"), None);
    }

    #[test]
    fn escapes_in_fields_and_password() {
        let pf = PassFile {
            data: b"my\\:host:543\\:2:my\\:db:us\\:er:a\\:b\\\\c\\*d\nliteral:5432:db:u:*\n"
                .to_vec(),
        };
        assert_eq!(
            pf.lookup("my:host", "", "543:2", "my:db", "us:er"),
            Some("a:b\\c*d".into())
        );
        assert_eq!(
            pf.lookup("literal", "", "5432", "db", "u"),
            Some("*".into())
        );
        // Escaped leading star is a literal star, not a wildcard.
        let pf2 = PassFile {
            data: b"\\*:5432:db:u:pw1\n*:5432:db:u:pw2\n".to_vec(),
        };
        assert_eq!(pf2.lookup("*", "", "5432", "db", "u"), Some("pw1".into()));
        // Unescaped colon terminates the password field.
        let pf3 = PassFile {
            data: b"*:*:*:*:abc:def\n".to_vec(),
        };
        assert_eq!(pf3.lookup("h", "", "1", "d", "u"), Some("abc".into()));
        // A short line (no password field) does not match; extra unescaped
        // colons in the password field terminate the password like libpq.
        let pf4 = PassFile {
            data: b"host:port:db:user\n".to_vec(),
        };
        assert_eq!(pf4.lookup("host", "", "port", "db", "user"), None);
        let pf5 = PassFile {
            data: b"host:port:db:user:pw:extra\n".to_vec(),
        };
        assert_eq!(
            pf5.lookup("host", "", "port", "db", "user"),
            Some("pw".into())
        );
    }

    #[test]
    fn host_selection_matches_libpq() {
        assert_eq!(lookup_hostname("db.example", "127.0.0.1"), "db.example");
        assert_eq!(lookup_hostname("", "127.0.0.1"), "127.0.0.1");
        assert_eq!(lookup_hostname("", ""), "localhost");
        assert_eq!(lookup_hostname("/tmp", ""), "localhost");
        assert_eq!(lookup_hostname("/var/run/custom", ""), "/var/run/custom");
    }

    #[test]
    fn permission_and_file_type_checks() {
        let ok = temp_file("ok", b"*:*:*:*:pw\n", 0o600);
        let pf = PassFile::load(ok.to_str().unwrap()).unwrap();
        assert_eq!(pf.lookup("h", "", "1", "d", "u"), Some("pw".into()));
        #[cfg(unix)]
        {
            let loose = temp_file("loose", b"*:*:*:*:pw\n", 0o640);
            assert!(PassFile::load(loose.to_str().unwrap()).is_none());
            let world = temp_file("world", b"*:*:*:*:pw\n", 0o604);
            assert!(PassFile::load(world.to_str().unwrap()).is_none());
            let dir_path = ok.parent().unwrap();
            assert!(PassFile::load(dir_path.to_str().unwrap()).is_none());
        }
        assert!(PassFile::load("/nonexistent-pgrust-w187-pgpass").is_none());
    }
}
