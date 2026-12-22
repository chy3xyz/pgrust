// pgrust data-directory format marker (`PGDATA/PGRUST_FORMAT`).
//
// This file is the SINGLE source of truth for the persisted pgrust format
// tuple. It is compiled into miscinit (server startup validation), included by
// initdb (which writes the marker), and included by pg_combinebackup (which
// refuses invalid/incompatible input backup directories). It intentionally has
// no crate dependencies so the binary-only tools can include it without
// widening Cargo.lock.
//
// Bump rules (see docs/architecture/format-and-upgrade-policy.md §3.1):
//   - MARKER_VERSION changes only when the PGRUST_FORMAT file schema itself
//     changes (field set or syntax). A schema change must keep readers failing
//     cleanly on unknown versions.
//   - PGRUST_FORMAT_VERSION changes for any pgrust-specific persisted format
//     change not already expressed by the PostgreSQL control/catalog/WAL
//     tuple below. Format version numbers are monotonic and never reused.
//   - PG_COMPAT_VERSION, PG_CONTROL_VERSION, CATALOG_VERSION_NO,
//     XLOG_PAGE_MAGIC, and PGRC_FORMAT_VERSION must mirror the authoritative
//     server constants; bumping any of them makes this marker stale and the
//     release fails closed until the marker is updated (and preflight expects
//     the new tuple).
//
// Existing data directories with no PGRUST_FORMAT file (stock PostgreSQL 18
// initdb, native clusters, and pre-marker pgrust v0.4 clusters) are accepted
// as the legacy PG18.6 baseline; the server never writes or upgrades the
// marker implicitly.

use core::fmt;

pub const FORMAT_FILE_NAME: &str = "PGRUST_FORMAT";
pub const MAX_MARKER_BYTES: usize = 16 * 1024;

/// Schema version of the PGRUST_FORMAT file itself.
pub const MARKER_VERSION: u32 = 1;
/// pgrust-specific persisted data format version.
pub const PGRUST_FORMAT_VERSION: u32 = 1;
/// PostgreSQL compatibility version (`PG_COMPAT_VERSION` in guc_tables).
pub const PG_COMPAT_VERSION: &str = "18.6";
/// PostgreSQL control-file version (`PG_CONTROL_VERSION` in controldata_utils).
pub const PG_CONTROL_VERSION: u32 = 1800;
/// PostgreSQL catalog version (`CATALOG_VERSION_NO` in controldata_utils).
pub const CATALOG_VERSION_NO: u32 = 202506291;
/// WAL page magic (`XLOG_PAGE_MAGIC` in transam_xlog).
pub const XLOG_PAGE_MAGIC: u32 = 0xD118;
/// pgrcolumnar on-disk format version (`pgrc_format::FORMAT_VERSION`).
pub const PGRC_FORMAT_VERSION: u32 = 1;

/// Validated PGRUST_FORMAT tuple.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FormatMarker {
    pub marker_version: u32,
    pub pgrust_format_version: u32,
    pub pg_compat_version: String,
    pub pg_control_version: u32,
    pub catalog_version_no: u32,
    pub xlog_page_magic: u32,
    pub pgrc_format_version: u32,
}

impl FormatMarker {
    /// The tuple written by the current release's initdb and accepted by its
    /// server and tools.
    pub fn current() -> Self {
        FormatMarker {
            marker_version: MARKER_VERSION,
            pgrust_format_version: PGRUST_FORMAT_VERSION,
            pg_compat_version: PG_COMPAT_VERSION.to_string(),
            pg_control_version: PG_CONTROL_VERSION,
            catalog_version_no: CATALOG_VERSION_NO,
            xlog_page_magic: XLOG_PAGE_MAGIC,
            pgrc_format_version: PGRC_FORMAT_VERSION,
        }
    }

    /// Canonical serialized form. Field order is part of the file format.
    pub fn render(&self) -> String {
        format!(
            "marker_version={}\n\
             pgrust_format_version={}\n\
             pg_compat_version={}\n\
             pg_control_version={}\n\
             catalog_version_no={}\n\
             xlog_page_magic=0x{:04X}\n\
             pgrc_format_version={}\n",
            self.marker_version,
            self.pgrust_format_version,
            self.pg_compat_version,
            self.pg_control_version,
            self.catalog_version_no,
            self.xlog_page_magic,
            self.pgrc_format_version,
        )
    }
}

