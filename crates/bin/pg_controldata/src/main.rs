//! C: src/bin/pg_controldata/pg_controldata.c (PostgreSQL 18.6) — displays
//! the control information of a PostgreSQL (or pgrust) database cluster.
//!
//! Ported read-only: option parsing (`-D/--pgdata`, positional DATADIR,
//! `PGDATA`, `-V/--version`, `-?/--help`), control-file read through the
//! shared `controldata_utils::get_controlfile` (CRC validation included),
//! CRC / WAL-segment-size warnings, and the complete PG18 field output.
//!
//! pgrust integration: when `PGDATA/PGRUST_FORMAT` is present it is validated
//! read-only through the shared `miscinit::pgrust_format` parser/validator
//! and reported as an extra `PGRUST_FORMAT marker:` line. A missing marker is
//! the legacy PostgreSQL 18.6/native baseline and adds no output, so stock
//! PG18 data directories produce the same stdout as the C tool.

use std::fmt::Write as _;

use controldata_utils::{ControlFileData, MOCK_AUTH_NONCE_LEN};

// Shared PGRUST_FORMAT parser (single source of truth in miscinit).
#[allow(dead_code)]
#[path = "../../../backend/utils/init/miscinit/src/pgrust_format.rs"]
mod pgrust_format;

/// The pg_controldata version whose behavior this port tracks.
pub const PG_CONTROLDATA_VERSION: &str = "18.6";

const PROGNAME: &str = "pg_controldata";

const WAL_LEVEL_MINIMAL: i32 = 0;
const WAL_LEVEL_REPLICA: i32 = 1;
const WAL_LEVEL_LOGICAL: i32 = 2;

fn usage_hint() {
    eprintln!("{PROGNAME}: hint: Try \"{PROGNAME} --help\" for more information.");
}

fn log_error(msg: &str) {
    eprintln!("{PROGNAME}: error: {msg}");
}

fn log_warning(msg: &str) {
    eprintln!("{PROGNAME}: warning: {msg}");
}

fn log_warning_detail(msg: &str) {
    eprintln!("{PROGNAME}: detail: {msg}");
}

fn help() {
    print!(
        r#"{PROGNAME} displays control information of a PostgreSQL database cluster.

Usage:
  {PROGNAME} [OPTION] [DATADIR]

Options:
 [-D, --pgdata=]DATADIR  data directory
  -V, --version          output version information, then exit
  -?, --help             show this help, then exit

If no data directory (DATADIR) is specified, the environment variable PGDATA
is used.

Report bugs to <pgsql-bugs@lists.postgresql.org>.
PostgreSQL home page: <https://www.postgresql.org/>
"#
    );
}

/// C: getopt_long(argc, argv, "D:", long_options) with GNU permutation.
/// Early `--help`/`--version` handling is done by the caller (argv[1] only),
/// matching C: those options are not in long_options.
struct Options {
    pgdata: Option<String>,
    operands: Vec<String>,
}