/// Canonical PGRUST_FORMAT contents for the current release.
pub fn render_marker() -> String {
    FormatMarker::current().render()
}

/// Typed, non-panicking marker validation failures.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum FormatMarkerError {
    InvalidUtf8,
    TooLarge(usize),
    MalformedLine {
        line: usize,
    },
    MissingField(&'static str),
    DuplicateField(&'static str),
    UnknownField(String),
    InvalidValue {
        field: &'static str,
        value: String,
    },
    UnsupportedMarkerVersion {
        found: u32,
        supported: u32,
    },
    NewerFormatVersion {
        found: u32,
        supported: u32,
    },
    OlderFormatVersion {
        found: u32,
        supported: u32,
    },
    IncompatibleField {
        field: &'static str,
        found: String,
        expected: String,
    },
}

impl FormatMarkerError {
    /// True when the marker is structurally valid but names a different
    /// format tuple/version than this binary supports (dump/restore or
    /// matching binaries required), false when the marker is corrupt/malformed.
    pub fn is_incompatible(&self) -> bool {
        matches!(
            self,
            FormatMarkerError::UnsupportedMarkerVersion { .. }
                | FormatMarkerError::NewerFormatVersion { .. }
                | FormatMarkerError::OlderFormatVersion { .. }
                | FormatMarkerError::IncompatibleField { .. }
        )
    }
}

impl fmt::Display for FormatMarkerError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            FormatMarkerError::InvalidUtf8 => write!(f, "marker file is not valid UTF-8"),
            FormatMarkerError::TooLarge(n) => write!(
                f,
                "marker file is too large ({n} bytes; maximum {MAX_MARKER_BYTES})"
            ),
            FormatMarkerError::MalformedLine { line } => {
                write!(f, "malformed marker line {line} (expected key=value)")
            }
            FormatMarkerError::MissingField(field) => {
                write!(f, "missing required field '{field}'")
            }
            FormatMarkerError::DuplicateField(field) => {
                write!(f, "duplicate field '{field}'")
            }
            FormatMarkerError::UnknownField(field) => {
                write!(f, "unknown field '{field}'")
            }
            FormatMarkerError::InvalidValue { field, value } => {
                write!(f, "invalid value '{value}' for field '{field}'")
            }
            FormatMarkerError::UnsupportedMarkerVersion { found, supported } => write!(
                f,
                "unsupported marker_version {found} (this server supports {supported})"
            ),
            FormatMarkerError::NewerFormatVersion { found, supported } => write!(
                f,
                "data directory uses newer pgrust_format_version {found} (this server supports {supported})"
            ),
            FormatMarkerError::OlderFormatVersion { found, supported } => write!(
                f,
                "data directory uses older pgrust_format_version {found} (this server supports {supported})"
            ),
            FormatMarkerError::IncompatibleField {
                field,
                found,
                expected,
            } => write!(
                f,
                "field '{field}' is '{found}', expected '{expected}'"
            ),
        }
    }
}

impl std::error::Error for FormatMarkerError {}

fn trim_ascii_ws(s: &str) -> &str {
    s.trim_matches(|c: char| c.is_ascii_whitespace())
}

fn parse_u32_dec(s: &str) -> Option<u32> {
    if s.is_empty() || (s.len() > 1 && s.starts_with('0')) {
        return None;
    }
    let mut value = 0u32;
    for b in s.bytes() {
        if !b.is_ascii_digit() {
            return None;
        }
        value = value.checked_mul(10)?.checked_add(u32::from(b - b'0'))?;
    }
    Some(value)
}

fn parse_u32_hex(s: &str) -> Option<u32> {
    let digits = s.strip_prefix("0x").or_else(|| s.strip_prefix("0X"))?;
    if digits.len() != 4 {
        return None;
    }
    let mut value = 0u32;
    for b in digits.bytes() {
        let nibble = match b {
            b'0'..=b'9' => u32::from(b - b'0'),
            b'a'..=b'f' => u32::from(b - b'a') + 10,
            b'A'..=b'F' => u32::from(b - b'A') + 10,
            _ => return None,
        };
        value = value.checked_mul(16)?.checked_add(nibble)?;
    }
    Some(value)
}