fn parse_options(args: &[String]) -> Options {
    let mut opt = Options {
        pgdata: None,
        operands: Vec::new(),
    };
    let mut i = 1usize;
    let mut no_more_options = false;

    while i < args.len() {
        let arg = &args[i];
        if no_more_options || arg == "-" || !arg.starts_with('-') {
            opt.operands.push(arg.clone());
            i += 1;
            continue;
        }
        if arg == "--" {
            no_more_options = true;
            i += 1;
            continue;
        }

        if let Some(long) = arg.strip_prefix("--") {
            let (name, inline_val) = match long.split_once('=') {
                Some((n, v)) => (n, Some(v.to_string())),
                None => (long, None),
            };
            match name {
                "pgdata" => {
                    let value = if let Some(v) = inline_val {
                        v
                    } else {
                        i += 1;
                        if i >= args.len() {
                            eprintln!("{PROGNAME}: option '--{name}' requires an argument");
                            usage_hint();
                            std::process::exit(1);
                        }
                        args[i].clone()
                    };
                    opt.pgdata = Some(value);
                }
                _ => {
                    eprintln!("{PROGNAME}: unrecognized option '--{long}'");
                    usage_hint();
                    std::process::exit(1);
                }
            }
            i += 1;
            continue;
        }

        /* Short option (getopt optstring "D:"); the first letter consumes the
         * rest of the argument as its value. */
        let bytes = arg.as_bytes();
        let c = bytes[1] as char;
        match c {
            'D' => {
                let val: String = if bytes.len() > 2 {
                    arg[2..].to_string()
                } else {
                    i += 1;
                    if i >= args.len() {
                        eprintln!("{PROGNAME}: option requires an argument -- '{c}'");
                        usage_hint();
                        std::process::exit(1);
                    }
                    args[i].clone()
                };
                opt.pgdata = Some(val);
            }
            _ => {
                eprintln!("{PROGNAME}: invalid option -- '{c}'");
                usage_hint();
                std::process::exit(1);
            }
        }
        i += 1;
    }

    opt
}

/// C: dbState.
fn db_state(state: i32) -> &'static str {
    match state {
        controldata_utils::DB_STARTUP => "starting up",
        controldata_utils::DB_SHUTDOWNED => "shut down",
        controldata_utils::DB_SHUTDOWNED_IN_RECOVERY => "shut down in recovery",
        controldata_utils::DB_SHUTDOWNING => "shutting down",
        controldata_utils::DB_IN_CRASH_RECOVERY => "in crash recovery",
        controldata_utils::DB_IN_ARCHIVE_RECOVERY => "in archive recovery",
        controldata_utils::DB_IN_PRODUCTION => "in production",
        _ => "unrecognized status code",
    }
}

/// C: wal_level_str.
fn wal_level_str(wal_level: i32) -> &'static str {
    match wal_level {
        WAL_LEVEL_MINIMAL => "minimal",
        WAL_LEVEL_REPLICA => "replica",
        WAL_LEVEL_LOGICAL => "logical",
        _ => "unrecognized \"wal_level\"",
    }
}

/// C: IsValidWalSegSize (1 MB .. 1 GB power of two).
fn is_valid_wal_seg_size(size: i32) -> bool {
    size > 0 && (size & (size - 1)) == 0 && (1024 * 1024..=1024 * 1024 * 1024).contains(&size)
}

/// C: XLByteToSeg + XLogFileName; "???" when the segment size is <= 0.
fn wal_file_name(redo: u64, tli: u32, wal_seg_sz: i32) -> String {
    if wal_seg_sz <= 0 {
        return "???".to_string();
    }
    let segno = redo / wal_seg_sz as u64;
    let per_id = 0x1_0000_0000_u64 / wal_seg_sz as u64;
    format!("{tli:08X}{:08X}{:08X}", segno / per_id, segno % per_id)
}

/// C: localtime(&t) + strftime("%c") in the process locale/timezone.
fn format_local_time(t: i64) -> String {
    let time: libc::time_t = t as libc::time_t;
    let mut buf = [0u8; 128];
    // SAFETY: `tm` and `buf` are valid for the calls; localtime_r writes only
    // into `tm`, strftime only into `buf` and stops at the NUL-terminated "%c".
    let (valid, n) = unsafe {
        let mut tm: libc::tm = std::mem::zeroed();
        if libc::localtime_r(&time, &mut tm).is_null() {
            (false, 0usize)
        } else {
            let n = libc::strftime(buf.as_mut_ptr().cast(), buf.len(), c"%c".as_ptr(), &tm);
            (true, n)
        }
    };
    if !valid {
        return "???".to_string();
    }
    String::from_utf8_lossy(&buf[..n.min(buf.len())]).into_owned()
}

enum MarkerOutcome {
    Absent,
    Valid(pgrust_format::FormatMarker),
    Invalid(String),
}

/// Validate PGDATA/PGRUST_FORMAT read-only; never creates or modifies it.
fn read_pgrust_format_marker(datadir: &str) -> (String, MarkerOutcome) {
    let path = format!("{datadir}/{}", pgrust_format::FORMAT_FILE_NAME);
    let meta = match std::fs::metadata(&path) {
        Ok(m) => m,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
            return (path, MarkerOutcome::Absent);
        }
        Err(e) => {
            return (
                path,
                MarkerOutcome::Invalid(format!("could not inspect marker file: {e}")),
            );
        }
    };
    if !meta.is_file() {
        return (
            path,
            MarkerOutcome::Invalid("not a regular file".to_string()),
        );
    }
    if meta.len() > pgrust_format::MAX_MARKER_BYTES as u64 {
        return (
            path,
            MarkerOutcome::Invalid(format!(
                "marker file too large ({} bytes; maximum {})",
                meta.len(),
                pgrust_format::MAX_MARKER_BYTES
            )),
        );
    }
    let bytes = match std::fs::read(&path) {
        Ok(b) => b,
        Err(e) => {
            return (
                path,
                MarkerOutcome::Invalid(format!("could not read marker file: {e}")),
            );
        }
    };
    match pgrust_format::parse_and_validate(&bytes) {
        Ok(marker) => (path, MarkerOutcome::Valid(marker)),
        Err(e) => (path, MarkerOutcome::Invalid(e.to_string())),
    }
}

fn render_marker_status(marker: &MarkerOutcome) -> Option<String> {
    match marker {
        MarkerOutcome::Absent => None,
        MarkerOutcome::Valid(m) => Some(format!(
            "valid (marker_version={} pgrust_format_version={} pg_compat_version={} \
             pg_control_version={} catalog_version_no={} xlog_page_magic=0x{:04X} \
             pgrc_format_version={})",
            m.marker_version,
            m.pgrust_format_version,
            m.pg_compat_version,
            m.pg_control_version,
            m.catalog_version_no,
            m.xlog_page_magic,
            m.pgrc_format_version
        )),
        MarkerOutcome::Invalid(err) => Some(format!("invalid ({err})")),
    }
}