/// Parse and validate PGRUST_FORMAT bytes against the current release tuple.
pub fn parse_and_validate(bytes: &[u8]) -> Result<FormatMarker, FormatMarkerError> {
    if bytes.len() > MAX_MARKER_BYTES {
        return Err(FormatMarkerError::TooLarge(bytes.len()));
    }
    let text = core::str::from_utf8(bytes).map_err(|_| FormatMarkerError::InvalidUtf8)?;

    let mut marker_version: Option<u32> = None;
    let mut pgrust_format_version: Option<u32> = None;
    let mut pg_compat_version: Option<String> = None;
    let mut pg_control_version: Option<u32> = None;
    let mut catalog_version_no: Option<u32> = None;
    let mut xlog_page_magic: Option<u32> = None;
    let mut pgrc_format_version: Option<u32> = None;

    for (idx, raw_line) in text.split('\n').enumerate() {
        let line_no = idx + 1;
        let line = raw_line.strip_suffix('\r').unwrap_or(raw_line);
        let line = trim_ascii_ws(line);
        if line.is_empty() || line.starts_with('#') {
            continue;
        }
        let Some((raw_key, raw_value)) = line.split_once('=') else {
            return Err(FormatMarkerError::MalformedLine { line: line_no });
        };
        let key = trim_ascii_ws(raw_key);
        let value = trim_ascii_ws(raw_value);
        if key.is_empty() || value.is_empty() {
            return Err(FormatMarkerError::MalformedLine { line: line_no });
        }
        match key {
            "marker_version" => {
                if marker_version.is_some() {
                    return Err(FormatMarkerError::DuplicateField("marker_version"));
                }
                let value =
                    parse_u32_dec(value).ok_or_else(|| FormatMarkerError::InvalidValue {
                        field: "marker_version",
                        value: value.to_string(),
                    })?;
                if value != MARKER_VERSION {
                    return Err(FormatMarkerError::UnsupportedMarkerVersion {
                        found: value,
                        supported: MARKER_VERSION,
                    });
                }
                marker_version = Some(value);
            }
            "pgrust_format_version" => {
                if pgrust_format_version.is_some() {
                    return Err(FormatMarkerError::DuplicateField("pgrust_format_version"));
                }
                let value =
                    parse_u32_dec(value).ok_or_else(|| FormatMarkerError::InvalidValue {
                        field: "pgrust_format_version",
                        value: value.to_string(),
                    })?;
                if value > PGRUST_FORMAT_VERSION {
                    return Err(FormatMarkerError::NewerFormatVersion {
                        found: value,
                        supported: PGRUST_FORMAT_VERSION,
                    });
                }
                if value < PGRUST_FORMAT_VERSION {
                    return Err(FormatMarkerError::OlderFormatVersion {
                        found: value,
                        supported: PGRUST_FORMAT_VERSION,
                    });
                }
                pgrust_format_version = Some(value);
            }
            "pg_compat_version" => {
                if pg_compat_version.is_some() {
                    return Err(FormatMarkerError::DuplicateField("pg_compat_version"));
                }
                pg_compat_version = Some(value.to_string());
            }
            "pg_control_version" => {
                if pg_control_version.is_some() {
                    return Err(FormatMarkerError::DuplicateField("pg_control_version"));
                }
                let value =
                    parse_u32_dec(value).ok_or_else(|| FormatMarkerError::InvalidValue {
                        field: "pg_control_version",
                        value: value.to_string(),
                    })?;
                pg_control_version = Some(value);
            }
            "catalog_version_no" => {
                if catalog_version_no.is_some() {
                    return Err(FormatMarkerError::DuplicateField("catalog_version_no"));
                }
                let value =
                    parse_u32_dec(value).ok_or_else(|| FormatMarkerError::InvalidValue {
                        field: "catalog_version_no",
                        value: value.to_string(),
                    })?;
                catalog_version_no = Some(value);
            }
            "xlog_page_magic" => {
                if xlog_page_magic.is_some() {
                    return Err(FormatMarkerError::DuplicateField("xlog_page_magic"));
                }
                let value =
                    parse_u32_hex(value).ok_or_else(|| FormatMarkerError::InvalidValue {
                        field: "xlog_page_magic",
                        value: value.to_string(),
                    })?;
                xlog_page_magic = Some(value);
            }
            "pgrc_format_version" => {
                if pgrc_format_version.is_some() {
                    return Err(FormatMarkerError::DuplicateField("pgrc_format_version"));
                }
                let value =
                    parse_u32_dec(value).ok_or_else(|| FormatMarkerError::InvalidValue {
                        field: "pgrc_format_version",
                        value: value.to_string(),
                    })?;
                pgrc_format_version = Some(value);
            }
            _ => return Err(FormatMarkerError::UnknownField(key.to_string())),
        }
    }

    let marker_version = marker_version.ok_or(FormatMarkerError::MissingField("marker_version"))?;
    let pgrust_format_version =
        pgrust_format_version.ok_or(FormatMarkerError::MissingField("pgrust_format_version"))?;
    let pg_compat_version =
        pg_compat_version.ok_or(FormatMarkerError::MissingField("pg_compat_version"))?;
    let pg_control_version =
        pg_control_version.ok_or(FormatMarkerError::MissingField("pg_control_version"))?;
    let catalog_version_no =
        catalog_version_no.ok_or(FormatMarkerError::MissingField("catalog_version_no"))?;
    let xlog_page_magic =
        xlog_page_magic.ok_or(FormatMarkerError::MissingField("xlog_page_magic"))?;
    let pgrc_format_version =
        pgrc_format_version.ok_or(FormatMarkerError::MissingField("pgrc_format_version"))?;

    if pg_compat_version != PG_COMPAT_VERSION {
        return Err(FormatMarkerError::IncompatibleField {
            field: "pg_compat_version",
            found: pg_compat_version,
            expected: PG_COMPAT_VERSION.to_string(),
        });
    }
    if pg_control_version != PG_CONTROL_VERSION {
        return Err(FormatMarkerError::IncompatibleField {
            field: "pg_control_version",
            found: pg_control_version.to_string(),
            expected: PG_CONTROL_VERSION.to_string(),
        });
    }
    if catalog_version_no != CATALOG_VERSION_NO {
        return Err(FormatMarkerError::IncompatibleField {
            field: "catalog_version_no",
            found: catalog_version_no.to_string(),
            expected: CATALOG_VERSION_NO.to_string(),
        });
    }
    if xlog_page_magic != XLOG_PAGE_MAGIC {
        return Err(FormatMarkerError::IncompatibleField {
            field: "xlog_page_magic",
            found: format!("0x{xlog_page_magic:04X}"),
            expected: format!("0x{XLOG_PAGE_MAGIC:04X}"),
        });
    }
    if pgrc_format_version != PGRC_FORMAT_VERSION {
        return Err(FormatMarkerError::IncompatibleField {
            field: "pgrc_format_version",
            found: pgrc_format_version.to_string(),
            expected: PGRC_FORMAT_VERSION.to_string(),
        });
    }

    Ok(FormatMarker {
        marker_version,
        pgrust_format_version,
        pg_compat_version,
        pg_control_version,
        catalog_version_no,
        xlog_page_magic,
        pgrc_format_version,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn canonical_marker_round_trips() {
        assert_eq!(
            render_marker(),
            "marker_version=1\n\
             pgrust_format_version=1\n\
             pg_compat_version=18.6\n\
             pg_control_version=1800\n\
             catalog_version_no=202506291\n\
             xlog_page_magic=0xD118\n\
             pgrc_format_version=1\n"
        );
        let parsed = parse_and_validate(render_marker().as_bytes()).unwrap();
        assert_eq!(parsed, FormatMarker::current());
    }

    #[test]
    fn comments_blank_lines_and_hex_case_are_accepted() {
        let text = "\n# pgrust format marker\n\
             marker_version = 1\n\
             pgrust_format_version=1\n\
             pg_compat_version=18.6\n\
             pg_control_version=1800\n\
             catalog_version_no=202506291\n\
             xlog_page_magic=0xd118\n\
             pgrc_format_version=1\n";
        assert_eq!(
            parse_and_validate(text.as_bytes()).unwrap(),
            FormatMarker::current()
        );
    }

    #[test]
    fn malformed_and_unknown_fields_are_typed_errors() {
        let base = render_marker();
        assert_eq!(
            parse_and_validate(b"not-a-marker\n"),
            Err(FormatMarkerError::MalformedLine { line: 1 })
        );
        assert_eq!(
            parse_and_validate(b"\xff\xfe"),
            Err(FormatMarkerError::InvalidUtf8)
        );
        assert_eq!(
            parse_and_validate(
                base.replace("catalog_version_no=", "catalog_version_no")
                    .as_bytes()
            ),
            Err(FormatMarkerError::MalformedLine { line: 5 })
        );
        assert!(matches!(
            parse_and_validate(base.replace("pg_compat_version=18.6\n", "").as_bytes()),
            Err(FormatMarkerError::MissingField("pg_compat_version"))
        ));
        assert!(matches!(
            parse_and_validate(format!("{base}pg_compat_version=18.6\n").as_bytes()),
            Err(FormatMarkerError::DuplicateField("pg_compat_version"))
        ));
        assert_eq!(
            parse_and_validate(format!("{base}future_field=1\n").as_bytes()),
            Err(FormatMarkerError::UnknownField("future_field".to_string()))
        );
        assert!(matches!(
            parse_and_validate(
                base.replace("pg_control_version=1800", "pg_control_version=x")
                    .as_bytes()
            ),
            Err(FormatMarkerError::InvalidValue {
                field: "pg_control_version",
                ..
            })
        ));
        assert_eq!(
            parse_and_validate(&vec![b'x'; MAX_MARKER_BYTES + 1]),
            Err(FormatMarkerError::TooLarge(MAX_MARKER_BYTES + 1))
        );
    }

    #[test]
    fn newer_and_older_versions_fail_closed() {
        let base = render_marker();
        let newer = base.replace("pgrust_format_version=1", "pgrust_format_version=2");
        let err = parse_and_validate(newer.as_bytes()).unwrap_err();
        assert_eq!(
            err,
            FormatMarkerError::NewerFormatVersion {
                found: 2,
                supported: PGRUST_FORMAT_VERSION
            }
        );
        assert!(err.is_incompatible());

        let future_schema = base.replace("marker_version=1", "marker_version=2");
        let err = parse_and_validate(future_schema.as_bytes()).unwrap_err();
        assert_eq!(
            err,
            FormatMarkerError::UnsupportedMarkerVersion {
                found: 2,
                supported: MARKER_VERSION
            }
        );
        assert!(err.is_incompatible());

        let older = base.replace("pgrust_format_version=1", "pgrust_format_version=0");
        assert!(matches!(
            parse_and_validate(older.as_bytes()),
            Err(FormatMarkerError::OlderFormatVersion { found: 0, .. })
        ));
    }

    #[test]
    fn incompatible_tuple_fields_fail_closed() {
        let base = render_marker();
        for (old, new, field) in [
            (
                "pg_compat_version=18.6",
                "pg_compat_version=17.0",
                "pg_compat_version",
            ),
            (
                "pg_control_version=1800",
                "pg_control_version=1700",
                "pg_control_version",
            ),
            (
                "catalog_version_no=202506291",
                "catalog_version_no=202506292",
                "catalog_version_no",
            ),
            (
                "xlog_page_magic=0xD118",
                "xlog_page_magic=0xD117",
                "xlog_page_magic",
            ),
            (
                "pgrc_format_version=1",
                "pgrc_format_version=2",
                "pgrc_format_version",
            ),
        ] {
            let err = parse_and_validate(base.replace(old, new).as_bytes()).unwrap_err();
            assert!(
                matches!(
                    &err,
                    FormatMarkerError::IncompatibleField { field: f, .. } if *f == field
                ),
                "{field}: {err:?}"
            );
            assert!(err.is_incompatible());
        }
    }
}