/// Render the complete PG18 pg_controldata output, plus the pgrust marker
/// line when a PGRUST_FORMAT file is present.
fn render_control_data(
    cf: &ControlFileData,
    pgctime: &str,
    ckpttime: &str,
    marker_status: Option<&str>,
) -> String {
    let wal_seg_sz = cf.xlog_seg_size as i32;
    let xlogfilename = wal_file_name(
        cf.checkPointCopy.redo,
        cf.checkPointCopy.ThisTimeLineID,
        wal_seg_sz,
    );

    let mut nonce = String::with_capacity(MOCK_AUTH_NONCE_LEN * 2);
    for b in cf.mock_authentication_nonce.iter() {
        let _ = write!(nonce, "{b:02x}");
    }

    let mut out = String::new();
    let _ = writeln!(
        out,
        "pg_control version number:            {}",
        cf.pg_control_version
    );
    let _ = writeln!(
        out,
        "Catalog version number:               {}",
        cf.catalog_version_no
    );
    let _ = writeln!(
        out,
        "Database system identifier:           {}",
        cf.system_identifier
    );
    let _ = writeln!(
        out,
        "Database cluster state:               {}",
        db_state(cf.state)
    );
    let _ = writeln!(out, "pg_control last modified:             {pgctime}");
    let _ = writeln!(
        out,
        "Latest checkpoint location:           {:X}/{:X}",
        cf.checkPoint >> 32,
        cf.checkPoint as u32
    );
    let _ = writeln!(
        out,
        "Latest checkpoint's REDO location:    {:X}/{:X}",
        cf.checkPointCopy.redo >> 32,
        cf.checkPointCopy.redo as u32
    );
    let _ = writeln!(out, "Latest checkpoint's REDO WAL file:    {xlogfilename}");
    let _ = writeln!(
        out,
        "Latest checkpoint's TimeLineID:       {}",
        cf.checkPointCopy.ThisTimeLineID
    );
    let _ = writeln!(
        out,
        "Latest checkpoint's PrevTimeLineID:   {}",
        cf.checkPointCopy.PrevTimeLineID
    );
    let _ = writeln!(
        out,
        "Latest checkpoint's full_page_writes: {}",
        if cf.checkPointCopy.fullPageWrites {
            "on"
        } else {
            "off"
        }
    );
    let _ = writeln!(
        out,
        "Latest checkpoint's NextXID:          {}:{}",
        cf.checkPointCopy.nextXid.epoch(),
        cf.checkPointCopy.nextXid.xid()
    );
    let _ = writeln!(
        out,
        "Latest checkpoint's NextOID:          {}",
        cf.checkPointCopy.nextOid
    );
    let _ = writeln!(
        out,
        "Latest checkpoint's NextMultiXactId:  {}",
        cf.checkPointCopy.nextMulti
    );
    let _ = writeln!(
        out,
        "Latest checkpoint's NextMultiOffset:  {}",
        cf.checkPointCopy.nextMultiOffset
    );
    let _ = writeln!(
        out,
        "Latest checkpoint's oldestXID:        {}",
        cf.checkPointCopy.oldestXid
    );
    let _ = writeln!(
        out,
        "Latest checkpoint's oldestXID's DB:   {}",
        cf.checkPointCopy.oldestXidDB
    );
    let _ = writeln!(
        out,
        "Latest checkpoint's oldestActiveXID:  {}",
        cf.checkPointCopy.oldestActiveXid
    );
    let _ = writeln!(
        out,
        "Latest checkpoint's oldestMultiXid:   {}",
        cf.checkPointCopy.oldestMulti
    );
    let _ = writeln!(
        out,
        "Latest checkpoint's oldestMulti's DB: {}",
        cf.checkPointCopy.oldestMultiDB
    );
    let _ = writeln!(
        out,
        "Latest checkpoint's oldestCommitTsXid:{}",
        cf.checkPointCopy.oldestCommitTsXid
    );
    let _ = writeln!(
        out,
        "Latest checkpoint's newestCommitTsXid:{}",
        cf.checkPointCopy.newestCommitTsXid
    );
    let _ = writeln!(out, "Time of latest checkpoint:            {ckpttime}");
    let _ = writeln!(
        out,
        "Fake LSN counter for unlogged rels:   {:X}/{:X}",
        cf.unloggedLSN >> 32,
        cf.unloggedLSN as u32
    );
    let _ = writeln!(
        out,
        "Minimum recovery ending location:     {:X}/{:X}",
        cf.minRecoveryPoint >> 32,
        cf.minRecoveryPoint as u32
    );
    let _ = writeln!(
        out,
        "Min recovery ending loc's timeline:   {}",
        cf.minRecoveryPointTLI
    );
    let _ = writeln!(
        out,
        "Backup start location:                {:X}/{:X}",
        cf.backupStartPoint >> 32,
        cf.backupStartPoint as u32
    );
    let _ = writeln!(
        out,
        "Backup end location:                  {:X}/{:X}",
        cf.backupEndPoint >> 32,
        cf.backupEndPoint as u32
    );
    let _ = writeln!(
        out,
        "End-of-backup record required:        {}",
        if cf.backupEndRequired { "yes" } else { "no" }
    );
    let _ = writeln!(
        out,
        "wal_level setting:                    {}",
        wal_level_str(cf.wal_level)
    );
    let _ = writeln!(
        out,
        "wal_log_hints setting:                {}",
        if cf.wal_log_hints { "on" } else { "off" }
    );
    let _ = writeln!(
        out,
        "max_connections setting:              {}",
        cf.MaxConnections
    );
    let _ = writeln!(
        out,
        "max_worker_processes setting:         {}",
        cf.max_worker_processes
    );
    let _ = writeln!(
        out,
        "max_wal_senders setting:              {}",
        cf.max_wal_senders
    );
    let _ = writeln!(
        out,
        "max_prepared_xacts setting:           {}",
        cf.max_prepared_xacts
    );
    let _ = writeln!(
        out,
        "max_locks_per_xact setting:           {}",
        cf.max_locks_per_xact
    );
    let _ = writeln!(
        out,
        "track_commit_timestamp setting:       {}",
        if cf.track_commit_timestamp {
            "on"
        } else {
            "off"
        }
    );
    let _ = writeln!(out, "Maximum data alignment:               {}", cf.maxAlign);
    let _ = writeln!(out, "Database block size:                  {}", cf.blcksz);
    let _ = writeln!(
        out,
        "Blocks per segment of large relation: {}",
        cf.relseg_size
    );
    let _ = writeln!(
        out,
        "WAL block size:                       {}",
        cf.xlog_blcksz
    );
    let _ = writeln!(
        out,
        "Bytes per WAL segment:                {}",
        cf.xlog_seg_size
    );
    let _ = writeln!(
        out,
        "Maximum length of identifiers:        {}",
        cf.nameDataLen
    );
    let _ = writeln!(
        out,
        "Maximum columns in an index:          {}",
        cf.indexMaxKeys
    );
    let _ = writeln!(
        out,
        "Maximum size of a TOAST chunk:        {}",
        cf.toast_max_chunk_size
    );
    let _ = writeln!(
        out,
        "Size of a large-object chunk:         {}",
        cf.loblksize
    );
    let _ = writeln!(out, "Date/time type storage:               64-bit integers");
    let _ = writeln!(
        out,
        "Float8 argument passing:              {}",
        if cf.float8ByVal {
            "by value"
        } else {
            "by reference"
        }
    );
    let _ = writeln!(
        out,
        "Data page checksum version:           {}",
        cf.data_checksum_version
    );
    let _ = writeln!(
        out,
        "Default char data signedness:         {}",
        if cf.default_char_signedness {
            "signed"
        } else {
            "unsigned"
        }
    );
    let _ = writeln!(out, "Mock authentication nonce:            {nonce}");
    if let Some(status) = marker_status {
        let _ = writeln!(out, "{:<38}{}", "PGRUST_FORMAT marker:", status);
    }
    out
}

fn main() {
    let args: Vec<String> = std::env::args().collect();

    /* C: handle_help_version_opts — only looks at argv[1]. */
    if args.len() > 1 {
        if args[1] == "--help" || args[1] == "-?" {
            help();
            std::process::exit(0);
        }
        if args[1] == "--version" || args[1] == "-V" {
            println!("{PROGNAME} (PostgreSQL) {PG_CONTROLDATA_VERSION} (pgrust)");
            std::process::exit(0);
        }
    }

    let mut opt = parse_options(&args);

    let datadir = match opt.pgdata.take() {
        Some(d) => d,
        None if !opt.operands.is_empty() => opt.operands.remove(0),
        None => match std::env::var("PGDATA") {
            Ok(d) => d,
            Err(_) => {
                log_error("no data directory specified");
                usage_hint();
                std::process::exit(1);
            }
        },
    };

    /* Complain if any arguments remain. */
    if !opt.operands.is_empty() {
        log_error(&format!(
            "too many command-line arguments (first is \"{}\")",
            opt.operands[0]
        ));
        usage_hint();
        std::process::exit(1);
    }

    /* get a copy of the control file */
    let (control_file, crc_ok) = match controldata_utils::get_controlfile(&datadir) {
        Ok(v) => v,
        Err(e) => {
            log_error(e.message());
            std::process::exit(1);
        }
    };

    if !crc_ok {
        log_warning("calculated CRC checksum does not match value stored in control file");
        log_warning_detail(
            "Either the control file is corrupt, or it has a different layout than this program \
             is expecting.  The results below are untrustworthy.",
        );
    }

    let wal_seg_sz = control_file.xlog_seg_size as i32;
    if !is_valid_wal_seg_size(wal_seg_sz) {
        if wal_seg_sz == 1 {
            log_warning("invalid WAL segment size in control file (1 byte)");
        } else {
            log_warning(&format!(
                "invalid WAL segment size in control file ({wal_seg_sz} bytes)"
            ));
        }
        log_warning_detail("The WAL segment size must be a power of two between 1 MB and 1 GB.");
        log_warning_detail("The file is corrupt and the results below are untrustworthy.");
    }

    let (marker_path, marker) = read_pgrust_format_marker(&datadir);
    if let MarkerOutcome::Invalid(err) = &marker {
        log_warning(&format!(
            "invalid PGRUST_FORMAT marker ({marker_path}): {err}"
        ));
    }
    let marker_status = render_marker_status(&marker);

    let pgctime = format_local_time(control_file.time);
    let ckpttime = format_local_time(control_file.checkPointCopy.time);

    print!(
        "{}",
        render_control_data(&control_file, &pgctime, &ckpttime, marker_status.as_deref())
    );
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn db_state_names_match_c() {
        assert_eq!(db_state(controldata_utils::DB_STARTUP), "starting up");
        assert_eq!(db_state(controldata_utils::DB_SHUTDOWNED), "shut down");
        assert_eq!(
            db_state(controldata_utils::DB_SHUTDOWNED_IN_RECOVERY),
            "shut down in recovery"
        );
        assert_eq!(db_state(controldata_utils::DB_SHUTDOWNING), "shutting down");
        assert_eq!(
            db_state(controldata_utils::DB_IN_CRASH_RECOVERY),
            "in crash recovery"
        );
        assert_eq!(
            db_state(controldata_utils::DB_IN_ARCHIVE_RECOVERY),
            "in archive recovery"
        );
        assert_eq!(
            db_state(controldata_utils::DB_IN_PRODUCTION),
            "in production"
        );
        assert_eq!(db_state(7), "unrecognized status code");
    }

    #[test]
    fn wal_level_names_match_c() {
        assert_eq!(wal_level_str(WAL_LEVEL_MINIMAL), "minimal");
        assert_eq!(wal_level_str(WAL_LEVEL_REPLICA), "replica");
        assert_eq!(wal_level_str(WAL_LEVEL_LOGICAL), "logical");
        assert_eq!(wal_level_str(3), "unrecognized \"wal_level\"");
    }

    #[test]
    fn wal_seg_size_validation_matches_c() {
        assert!(is_valid_wal_seg_size(1024 * 1024));
        assert!(is_valid_wal_seg_size(16 * 1024 * 1024));
        assert!(is_valid_wal_seg_size(1024 * 1024 * 1024));
        assert!(!is_valid_wal_seg_size(0));
        assert!(!is_valid_wal_seg_size(-1));
        assert!(!is_valid_wal_seg_size(512 * 1024));
        assert!(!is_valid_wal_seg_size(1_610_612_736));
        assert!(!is_valid_wal_seg_size(1234567));
        assert!(!is_valid_wal_seg_size(3 * 1024 * 1024));
    }

    #[test]
    fn wal_file_name_matches_xlog_segment_math() {
        let seg = 16 * 1024 * 1024;
        assert_eq!(wal_file_name(0, 1, seg), "000000010000000000000000");
        assert_eq!(
            wal_file_name(0x1_0000_0028, 7, seg),
            "000000070000000100000000"
        );
        assert_eq!(wal_file_name(0, 1, 0), "???");
        assert_eq!(wal_file_name(0, 1, -5), "???");
        /* Invalid positive sizes still format like C (division by size). */
        assert_eq!(wal_file_name(100, 1, 1), "000000010000000000000064");
    }
}
