//! C: src/bin/pg_checksums/pg_checksums.c (PostgreSQL 18.6) — checks, enables
//! or disables page-level checksums for an offline cluster.
//!
//! Ported frontend behavior: getopt_long-compatible option handling
//! (`-c/--check`, `-d/--disable`, `-e/--enable`, `-D/--pgdata`,
//! `-f/--filenode`, `-N/--no-sync`, `-P/--progress`, `--sync-method`,
//! `-v/--verbose`, plus the early `-V/--version` and `-?/--help` forms),
//! control-file validation through `controldata_utils::get_controlfile`,
//! the "cluster must be shut down" state check (no lock file is created,
//! matching C), recursive scan of `global/`, `base/` and `pg_tblspc/`, page
//! checksum verification/rewrite, progress/verbose logging, control-file
//! update for `--enable`/`--disable`, and the PG18 summary output and exit
//! codes.
//!
//! Declared pgrust difference for crash-stopped standby copies: read-only
//! `--check` (including `--wal-dir` checks) also accepts
//! `DB_IN_ARCHIVE_RECOVERY` (a standby killed before it could record a clean
//! shutdown state), with a warning that the copy has no clean-shutdown
//! guarantee. Every checksum/columnar/WALGEN/WAL check still runs, and
//! publisher status for recovery states stays fail-closed for in-progress
//! transactions. Mutating modes (`--enable`, `--disable`, `--repair-walgen`)
//! still require `DB_SHUTDOWNED` or `DB_SHUTDOWNED_IN_RECOVERY`.
//!
//! pgrust implementation notes:
//! - `--check` is strictly read-only. `--enable` rewrites only page headers
//!   whose `pd_checksum` differs from the computed checksum; `--disable`
//!   updates only the control file (the C tool also leaves page checksums
//!   intact, since the checksum version field disables their use).
//! - `--sync-method=syncfs` is rejected with the same message as a
//!   PostgreSQL build without `HAVE_SYNCFS`; `fsync` (the default) walks and
//!   fsyncs the data directory like `sync_pgdata(..., true)`.
//! - pgrust `pgrcolumnar` per-table directories (`pgrc_<relfilenumber>` and
//!   temporary `pgrc_t<procno>_<relfilenumber>`) store columnar manifests,
//!   parts, sidecars, and row-ID state, not fixed-size heap pages. During
//!   `--check`, each completed columnar format file is validated read-only
//!   through `pgrc_format`'s own decoders and CRC chains (see `columnar.rs`);
//!   writer staging/auxiliary files without a completed CRC are recognized
//!   and skipped. `--enable`/`--disable` never touch columnar files, and
//!   heap/index relation files retain the exact PostgreSQL page-size and
//!   checksum validation below. A v0.3 columnar segment main-fork file
//!   (first 8 bytes equal to its `V1_MAGIC`) is detected explicitly and
//!   refused (v0.3 columnar data requires dump/restore with the v0.3 binary).
//! - No unsafe code or libc calls are used; OS error text is derived from
//!   `std::io::Error` with Rust's ` (os error N)` suffix removed.

mod binding;
mod columnar;
mod repair;
mod wal;
mod walgen;
mod xact;

use std::collections::BTreeMap;
use std::fs::{File, OpenOptions};
use std::io::{self, IsTerminal, Read, Seek, SeekFrom, Write};
use std::time::{SystemTime, UNIX_EPOCH};

use controldata_utils::{
    DB_IN_ARCHIVE_RECOVERY, DB_SHUTDOWNED, DB_SHUTDOWNED_IN_RECOVERY, PG_CONTROL_VERSION,
};
use pgrc_format::spool::{
    parse_archive_name, parse_pending_name, parse_spool_name, pending_name, SPOOL_DIR,
};
use types_core::BLCKSZ;

/// The pg_checksums version whose behavior this port tracks.
pub const PG_CHECKSUMS_VERSION: &str = "18.6";

const PROGNAME: &str = "pg_checksums";
const PG_DATA_CHECKSUM_VERSION: u32 = 1;
// types_storage::RELSEG_SIZE = 1 GiB / BLCKSZ (with --with-segsize=1 default).
const RELSEG_SIZE: u32 = (1024 * 1024 * 1024) / BLCKSZ as u32;

// common/relpath.h / common/file_utils.h constants for PostgreSQL 18.6.
const PG_TBLSPC_DIR: &str = "pg_tblspc";
const TABLESPACE_VERSION_DIRECTORY: &str = "PG_18_202506291";
const PG_TEMP_FILE_PREFIX: &str = "pgsql_tmp";
/// D4853: the 8-byte magic at the start of a v0.3.x pgrcolumnar segment
/// main-fork file (`V1_MAGIC` in `pgrc_am::dirpath`, stored little-endian).
const PGRC_V03_V1_MAGIC: [u8; 8] = 0x6362_7374_6f72_6531u64.to_le_bytes();

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Mode {
    Check,
    Disable,
    Enable,
    RepairWalgen,
}

#[derive(Default)]
struct Stats {
    files_scanned: i64,
    files_written: i64,
    blocks_scanned: i64,
    blocks_written: i64,
    badblocks: i64,
    columnar_files_scanned: i64,
    columnar_files_skipped: i64,
    bad_columnar: i64,
    saw_columnar: bool,
    archive_files_scanned: i64,
    archive_files_skipped: i64,
    bad_archive: i64,
    saw_archive: bool,
    wal_refs: i64,
    wal_refs_bound: i64,
    wal_refs_missing: i64,
    bad_wal_refs: i64,
    saw_wal: bool,
    wal_gen_records: i64,
    wal_gen_bound: i64,
    wal_gen_missing: i64,
    wal_zero_segments_skipped: i64,
    wal_gen_aborted_ignored: i64,
    bad_wal_generations: i64,
    bad_wal_xacts: i64,
    saw_wal_generations: bool,
    manifest_table_bindings: i64,
    archive_manifest_bindings: i64,
    bad_manifest_bindings: i64,
    saw_manifest_binding: bool,
    total_size: i64,
    current_size: i64,
    last_progress_report: i64,
}

struct Context {
    mode: Mode,
    only_filenode: Option<String>,
    showprogress: bool,
    verbose: bool,
    data_checksum_version: u32,
    stats: Stats,
    manifest_binding_requested: bool,
    tables: Vec<binding::TableBinding>,
}

struct ParsedOptions {
    pgdata: Option<String>,
    mode: Mode,
    only_filenode: Option<String>,
    do_sync: bool,
    showprogress: bool,
    verbose: bool,
    pgrc_archives: Vec<String>,
    pgrc_spools: Vec<String>,
    wal_dirs: Vec<String>,
    operands: Vec<String>,
}

fn flush_stdout() {
    let _ = io::stdout().flush();
}

fn log_error(msg: &str) {
    flush_stdout();
    eprintln!("{PROGNAME}: error: {msg}");
}

fn log_error_detail(msg: &str) {
    flush_stdout();
    eprintln!("{PROGNAME}: detail: {msg}");
}

fn log_error_hint(msg: &str) {
    flush_stdout();
    eprintln!("{PROGNAME}: hint: {msg}");
}

fn log_info(msg: &str) {
    flush_stdout();
    eprintln!("{PROGNAME}: {msg}");
}

fn usage_hint() {
    log_error_hint(&format!("Try \"{PROGNAME} --help\" for more information."));
}

/// C: pg_fatal — log the error and exit(1).
fn pg_fatal(msg: &str) -> ! {
    log_error(msg);
    std::process::exit(1);
}

/// C: %m — strerror(errno) without Rust's " (os error N)" suffix.
fn os_error(e: &io::Error) -> String {
    let s = e.to_string();
    if let Some(idx) = s.rfind(" (os error ") {
        if s.ends_with(')') {
            return s[..idx].to_string();
        }
    }
    s
}

fn usage() {
    print!(
        r#"{PROGNAME} enables, disables, or verifies data checksums in a PostgreSQL database cluster.

Usage:
  {PROGNAME} [OPTION]... [DATADIR]

Options:
 [-D, --pgdata=]DATADIR    data directory
  -c, --check              check data checksums (default)
  -d, --disable            disable data checksums
  -e, --enable             enable data checksums
  -f, --filenode=FILENODE  check only relation with specified filenode
      --pgrc-archive=DIR   check archived pgrcolumnar parts under DIR (repeatable)
      --pgrc-spool=DIR     check pgrcolumnar spool entries under DIR (repeatable)
      --wal-dir=DIR        bind pgrcolumnar archive/spool files to FILE_REF
                           WAL records under DIR (repeatable)
      --repair-walgen      rebuild missing/corrupt/stale WALGEN stamps only
                           when provably matching manifests/WAL (offline;
                           requires --wal-dir and a shut-down cluster)
  -N, --no-sync            do not wait for changes to be written safely to disk
  -P, --progress           show progress information
  -v, --verbose            output verbose messages
  -V, --version            output version information, then exit
  -?, --help               show this help, then exit

If no data directory (DATADIR) is specified, the environment variable PGDATA
is used. --check also validates PGDATA/pg_pgrc_spool when that directory exists;
--pgrc-archive/--pgrc-spool are read-only and only valid with --check;
--wal-dir is read-only with --check and is also accepted with --repair-walgen.

Report bugs to <pgsql-bugs@lists.postgresql.org>.
PostgreSQL home page: <https://www.postgresql.org/>
"#
    );
}

/// C: skipfile (the list is kept in sync with basebackup.c includes).
fn skipfile(name: &str) -> bool {
    const SKIP: [(&str, bool); 4] = [
        ("pg_control", false),
        ("pg_filenode.map", false),
        ("pg_internal.init", true),
        ("PG_VERSION", false),
    ];
    for (skip, match_prefix) in SKIP {
        if match_prefix {
            if name.starts_with(skip) {
                return true;
            }
        } else if name == skip {
            return true;
        }
    }
    false
}

/// Parse a pgrcolumnar per-table directory name: `(None, n)` for `pgrc_<n>`
/// or `(Some(procno), n)` for temporary `pgrc_t<procno>_<n>`. Mirrors
/// `pgrc_format::dirlayout::parse_table_dir_name` (strict canonical decimal
/// numbers, no leading zeroes) with the same flat directory vocabulary:
/// columnar manifests, parts, sidecars, and row-ID state rather than 8 KiB
/// heap pages.
pub(crate) fn parse_pgrcolumnar_table_dir(name: &str) -> Option<(Option<u32>, u64)> {
    fn decimal_u64(s: &str) -> Option<u64> {
        if s.is_empty() || (s.len() > 1 && s.starts_with('0')) {
            return None;
        }
        if !s.bytes().all(|b| b.is_ascii_digit()) {
            return None;
        }
        s.parse().ok()
    }
    let rest = name.strip_prefix("pgrc_")?;
    if let Some(temp) = rest.strip_prefix('t') {
        let (procno, relfilenumber) = temp.split_once('_')?;
        let procno = decimal_u64(procno).and_then(|v| u32::try_from(v).ok())?;
        let relfilenumber = decimal_u64(relfilenumber)?;
        Some((Some(procno), relfilenumber))
    } else {
        Some((None, decimal_u64(rest)?))
    }
}

/// True if `name` is a pgrcolumnar per-table directory: `pgrc_<n>` for a
/// permanent relation or `pgrc_t<procno>_<n>` for a temporary relation.
#[cfg(test)]
fn is_pgrcolumnar_table_dir(name: &str) -> bool {
    parse_pgrcolumnar_table_dir(name).is_some()
}

/// C atoi() enough for relation segment suffixes (leading whitespace, optional
/// sign, digits, int truncation).
fn c_atoi(s: &str) -> i32 {
    let b = s.as_bytes();
    let mut i = 0usize;
    while i < b.len() && b[i].is_ascii_whitespace() {
        i += 1;
    }
    let mut neg = false;
    if i < b.len() && (b[i] == b'+' || b[i] == b'-') {
        neg = b[i] == b'-';
        i += 1;
    }
    let mut val: i64 = 0;
    while i < b.len() && b[i].is_ascii_digit() {
        val = val.wrapping_mul(10).wrapping_add(i64::from(b[i] - b'0'));
        i += 1;
    }
    let signed = if neg { -val } else { val };
    signed as i32
}

enum IntParse {
    Ok,
    Invalid,
    OutOfRange,
}

/// C: option_parse_int(str, ..., 0, INT_MAX) with strtoint (strtol) semantics.
fn parse_option_int(s: &str) -> IntParse {
    let trimmed = s.trim_start_matches(|c: char| c.is_ascii_whitespace());
    if trimmed.is_empty() {
        // strtol("") -> 0 with endptr at the terminator; trailing whitespace
        // was already skipped by trim_start_matches.
        return IntParse::Ok;
    }
    let b = trimmed.as_bytes();
    let mut i = 0usize;
    let mut neg = false;
    if b[i] == b'+' || b[i] == b'-' {
        neg = b[i] == b'-';
        i += 1;
    }
    let digits_start = i;
    let mut val: i128 = 0;
    let mut overflow = false;
    while i < b.len() && b[i].is_ascii_digit() {
        let d = i128::from(b[i] - b'0');
        val = match val.checked_mul(10).and_then(|v| v.checked_add(d)) {
            Some(v) => v,
            None => {
                overflow = true;
                0
            }
        };
        i += 1;
    }
    if i == digits_start {
        return IntParse::Invalid;
    }
    let mut j = i;
    while j < b.len() && b[j].is_ascii_whitespace() {
        j += 1;
    }
    if j != b.len() {
        return IntParse::Invalid;
    }
    if overflow {
        return IntParse::OutOfRange;
    }
    let signed = if neg { -val } else { val };
    if signed < 0 || signed > i128::from(i32::MAX) {
        IntParse::OutOfRange
    } else if i32::try_from(signed).is_ok() {
        IntParse::Ok
    } else {
        IntParse::OutOfRange
    }
}

/// C: option_parse_int(optarg, "-f/--filenode", 0, INT_MAX, NULL).
fn parse_filenode(optarg: &str) -> String {
    match parse_option_int(optarg) {
        IntParse::Ok => optarg.to_string(),
        IntParse::Invalid => {
            log_error(&format!(
                "invalid value \"{optarg}\" for option -f/--filenode"
            ));
            std::process::exit(1);
        }
        IntParse::OutOfRange => {
            log_error(&format!("-f/--filenode must be in range 0..{}", i32::MAX));
            std::process::exit(1);
        }
    }
}

/// C: parse_sync_method. This build has no syncfs implementation, matching a
/// PostgreSQL build configured without HAVE_SYNCFS.
fn parse_sync_method(optarg: &str) -> bool {
    if optarg == "fsync" {
        true
    } else if optarg == "syncfs" {
        log_error("this build does not support sync method \"syncfs\"");
        false
    } else {
        log_error(&format!("unrecognized sync method: {optarg}"));
        false
    }
}

fn option_requires_argument(long: &str) -> ! {
    eprintln!("{PROGNAME}: option '--{long}' requires an argument");
    usage_hint();
    std::process::exit(1);
}

fn reject_inline_value(name: &str, inline: &Option<String>) {
    if inline.is_some() {
        eprintln!("{PROGNAME}: option '--{name}' doesn't allow an argument");
        usage_hint();
        std::process::exit(1);
    }
}

/// C: getopt_long(argc, argv, "cdD:ef:NPv", long_options) with GNU
/// permutation. Early `--help`/`--version` is handled by the caller using
/// argv[1] only, matching C (they are not in long_options).
fn parse_options(args: &[String]) -> ParsedOptions {
    let mut opt = ParsedOptions {
        pgdata: None,
        mode: Mode::Check,
        only_filenode: None,
        do_sync: true,
        showprogress: false,
        verbose: false,
        pgrc_archives: Vec::new(),
        pgrc_spools: Vec::new(),
        wal_dirs: Vec::new(),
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

        if let Some(long_arg) = arg.strip_prefix("--") {
            let (name, inline_val) = match long_arg.split_once('=') {
                Some((n, v)) => (n, Some(v.to_string())),
                None => (long_arg, None),
            };
            match name {
                "check" => {
                    reject_inline_value(name, &inline_val);
                    opt.mode = Mode::Check;
                }
                "disable" => {
                    reject_inline_value(name, &inline_val);
                    opt.mode = Mode::Disable;
                }
                "enable" => {
                    reject_inline_value(name, &inline_val);
                    opt.mode = Mode::Enable;
                }
                "repair-walgen" => {
                    reject_inline_value(name, &inline_val);
                    opt.mode = Mode::RepairWalgen;
                }
                "no-sync" => {
                    reject_inline_value(name, &inline_val);
                    opt.do_sync = false;
                }
                "progress" => {
                    reject_inline_value(name, &inline_val);
                    opt.showprogress = true;
                }
                "verbose" => {
                    reject_inline_value(name, &inline_val);
                    opt.verbose = true;
                }
                "pgdata" => {
                    let value = if let Some(v) = inline_val {
                        v
                    } else {
                        i += 1;
                        if i >= args.len() {
                            option_requires_argument(name);
                        }
                        args[i].clone()
                    };
                    opt.pgdata = Some(value);
                }
                "filenode" => {
                    let value = if let Some(v) = inline_val {
                        v
                    } else {
                        i += 1;
                        if i >= args.len() {
                            option_requires_argument(name);
                        }
                        args[i].clone()
                    };
                    opt.only_filenode = Some(parse_filenode(&value));
                }
                "sync-method" => {
                    let value = if let Some(v) = inline_val {
                        v
                    } else {
                        i += 1;
                        if i >= args.len() {
                            option_requires_argument(name);
                        }
                        args[i].clone()
                    };
                    if !parse_sync_method(&value) {
                        std::process::exit(1);
                    }
                }
                "pgrc-archive" | "pgrc-spool" | "wal-dir" => {
                    let value = if let Some(v) = inline_val {
                        v
                    } else {
                        i += 1;
                        if i >= args.len() {
                            option_requires_argument(name);
                        }
                        args[i].clone()
                    };
                    match name {
                        "pgrc-archive" => opt.pgrc_archives.push(value),
                        "pgrc-spool" => opt.pgrc_spools.push(value),
                        _ => opt.wal_dirs.push(value),
                    }
                }
                _ => {
                    eprintln!("{PROGNAME}: unrecognized option '--{long_arg}'");
                    usage_hint();
                    std::process::exit(1);
                }
            }
            i += 1;
            continue;
        }

        /* Short options, possibly bundled; D and f consume the rest of the
         * argument or the next argv element. */
        let bytes = arg.as_bytes();
        let mut pos = 1usize;
        while pos < bytes.len() {
            let c = bytes[pos] as char;
            match bytes[pos] {
                b'c' => opt.mode = Mode::Check,
                b'd' => opt.mode = Mode::Disable,
                b'e' => opt.mode = Mode::Enable,
                b'N' => opt.do_sync = false,
                b'P' => opt.showprogress = true,
                b'v' => opt.verbose = true,
                b'D' | b'f' => {
                    let rest = &arg[pos + 1..];
                    let value = if !rest.is_empty() {
                        rest.to_string()
                    } else {
                        i += 1;
                        if i >= args.len() {
                            eprintln!("{PROGNAME}: option requires an argument -- '{c}'");
                            usage_hint();
                            std::process::exit(1);
                        }
                        args[i].clone()
                    };
                    if bytes[pos] == b'D' {
                        opt.pgdata = Some(value);
                    } else {
                        opt.only_filenode = Some(parse_filenode(&value));
                    }
                    break;
                }
                _ => {
                    eprintln!("{PROGNAME}: invalid option -- '{c}'");
                    usage_hint();
                    std::process::exit(1);
                }
            }
            pos += 1;
        }
        i += 1;
    }

    opt
}

// pg_checksum_page (storage/checksum_impl.h via pageinspect's rawpage.rs):
// FNV-1a-derived block checksum with pd_checksum treated as zero.
fn pg_checksum_page(page: &[u8], blkno: u32) -> u16 {
    const N_SUMS: usize = 32;
    const FNV_PRIME: u32 = 16777619;
    const CHECKSUM_BASE_OFFSETS: [u32; N_SUMS] = [
        0x5B1F36E9, 0xB8525960, 0x02AB50AA, 0x1DE66D2A, 0x79FF467A, 0x9BB9F8A3, 0x217E7CD2,
        0x83E13D2C, 0xF8D4474F, 0xE39EB970, 0x42C6AE16, 0x993216FA, 0x7B093B5D, 0x98DAFF3C,
        0xF718902A, 0x0B1C9CDB, 0xE58F764B, 0x187636BC, 0x5D7B3BB1, 0xE73DE7DE, 0x92BEC979,
        0xCCA6C0B2, 0x304A0979, 0x85AA43D4, 0x783125BB, 0x6CA8EAA2, 0xE407EAC6, 0x4B5CFC3E,
        0x9FBF8C76, 0x15CA20BE, 0xF2CA9FD3, 0x959BD756,
    ];
    #[inline(always)]
    fn comp(sum: &mut u32, value: u32) {
        let tmp = *sum ^ value;
        *sum = tmp.wrapping_mul(FNV_PRIME) ^ (tmp >> 17);
    }
    debug_assert_eq!(page.len(), BLCKSZ);
    let mut sums = CHECKSUM_BASE_OFFSETS;
    let rows = BLCKSZ / (4 * N_SUMS);
    for row in 0..rows {
        for (lane, sum) in sums.iter_mut().enumerate() {
            let off = (row * N_SUMS + lane) * 4;
            // pd_checksum (bytes 8..10) is computed as zero.
            let v = if off == 8 {
                u32::from_ne_bytes([0, 0, page[10], page[11]])
            } else {
                u32::from_ne_bytes(page[off..off + 4].try_into().unwrap_or([0; 4]))
            };
            comp(sum, v);
        }
    }
    for _ in 0..2 {
        for sum in sums.iter_mut() {
            comp(sum, 0);
        }
    }
    let mut checksum: u32 = sums.into_iter().fold(0, |a, s| a ^ s);
    checksum ^= blkno;
    (checksum % 65535 + 1) as u16
}

/// C: PageIsNew — pd_upper == 0 (offset 14..16 in PageHeaderData).
fn page_is_new(page: &[u8]) -> bool {
    u16::from_ne_bytes([page[14], page[15]]) == 0
}

/// C: header->pd_checksum (offset 8..10 in PageHeaderData).
fn page_checksum(page: &[u8]) -> u16 {
    u16::from_ne_bytes([page[8], page[9]])
}

fn set_page_checksum(page: &mut [u8], csum: u16) {
    page[8..10].copy_from_slice(&csum.to_ne_bytes());
}

/// C: progress_report — at most once per second, final report always prints.
fn progress_report(stats: &mut Stats, finished: bool) {
    let now = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0);
    if now == stats.last_progress_report && !finished {
        return;
    }
    stats.last_progress_report = now;
    if stats.current_size > stats.total_size {
        stats.total_size = stats.current_size;
    }
    let percent = if stats.total_size != 0 {
        (stats.current_size * 100 / stats.total_size) as i32
    } else {
        0
    };
    let terminal = io::stderr().is_terminal();
    let term = if !finished && terminal { '\r' } else { '\n' };
    let mut err = io::stderr();
    let _ = write!(
        err,
        "{}/{} MB ({}%) computed{}",
        stats.current_size / (1024 * 1024),
        stats.total_size / (1024 * 1024),
        percent,
        term
    );
}

/// Fill one block from `file`; returns bytes read (0 at EOF, < BLCKSZ for a
/// partial tail). Read errors are fatal with C's message.
fn read_block(file: &mut File, buf: &mut [u8; BLCKSZ], fn_path: &str, blockno: u32) -> usize {
    let mut total = 0usize;
    while total < BLCKSZ {
        match file.read(&mut buf[total..]) {
            Ok(0) => break,
            Ok(n) => total += n,
            Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
            Err(e) => pg_fatal(&format!(
                "could not read block {blockno} in file \"{fn_path}\": {}",
                os_error(&e)
            )),
        }
    }
    total
}

fn write_block(file: &mut File, buf: &[u8; BLCKSZ], fn_path: &str, blockno: u32) {
    let mut written = 0usize;
    while written < BLCKSZ {
        match file.write(&buf[written..]) {
            Ok(0) => pg_fatal(&format!(
                "could not write block {blockno} in file \"{fn_path}\": wrote {written} of {BLCKSZ}"
            )),
            Ok(n) => written += n,
            Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
            Err(e) => pg_fatal(&format!(
                "could not write block {blockno} in file \"{fn_path}\": {}",
                os_error(&e)
            )),
        }
    }
}

/// C: scan_file — verify (and for --enable rewrite) checksums in one relation
/// file, with checksum block number mixed with segmentno * RELSEG_SIZE.
fn scan_file(ctx: &mut Context, fn_path: &str, segmentno: i32) {
    let mut file = if ctx.mode == Mode::Enable {
        match OpenOptions::new().read(true).write(true).open(fn_path) {
            Ok(f) => f,
            Err(e) => pg_fatal(&format!(
                "could not open file \"{fn_path}\": {}",
                os_error(&e)
            )),
        }
    } else {
        match File::open(fn_path) {
            Ok(f) => f,
            Err(e) => pg_fatal(&format!(
                "could not open file \"{fn_path}\": {}",
                os_error(&e)
            )),
        }
    };

    ctx.stats.files_scanned += 1;
    let mut buf = [0u8; BLCKSZ];
    let mut blockno: u32 = 0;
    let mut blocks_written_in_file: i64 = 0;

    loop {
        let r = read_block(&mut file, &mut buf, fn_path, blockno);
        if r == 0 {
            break;
        }
        if r >= PGRC_V03_V1_MAGIC.len() && buf[..PGRC_V03_V1_MAGIC.len()] == PGRC_V03_V1_MAGIC {
            let msg = format!(
                "file \"{fn_path}\" is a pgrcolumnar v0.3 segment file (V1_MAGIC); v0.3 columnar data is not readable by this version and requires dump/restore with the v0.3 binary"
            );
            if ctx.mode == Mode::Check {
                log_error(&msg);
                ctx.stats.saw_columnar = true;
                ctx.stats.columnar_files_scanned += 1;
                ctx.stats.bad_columnar += 1;
                return;
            }
            pg_fatal(&msg);
        }
        if r != BLCKSZ {
            pg_fatal(&format!(
                "could not read block {blockno} in file \"{fn_path}\": read {r} of {BLCKSZ}"
            ));
        }
        ctx.stats.blocks_scanned += 1;
        ctx.stats.current_size += r as i64;

        let mut skip_progress = false;
        if page_is_new(&buf) {
            skip_progress = true;
        } else {
            let blkno = blockno.wrapping_add((segmentno as u32).wrapping_mul(RELSEG_SIZE));
            let csum = pg_checksum_page(&buf, blkno);
            match ctx.mode {
                Mode::Check => {
                    let stored = page_checksum(&buf);
                    if csum != stored {
                        if ctx.data_checksum_version == PG_DATA_CHECKSUM_VERSION {
                            log_error(&format!(
                                "checksum verification failed in file \"{fn_path}\", block {blockno}: calculated checksum {csum:X} but block contains {stored:X}"
                            ));
                        }
                        ctx.stats.badblocks += 1;
                    }
                }
                Mode::Enable => {
                    if page_checksum(&buf) == csum {
                        skip_progress = true;
                    } else {
                        blocks_written_in_file += 1;
                        set_page_checksum(&mut buf, csum);
                        if let Err(e) = file.seek(SeekFrom::Current(-(BLCKSZ as i64))) {
                            pg_fatal(&format!(
                                "seek failed for block {blockno} in file \"{fn_path}\": {}",
                                os_error(&e)
                            ));
                        }
                        write_block(&mut file, &buf, fn_path, blockno);
                    }
                }
                Mode::Disable | Mode::RepairWalgen => {}
            }
        }

        if ctx.showprogress && !skip_progress {
            progress_report(&mut ctx.stats, false);
        }
        blockno = blockno.wrapping_add(1);
    }

    if ctx.verbose {
        match ctx.mode {
            Mode::Check => log_info(&format!("checksums verified in file \"{fn_path}\"")),
            Mode::Enable => log_info(&format!("checksums enabled in file \"{fn_path}\"")),
            Mode::Disable | Mode::RepairWalgen => {}
        }
    }

    if blocks_written_in_file > 0 {
        ctx.stats.files_written += 1;
        ctx.stats.blocks_written += blocks_written_in_file;
    }
}

fn read_checked_file(path: &str) -> Vec<u8> {
    match File::open(path).and_then(|mut f| {
        let mut b = Vec::new();
        f.read_to_end(&mut b)?;
        Ok(b)
    }) {
        Ok(b) => b,
        Err(e) => pg_fatal(&format!("could not read file \"{path}\": {}", os_error(&e))),
    }
}

/// Recursively collect recognized archived columnar part names
/// (`<24-hex-segment>.<8-hex-offset>.pgrc`, the archive names the spool
/// archiver writes) under `dir_path`. Non-columnar files (WAL segments,
/// history/backup files, arbitrary files) and symlinks are ignored.
fn collect_pgrc_archive_files(dir_path: &str, out: &mut Vec<(String, u64)>) {
    let entries = match std::fs::read_dir(dir_path) {
        Ok(d) => d,
        Err(e) => pg_fatal(&format!(
            "could not open directory \"{dir_path}\": {}",
            os_error(&e)
        )),
    };
    for entry_res in entries {
        let entry = match entry_res {
            Ok(e) => e,
            Err(e) => pg_fatal(&format!(
                "could not read directory \"{dir_path}\": {}",
                os_error(&e)
            )),
        };
        let os_name = entry.file_name();
        let name = os_name.to_string_lossy().into_owned();
        if name == "." || name == ".." || name == ".DS_Store" {
            continue;
        }
        let path = format!("{dir_path}/{name}");
        let meta = match std::fs::symlink_metadata(&path) {
            Ok(m) => m,
            Err(e) => pg_fatal(&format!("could not stat file \"{path}\": {}", os_error(&e))),
        };
        let ft = meta.file_type();
        if ft.is_dir() {
            collect_pgrc_archive_files(&path, out);
        } else if ft.is_file() && parse_archive_name(&name).is_some() {
            out.push((path, meta.len()));
        }
    }
}

/// Validate archived pgrcolumnar parts (`*.pgrc` archive names) read-only.
/// Returns the total size of candidate files for `--progress`.
fn scan_pgrc_archive_dir(ctx: &mut Context, dir_path: &str, sizeonly: bool) -> i64 {
    let mut files: Vec<(String, u64)> = Vec::new();
    collect_pgrc_archive_files(dir_path, &mut files);
    files.sort_by(|a, b| a.0.cmp(&b.0));
    if sizeonly {
        return files.iter().map(|(_, len)| *len as i64).sum();
    }
    let mut total: i64 = 0;
    for (path, _size) in files {
        let bytes = read_checked_file(&path);
        let len = bytes.len() as i64;
        ctx.stats.current_size += len;
        total += len;
        match columnar::validate_archived_content(&bytes) {
            Ok(columnar::FileCheck::Verified(kind)) => {
                ctx.stats.archive_files_scanned += 1;
                if ctx.verbose {
                    log_info(&format!(
                        "columnar archive file \"{path}\" verified ({kind})"
                    ));
                }
                if ctx.stats.saw_manifest_binding {
                    match binding::bind_archived_to_tables(&ctx.tables, kind, &bytes) {
                        Ok(desc) => {
                            ctx.stats.archive_manifest_bindings += 1;
                            if ctx.verbose {
                                log_info(&format!(
                                    "columnar archive file \"{path}\" bound to {desc}"
                                ));
                            }
                        }
                        Err(msg) => {
                            ctx.stats.bad_manifest_bindings += 1;
                            log_error(&format!(
                                "columnar archive file \"{path}\" is not bound to the live manifest generation chain: {msg}"
                            ));
                        }
                    }
                }
            }
            Ok(columnar::FileCheck::Skipped(reason)) => {
                ctx.stats.archive_files_skipped += 1;
                if ctx.verbose {
                    log_info(&format!(
                        "columnar archive file \"{path}\" skipped ({reason})"
                    ));
                }
            }
            Err(msg) => {
                ctx.stats.archive_files_scanned += 1;
                ctx.stats.bad_archive += 1;
                log_error(&format!(
                    "columnar archive file \"{path}\" failed integrity check: {msg}"
                ));
            }
        }
        if ctx.showprogress {
            progress_report(&mut ctx.stats, false);
        }
    }
    total
}

enum SpoolEntry<'a> {
    Final,
    Pending(&'a str),
    Recv,
    Aux,
}

fn classify_spool_entry(name: &str) -> SpoolEntry<'_> {
    if parse_spool_name(name).is_some() {
        return SpoolEntry::Final;
    }
    if let Some((_, inner)) = parse_pending_name(name) {
        return SpoolEntry::Pending(inner);
    }
    if name
        .strip_suffix(".recv")
        .is_some_and(|stem| parse_spool_name(stem).is_some())
    {
        return SpoolEntry::Recv;
    }
    SpoolEntry::Aux
}

/// Validate pgrcolumnar spool entries (`<16-hex LSN>` final links,
/// `pending-<spc>-<db>-<rel>-<file>` links, in-progress `.recv` staging files
/// skipped) read-only. Returns candidate bytes for `--progress`.
fn scan_pgrc_spool_dir(ctx: &mut Context, dir_path: &str, sizeonly: bool) -> i64 {
    let entries = match std::fs::read_dir(dir_path) {
        Ok(d) => d,
        Err(e) => pg_fatal(&format!(
            "could not open directory \"{dir_path}\": {}",
            os_error(&e)
        )),
    };
    let mut files: Vec<(String, u64)> = Vec::new();
    for entry_res in entries {
        let entry = match entry_res {
            Ok(e) => e,
            Err(e) => pg_fatal(&format!(
                "could not read directory \"{dir_path}\": {}",
                os_error(&e)
            )),
        };
        let os_name = entry.file_name();
        let name = os_name.to_string_lossy().into_owned();
        if name == "." || name == ".." || name == ".DS_Store" {
            continue;
        }
        let path = format!("{dir_path}/{name}");
        let meta = match std::fs::symlink_metadata(&path) {
            Ok(m) => m,
            Err(e) => pg_fatal(&format!("could not stat file \"{path}\": {}", os_error(&e))),
        };
        if meta.file_type().is_file() {
            files.push((name, meta.len()));
        }
    }
    files.sort_by(|a, b| a.0.cmp(&b.0));
    if sizeonly {
        return files
            .iter()
            .filter(|(name, _)| {
                matches!(
                    classify_spool_entry(name),
                    SpoolEntry::Final | SpoolEntry::Pending(_)
                )
            })
            .map(|(_, len)| *len as i64)
            .sum();
    }
    let mut total: i64 = 0;
    for (name, _size) in files {
        let path = format!("{dir_path}/{name}");
        let entry = classify_spool_entry(&name);
        match &entry {
            SpoolEntry::Recv => {
                ctx.stats.archive_files_skipped += 1;
                if ctx.verbose {
                    log_info(&format!(
                        "columnar spool file \"{path}\" skipped (in-progress receive file)"
                    ));
                }
                continue;
            }
            SpoolEntry::Aux => {
                ctx.stats.archive_files_skipped += 1;
                if ctx.verbose {
                    log_info(&format!(
                        "columnar spool file \"{path}\" skipped (unrecognized auxiliary file)"
                    ));
                }
                continue;
            }
            SpoolEntry::Final | SpoolEntry::Pending(_) => {}
        }
        let bytes = read_checked_file(&path);
        let len = bytes.len() as i64;
        ctx.stats.current_size += len;
        total += len;
        let result = match &entry {
            SpoolEntry::Pending(inner) => columnar::validate_named_archived_file(inner, &bytes),
            SpoolEntry::Final => columnar::validate_archived_content(&bytes),
            SpoolEntry::Recv | SpoolEntry::Aux => {
                Ok(columnar::FileCheck::Skipped("unrecognized auxiliary file"))
            }
        };
        match result {
            Ok(columnar::FileCheck::Verified(kind)) => {
                ctx.stats.archive_files_scanned += 1;
                if ctx.verbose {
                    log_info(&format!("columnar spool file \"{path}\" verified ({kind})"));
                }
                if ctx.stats.saw_manifest_binding {
                    match binding::bind_archived_to_tables(&ctx.tables, kind, &bytes) {
                        Ok(desc) => {
                            ctx.stats.archive_manifest_bindings += 1;
                            if ctx.verbose {
                                log_info(&format!(
                                    "columnar spool file \"{path}\" bound to {desc}"
                                ));
                            }
                        }
                        Err(msg) => {
                            ctx.stats.bad_manifest_bindings += 1;
                            log_error(&format!(
                                "columnar spool file \"{path}\" is not bound to the live manifest generation chain: {msg}"
                            ));
                        }
                    }
                }
            }
            Ok(columnar::FileCheck::Skipped(reason)) => {
                ctx.stats.archive_files_skipped += 1;
                if ctx.verbose {
                    log_info(&format!(
                        "columnar spool file \"{path}\" skipped ({reason})"
                    ));
                }
            }
            Err(msg) => {
                ctx.stats.archive_files_scanned += 1;
                ctx.stats.bad_archive += 1;
                log_error(&format!(
                    "columnar spool file \"{path}\" failed integrity check: {msg}"
                ));
            }
        }
        if ctx.showprogress {
            progress_report(&mut ctx.stats, false);
        }
    }
    total
}

/// Archive files under the provided archive directories, keyed by archive
/// basename (`<24-hex-segment>.<8-hex-offset>.pgrc`). Nested subdirectories are
/// included, matching `scan_pgrc_archive_dir`.
fn archive_candidate_map(dirs: &[String]) -> BTreeMap<String, Vec<String>> {
    let mut files: Vec<(String, u64)> = Vec::new();
    for dir in dirs {
        collect_pgrc_archive_files(dir, &mut files);
    }
    let mut map: BTreeMap<String, Vec<String>> = BTreeMap::new();
    for (path, _len) in files {
        let base = path.rsplit('/').next().unwrap_or(path.as_str()).to_string();
        map.entry(base).or_default().push(path);
    }
    map
}

struct SpoolCandidateMap {
    final_entries: BTreeMap<u64, Vec<String>>,
    pending_entries: BTreeMap<String, Vec<String>>,
}

/// Final (`<16-hex LSN>`) and pending (`pending-...`) spool entry paths under
/// the provided spool directories, top-level files only like
/// `scan_pgrc_spool_dir`. `.recv`/auxiliary names are ignored.
fn spool_candidate_map(dirs: &[String]) -> SpoolCandidateMap {
    let mut map = SpoolCandidateMap {
        final_entries: BTreeMap::new(),
        pending_entries: BTreeMap::new(),
    };
    for dir in dirs {
        let entries = match std::fs::read_dir(dir) {
            Ok(d) => d,
            Err(e) => pg_fatal(&format!(
                "could not open directory \"{dir}\": {}",
                os_error(&e)
            )),
        };
        for entry_res in entries {
            let entry = match entry_res {
                Ok(e) => e,
                Err(e) => pg_fatal(&format!(
                    "could not read directory \"{dir}\": {}",
                    os_error(&e)
                )),
            };
            let name = entry.file_name().to_string_lossy().into_owned();
            if !matches!(
                classify_spool_entry(&name),
                SpoolEntry::Final | SpoolEntry::Pending(_)
            ) {
                continue;
            }
            let path = format!("{dir}/{name}");
            let meta = match std::fs::symlink_metadata(&path) {
                Ok(m) => m,
                Err(e) => pg_fatal(&format!("could not stat file \"{path}\": {}", os_error(&e))),
            };
            if !meta.file_type().is_file() {
                continue;
            }
            if let Some(lsn) = parse_spool_name(&name) {
                map.final_entries.entry(lsn).or_default().push(path);
            } else if parse_pending_name(&name).is_some() {
                map.pending_entries.entry(name).or_default().push(path);
            }
        }
    }
    map
}

/// Bind every scanned `FILE_REF` WAL record to the archived `.pgrc` part
/// and/or spool entry it names. Read-only.
///
/// Semantics:
/// - Every matching archive part / spool entry (final LSN name or pending
///   `pending-<spc>-<db>-<rel>-<file>` name) that exists is verified for the
///   record's exact length and masked CRC (`pgrc_format::spool::masked_crc`
///   with the record's publish-time patch masks).
/// - When one or more `--pgrc-archive` directories are given, every WAL
///   reference must have its expected archive part present and valid in one
///   of them; a spool entry is optional extra evidence (spool entries are
///   transient and normally removed after checkpoints/shutdown).
/// - When no `--pgrc-archive` directory is given, every WAL reference must
///   have a matching final or pending spool entry present and valid.
/// - Any present but mismatching candidate is an error even if another
///   candidate matched.
fn bind_wal_references(
    ctx: &mut Context,
    references: &[wal::WalRef],
    archive_dirs: &[String],
    spool_dirs: &[String],
) {
    let archives = archive_candidate_map(archive_dirs);
    let spool = spool_candidate_map(spool_dirs);
    let have_archive_dirs = !archive_dirs.is_empty();
    for reference in references {
        let lsn_text = reference.lsn_text();
        let archive_paths = archives
            .get(&reference.archive_name)
            .cloned()
            .unwrap_or_default();
        let mut spool_paths = spool
            .final_entries
            .get(&reference.lsn)
            .cloned()
            .unwrap_or_default();
        let pending_key = pending_name(reference.dir, &reference.file_name);
        if let Some(pending) = spool.pending_entries.get(&pending_key) {
            spool_paths.extend(pending.iter().cloned());
        }

        let mut sources: Vec<(&'static str, String)> = Vec::new();
        for path in &archive_paths {
            sources.push(("archive part", path.clone()));
        }
        for path in &spool_paths {
            let name = path.rsplit('/').next().unwrap_or(path.as_str());
            let kind = if parse_spool_name(name).is_some() {
                "spool entry"
            } else {
                "pending spool entry"
            };
            sources.push((kind, path.clone()));
        }

        let mut any_bad = false;
        let mut verified_path: Option<String> = None;
        for (kind, path) in &sources {
            match wal::verify_reference_file(path, reference) {
                Ok(()) => {
                    if verified_path.is_none() {
                        verified_path = Some(path.clone());
                    }
                    if ctx.verbose {
                        log_info(&format!(
                            "columnar WAL reference at LSN {} bound to {kind} \"{path}\" ({})",
                            lsn_text,
                            reference.identity_text()
                        ));
                    }
                }
                Err(reason) => {
                    any_bad = true;
                    log_error(&format!(
                        "columnar WAL reference at LSN {lsn_text} (timeline {}) for {} ({} bytes, masked crc {:08X}) does not match {kind} file \"{path}\": {reason}",
                        reference.timeline,
                        reference.identity_text(),
                        reference.len,
                        reference.crc
                    ));
                }
            }
        }
        if any_bad {
            ctx.stats.bad_wal_refs += 1;
            continue;
        }

        let have_source = if have_archive_dirs {
            !archive_paths.is_empty()
        } else {
            !spool_paths.is_empty()
        };
        if !have_source {
            ctx.stats.wal_refs_missing += 1;
            ctx.stats.bad_wal_refs += 1;
            if have_archive_dirs {
                let spool_note = if spool_paths.is_empty() {
                    format!(" (spool entry \"{}\" is also absent)", reference.spool_name)
                } else {
                    format!(
                        " (a matching spool entry exists: {})",
                        spool_paths.join(", ")
                    )
                };
                log_error(&format!(
                    "columnar WAL reference at LSN {lsn_text} (timeline {}) for {} ({} bytes, masked crc {:08X}) is missing: expected archive part \"{}\" was not found in the provided archive directories{spool_note}",
                    reference.timeline,
                    reference.identity_text(),
                    reference.len,
                    reference.crc,
                    reference.archive_name
                ));
            } else {
                log_error(&format!(
                    "columnar WAL reference at LSN {lsn_text} (timeline {}) for {} ({} bytes, masked crc {:08X}) is missing: expected spool entry \"{}\" (or pending \"{pending_key}\") was not found in the provided spool directories (no --pgrc-archive directory was given)",
                    reference.timeline,
                    reference.identity_text(),
                    reference.len,
                    reference.crc,
                    reference.spool_name
                ));
            }
            continue;
        }
        if ctx.stats.saw_manifest_binding {
            let Some(path) = verified_path.as_deref() else {
                ctx.stats.bad_wal_refs += 1;
                log_error(&format!(
                    "columnar WAL reference at LSN {lsn_text} has no verified archive/spool file to bind to the live manifest generation chain"
                ));
                continue;
            };
            let bytes = match std::fs::read(path) {
                Ok(b) => b,
                Err(e) => {
                    ctx.stats.bad_wal_refs += 1;
                    log_error(&format!(
                        "columnar WAL reference at LSN {lsn_text}: could not re-read verified file \"{path}\" for manifest binding: {}",
                        os_error(&e)
                    ));
                    continue;
                }
            };
            match binding::bind_wal_reference_to_tables(&ctx.tables, reference, &bytes) {
                Ok(desc) => {
                    if ctx.verbose {
                        log_info(&format!(
                            "columnar WAL reference at LSN {} bound to live manifest chain: {desc}",
                            lsn_text
                        ));
                    }
                }
                Err(msg) => {
                    ctx.stats.bad_wal_refs += 1;
                    log_error(&format!(
                        "columnar WAL reference at LSN {lsn_text} (timeline {}) for {} is not bound to the live manifest generation chain: {msg}",
                        reference.timeline,
                        reference.identity_text()
                    ));
                    continue;
                }
            }
        }
        ctx.stats.wal_refs_bound += 1;
    }
}

/// Validate one pgrcolumnar per-table directory (or only sum its file sizes
/// for the --progress total pass). Called only for `--check`; never opens
/// files for write. Files are visited in name order so manifests are parsed
/// before the sections/stats-run files that bind to them.
fn scan_pgrcolumnar_directory(
    ctx: &mut Context,
    dir_path: &str,
    relfilenumber: u64,
    sizeonly: bool,
) -> i64 {
    let entries = match std::fs::read_dir(dir_path) {
        Ok(d) => d,
        Err(e) => pg_fatal(&format!(
            "could not open directory \"{dir_path}\": {}",
            os_error(&e)
        )),
    };
    let mut files: Vec<(String, u64)> = Vec::new();
    for entry_res in entries {
        let entry = match entry_res {
            Ok(e) => e,
            Err(e) => pg_fatal(&format!(
                "could not read directory \"{dir_path}\": {}",
                os_error(&e)
            )),
        };
        let os_name = entry.file_name();
        let name = os_name.to_string_lossy().into_owned();
        if name == "." || name == ".." || name == ".DS_Store" {
            continue;
        }
        let path = format!("{dir_path}/{name}");
        let meta = match std::fs::symlink_metadata(&path) {
            Ok(m) => m,
            Err(e) => pg_fatal(&format!("could not stat file \"{path}\": {}", os_error(&e))),
        };
        if meta.file_type().is_file() {
            files.push((name, meta.len()));
        }
    }
    files.sort_by(|a, b| a.0.cmp(&b.0));

    if sizeonly {
        return files.iter().map(|(_, len)| *len as i64).sum();
    }

    let mut total: i64 = 0;
    let mut state = columnar::DirState::new();
    for (name, _size) in files {
        let path = format!("{dir_path}/{name}");
        let bytes = match File::open(&path).and_then(|mut f| {
            let mut b = Vec::new();
            f.read_to_end(&mut b)?;
            Ok(b)
        }) {
            Ok(b) => b,
            Err(e) => pg_fatal(&format!("could not read file \"{path}\": {}", os_error(&e))),
        };
        let len = bytes.len() as i64;
        ctx.stats.current_size += len;
        total += len;
        state.record_file(&name, &bytes);
        match columnar::validate_file(&mut state, dir_path, &name, &bytes) {
            Ok(columnar::FileCheck::Verified(kind)) => {
                ctx.stats.columnar_files_scanned += 1;
                if ctx.verbose {
                    log_info(&format!("columnar file \"{path}\" verified ({kind})"));
                }
            }
            Ok(columnar::FileCheck::Skipped(reason)) => {
                ctx.stats.columnar_files_skipped += 1;
                if ctx.verbose {
                    log_info(&format!("columnar file \"{path}\" skipped ({reason})"));
                }
            }
            Err(msg) => {
                ctx.stats.columnar_files_scanned += 1;
                ctx.stats.bad_columnar += 1;
                log_error(&format!(
                    "columnar file \"{path}\" failed integrity check: {msg}"
                ));
            }
        }
        if ctx.showprogress {
            progress_report(&mut ctx.stats, false);
        }
    }
    if ctx.manifest_binding_requested {
        ctx.stats.saw_manifest_binding = true;
        match binding::validate_table_binding(&state, dir_path, relfilenumber) {
            Ok(table) => {
                ctx.stats.manifest_table_bindings += 1;
                if ctx.verbose {
                    log_info(&format!(
                        "columnar table directory \"{dir_path}\" bound to CURRENT manifest-{} ({} parts, {} manifests)",
                        table.current.gen,
                        table.manifests
                            .get(&table.current.gen)
                            .map_or(0, |(m, _)| m.parts.len()),
                        table.manifests.len()
                    ));
                }
                ctx.tables.push(table);
            }
            Err(errors) => {
                for msg in errors {
                    ctx.stats.bad_manifest_bindings += 1;
                    log_error(&format!(
                        "columnar table directory \"{dir_path}\" failed manifest binding: {msg}"
                    ));
                }
            }
        }
    }
    total
}

/// C: scan_directory — recursively walk a cluster directory, returning the
/// total size of files that would be scanned (for --progress).
fn scan_directory(ctx: &mut Context, basedir: &str, subdir: &str, sizeonly: bool) -> i64 {
    let mut dirsize: i64 = 0;
    let path = format!("{basedir}/{subdir}");
    let entries = match std::fs::read_dir(&path) {
        Ok(d) => d,
        Err(e) => pg_fatal(&format!(
            "could not open directory \"{path}\": {}",
            os_error(&e)
        )),
    };

    for entry_res in entries {
        let entry = match entry_res {
            Ok(e) => e,
            Err(e) => pg_fatal(&format!(
                "could not read directory \"{path}\": {}",
                os_error(&e)
            )),
        };
        let os_name = entry.file_name();
        let name = os_name.to_string_lossy().into_owned();
        if name == "." || name == ".." {
            continue;
        }
        // C skips both PG_TEMP_FILE_PREFIX and PG_TEMP_FILES_DIR ("pgsql_tmp").
        if name.starts_with(PG_TEMP_FILE_PREFIX) {
            continue;
        }
        if name == ".DS_Store" {
            continue;
        }

        let fn_path = format!("{path}/{name}");
        let meta = match std::fs::symlink_metadata(&fn_path) {
            Ok(m) => m,
            Err(e) => pg_fatal(&format!(
                "could not stat file \"{fn_path}\": {}",
                os_error(&e)
            )),
        };
        let ft = meta.file_type();
        if ft.is_file() {
            if skipfile(&name) {
                continue;
            }

            let mut fnonly = name.clone();
            let mut segmentno: i32 = 0;
            if let Some(pos) = fnonly.find('.') {
                let seg = fnonly[pos + 1..].to_string();
                fnonly.truncate(pos);
                segmentno = c_atoi(&seg);
                if segmentno == 0 {
                    pg_fatal(&format!(
                        "invalid segment number {segmentno} in file name \"{fn_path}\""
                    ));
                }
            }
            if let Some(pos) = fnonly.find('_') {
                fnonly.truncate(pos);
            }

            if let Some(only) = &ctx.only_filenode {
                if only != &fnonly {
                    continue;
                }
            }

            dirsize += meta.len() as i64;
            if !sizeonly {
                scan_file(ctx, &fn_path, segmentno);
            }
        } else if ft.is_dir() || ft.is_symlink() {
            // pgrcolumnar table directories are siblings of the relation's
            // (empty) main fork: columnar parts/metadata live inside and do
            // not use heap page headers or pg_checksums page checksums.
            // `--check` validates their own format CRC chains read-only;
            // `--enable` never visits or rewrites them.
            if let Some((temp, relfilenumber)) = parse_pgrcolumnar_table_dir(&name) {
                let selected = match &ctx.only_filenode {
                    None => true,
                    Some(only) => temp.is_none() && only == &relfilenumber.to_string(),
                };
                if ctx.mode == Mode::Check && selected {
                    ctx.stats.saw_columnar = true;
                    dirsize += scan_pgrcolumnar_directory(ctx, &fn_path, relfilenumber, sizeonly);
                }
                continue;
            }
            if subdir.starts_with(PG_TBLSPC_DIR) {
                let version_path = format!("{fn_path}/{TABLESPACE_VERSION_DIRECTORY}");
                if let Err(e) = std::fs::symlink_metadata(&version_path) {
                    pg_fatal(&format!(
                        "could not stat file \"{version_path}\": {}",
                        os_error(&e)
                    ));
                }
                dirsize += scan_directory(ctx, &fn_path, TABLESPACE_VERSION_DIRECTORY, sizeonly);
            } else {
                dirsize += scan_directory(ctx, &path, &name, sizeonly);
            }
        }
    }
    dirsize
}

/// C: fsync_fname — fsync a file or directory; unreadable files and
/// unsupported directory fsyncs are ignored, other fsync failures are fatal.
fn fsync_fname(fname: &str, isdir: bool) {
    let mut opts = OpenOptions::new();
    opts.read(true);
    if !isdir {
        opts.write(true);
    }
    let file = match opts.open(fname) {
        Ok(f) => f,
        Err(e) => {
            if e.kind() == io::ErrorKind::PermissionDenied {
                return;
            }
            // EISDIR (21) when a directory was opened for write.
            if isdir && e.raw_os_error() == Some(21) {
                return;
            }
            log_error(&format!(
                "could not open file \"{fname}\": {}",
                os_error(&e)
            ));
            return;
        }
    };
    if let Err(e) = file.sync_all() {
        let code = e.raw_os_error();
        // EBADF (9) / EINVAL (22): some platforms/filesystems do not allow
        // fsync on directories; C ignores those for directories.
        if isdir && (code == Some(9) || code == Some(22)) {
            return;
        }
        log_error(&format!(
            "could not fsync file \"{fname}\": {}",
            os_error(&e)
        ));
        std::process::exit(1);
    }
}

/// C: walkdir (file_utils.c), errors reported but non-fatal except fsync.
fn walkdir_sync(path: &str, process_symlinks: bool, exclude_dir: Option<&str>) {
    if exclude_dir == Some(path) {
        return;
    }
    let entries = match std::fs::read_dir(path) {
        Ok(d) => d,
        Err(e) => {
            log_error(&format!(
                "could not open directory \"{path}\": {}",
                os_error(&e)
            ));
            return;
        }
    };
    for entry_res in entries {
        let entry = match entry_res {
            Ok(e) => e,
            Err(e) => {
                log_error(&format!(
                    "could not read directory \"{path}\": {}",
                    os_error(&e)
                ));
                break;
            }
        };
        let os_name = entry.file_name();
        let name = os_name.to_string_lossy();
        if name == "." || name == ".." {
            continue;
        }
        let subpath = format!("{path}/{name}");
        let meta = if process_symlinks {
            std::fs::metadata(&subpath)
        } else {
            std::fs::symlink_metadata(&subpath)
        };
        let meta = match meta {
            Ok(m) => m,
            Err(e) => {
                log_error(&format!(
                    "could not stat file \"{subpath}\": {}",
                    os_error(&e)
                ));
                continue;
            }
        };
        if meta.is_file() {
            fsync_fname(&subpath, false);
        } else if meta.is_dir() {
            walkdir_sync(&subpath, false, exclude_dir);
        }
    }
    fsync_fname(path, true);
}

/// C: sync_pgdata(DataDir, PG_VERSION_NUM, sync_method, true) for fsync:
/// sync regular files and directories, following symlinks only for pg_wal
/// and the immediate entries under pg_tblspc.
fn sync_pgdata(datadir: &str) {
    let pg_wal = format!("{datadir}/pg_wal");
    let mut xlog_is_symlink = false;
    match std::fs::symlink_metadata(&pg_wal) {
        Ok(m) => xlog_is_symlink = m.file_type().is_symlink(),
        Err(e) => log_error(&format!(
            "could not stat file \"{pg_wal}\": {}",
            os_error(&e)
        )),
    }
    walkdir_sync(datadir, false, None);
    if xlog_is_symlink {
        walkdir_sync(&pg_wal, false, None);
    }
    let pg_tblspc = format!("{datadir}/{PG_TBLSPC_DIR}");
    walkdir_sync(&pg_tblspc, true, None);
}

fn main() {
    let args: Vec<String> = std::env::args().collect();

    /* C: handle_help_version_opts — only looks at argv[1]. */
    if args.len() > 1 {
        if args[1] == "--help" || args[1] == "-?" {
            usage();
            std::process::exit(0);
        }
        if args[1] == "--version" || args[1] == "-V" {
            println!("{PROGNAME} (PostgreSQL) {PG_CHECKSUMS_VERSION} (pgrust)");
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

    if !opt.operands.is_empty() {
        log_error(&format!(
            "too many command-line arguments (first is \"{}\")",
            opt.operands[0]
        ));
        usage_hint();
        std::process::exit(1);
    }

    if opt.mode != Mode::Check && opt.only_filenode.is_some() {
        log_error("option -f/--filenode can only be used with --check");
        usage_hint();
        std::process::exit(1);
    }
    if opt.mode == Mode::RepairWalgen && opt.wal_dirs.is_empty() {
        log_error("option --repair-walgen requires at least one --wal-dir=DIR");
        usage_hint();
        std::process::exit(1);
    }
    if opt.mode != Mode::Check {
        for (name, paths) in [
            ("--pgrc-archive", &opt.pgrc_archives),
            ("--pgrc-spool", &opt.pgrc_spools),
            ("--wal-dir", &opt.wal_dirs),
        ] {
            if !paths.is_empty() {
                let allowed = name == "--wal-dir" && opt.mode == Mode::RepairWalgen;
                if !allowed {
                    let with = if name == "--wal-dir" {
                        "--check or --repair-walgen"
                    } else {
                        "--check"
                    };
                    log_error(&format!("option {name} can only be used with {with}"));
                    usage_hint();
                    std::process::exit(1);
                }
            }
        }
    }

    /* Read the control file and check compatibility. */
    let (mut cf, crc_ok) = match controldata_utils::get_controlfile(&datadir) {
        Ok(v) => v,
        Err(e) => {
            log_error(e.message());
            std::process::exit(1);
        }
    };
    if !crc_ok {
        pg_fatal("pg_control CRC value is incorrect");
    }
    if cf.pg_control_version != PG_CONTROL_VERSION {
        pg_fatal("cluster is not compatible with this version of pg_checksums");
    }
    if cf.blcksz != BLCKSZ as u32 {
        log_error("database cluster is not compatible");
        log_error_detail(&format!(
            "The database cluster was initialized with block size {}, but pg_checksums was compiled with block size {}.",
            cf.blcksz, BLCKSZ
        ));
        std::process::exit(1);
    }
    if cf.state == DB_IN_ARCHIVE_RECOVERY && opt.mode == Mode::Check {
        eprintln!(
            "{PROGNAME}: warning: cluster is in archive recovery state; running read-only \
             --check on an offline (stopped/crashed) standby copy (all checks remain enabled, \
             but interrupted recovery may leave torn pages)"
        );
    }
    if cf.state != DB_SHUTDOWNED
        && cf.state != DB_SHUTDOWNED_IN_RECOVERY
        && !(cf.state == DB_IN_ARCHIVE_RECOVERY && opt.mode == Mode::Check)
    {
        pg_fatal("cluster must be shut down");
    }
    if cf.data_checksum_version == 0 && opt.mode == Mode::Check {
        pg_fatal("data checksums are not enabled in cluster");
    }
    if cf.data_checksum_version == 0 && opt.mode == Mode::Disable {
        pg_fatal("data checksums are already disabled in cluster");
    }
    if cf.data_checksum_version > 0 && opt.mode == Mode::Enable {
        pg_fatal("data checksums are already enabled in cluster");
    }

    if opt.mode == Mode::RepairWalgen {
        if opt.wal_dirs.is_empty() {
            log_error("option --repair-walgen requires at least one --wal-dir=DIR");
            usage_hint();
            std::process::exit(1);
        }
        match repair::repair_walgen(&datadir, &opt.wal_dirs, &cf) {
            Ok(summary) => {
                for line in &summary.repaired_dirs {
                    log_info(&format!("repaired WALGEN: {line}"));
                }
                println!("WALGEN repaired: {}", summary.repaired);
                println!("WALGEN already valid: {}", summary.already_valid);
                println!("WALGEN legacy skipped: {}", summary.legacy_skipped);
                println!(
                    "WALGEN aborted WAL generation records ignored: {}",
                    summary.aborted_ignored
                );
                if summary.skipped_zero_segments > 0 {
                    println!(
                        "WALGEN skipped all-zero WAL segments: {}",
                        summary.skipped_zero_segments
                    );
                }
                if opt.verbose {
                    for note in &summary.notes {
                        log_info(note);
                    }
                }
                if opt.verbose && summary.repaired > 0 {
                    log_info(&format!(
                        "WALGEN repair wrote {} file(s) with durable WALGEN.tmp->WALGEN replace",
                        summary.repaired
                    ));
                }
                std::process::exit(0);
            }
            Err(err) => {
                match &err {
                    repair::RepairError::Refused(_) => {
                        log_error("WALGEN repair refused (no files changed)");
                    }
                    repair::RepairError::WriteFailed { repaired, .. } => {
                        log_error(&format!(
                            "WALGEN repair failed while writing WALGEN ({repaired} earlier table stamp(s) completed before failure; each stamp write is atomic, re-run --repair-walgen to verify/complete)"
                        ));
                    }
                }
                for line in err.message().lines() {
                    log_error_detail(line);
                }
                std::process::exit(1);
            }
        }
    }

    let mut ctx = Context {
        mode: opt.mode,
        only_filenode: opt.only_filenode.take(),
        showprogress: opt.showprogress,
        verbose: opt.verbose,
        data_checksum_version: cf.data_checksum_version,
        stats: Stats::default(),
        manifest_binding_requested: false,
        tables: Vec::new(),
    };

    let pgrc_archives = opt.pgrc_archives;
    let mut pgrc_spools = opt.pgrc_spools;
    let wal_dirs = opt.wal_dirs;
    ctx.manifest_binding_requested =
        ctx.mode == Mode::Check && (!pgrc_archives.is_empty() || !wal_dirs.is_empty());
    if ctx.mode == Mode::Check {
        let default_spool = format!("{datadir}/{SPOOL_DIR}");
        if std::path::Path::new(&default_spool).is_dir() {
            let trim = |p: &str| p.trim_end_matches('/').to_string();
            let default_trimmed = trim(&default_spool);
            if !pgrc_spools.iter().any(|p| trim(p) == default_trimmed) {
                pgrc_spools.push(default_spool);
            }
        }
    }
    let wal_scan = if ctx.mode == Mode::Check && !wal_dirs.is_empty() {
        match wal::scan_wal_dirs(&wal_dirs) {
            Ok(scan) => {
                ctx.stats.saw_wal = true;
                ctx.stats.wal_zero_segments_skipped = scan.skipped_zero_segments.len() as i64;
                for segment in &scan.skipped_zero_segments {
                    log_info(&format!(
                        "skipped all-zero WAL segment {segment}: future/uninitialized segment with no WAL records"
                    ));
                }
                ctx.stats.wal_refs = scan.references.len() as i64;
                ctx.stats.wal_gen_records =
                    (scan.generations.len() + scan.malformed_generations.len()) as i64;
                Some(scan)
            }
            Err(msg) => pg_fatal(&msg),
        }
    } else {
        None
    };

    /* Operate on all files if checking or enabling checksums. */
    if ctx.mode == Mode::Check || ctx.mode == Mode::Enable {
        if ctx.showprogress {
            let global = scan_directory(&mut ctx, &datadir, "global", true);
            let base = scan_directory(&mut ctx, &datadir, "base", true);
            let tblspc = scan_directory(&mut ctx, &datadir, PG_TBLSPC_DIR, true);
            let mut archives_size = 0;
            for dir in &pgrc_archives {
                archives_size += scan_pgrc_archive_dir(&mut ctx, dir, true);
            }
            for dir in &pgrc_spools {
                archives_size += scan_pgrc_spool_dir(&mut ctx, dir, true);
            }
            ctx.stats.total_size = global + base + tblspc + archives_size;
        }

        scan_directory(&mut ctx, &datadir, "global", false);
        scan_directory(&mut ctx, &datadir, "base", false);
        scan_directory(&mut ctx, &datadir, PG_TBLSPC_DIR, false);

        for dir in &pgrc_archives {
            ctx.stats.saw_archive = true;
            scan_pgrc_archive_dir(&mut ctx, dir, false);
        }
        for dir in &pgrc_spools {
            ctx.stats.saw_archive = true;
            scan_pgrc_spool_dir(&mut ctx, dir, false);
        }
        if let Some(scan) = wal_scan.as_ref() {
            bind_wal_references(&mut ctx, &scan.references, &pgrc_archives, &pgrc_spools);
            for msg in &scan.malformed_generations {
                ctx.stats.bad_wal_generations += 1;
                log_error(msg);
            }
            for msg in &scan.malformed_xacts {
                ctx.stats.bad_wal_xacts += 1;
                log_error(msg);
            }
            if ctx.stats.saw_manifest_binding
                || !scan.generations.is_empty()
                || !scan.malformed_generations.is_empty()
            {
                ctx.stats.saw_wal_generations = true;
                let oracle = xact::XactStatusOracle::with_wal(
                    &datadir,
                    &cf,
                    &scan.xact,
                    &scan.publisher_lsns,
                );
                let outcome = walgen::bind_wal_generations(&ctx.tables, &scan.generations, &oracle);
                ctx.stats.wal_gen_bound += outcome.bound;
                ctx.stats.wal_gen_missing += outcome.missing;
                ctx.stats.wal_gen_aborted_ignored += outcome.aborted_ignored;
                ctx.stats.bad_wal_generations += outcome.bad;
                for msg in outcome.errors {
                    log_error(&msg);
                }
                if ctx.verbose {
                    for note in outcome.notes {
                        log_info(&note);
                    }
                }
            }
        }

        if ctx.showprogress {
            progress_report(&mut ctx.stats, true);
        }

        println!("Checksum operation completed");
        println!("Files scanned:   {}", ctx.stats.files_scanned);
        println!("Blocks scanned:  {}", ctx.stats.blocks_scanned);
        if ctx.stats.saw_columnar {
            println!(
                "Columnar files scanned: {}",
                ctx.stats.columnar_files_scanned
            );
            println!(
                "Columnar files skipped: {}",
                ctx.stats.columnar_files_skipped
            );
        }
        if ctx.stats.saw_archive {
            println!(
                "Columnar archive files scanned: {}",
                ctx.stats.archive_files_scanned
            );
            println!(
                "Columnar archive files skipped: {}",
                ctx.stats.archive_files_skipped
            );
        }
        if ctx.stats.saw_manifest_binding {
            println!(
                "Columnar table manifest bindings: {}",
                ctx.stats.manifest_table_bindings
            );
            println!(
                "Columnar archive manifest bindings: {}",
                ctx.stats.archive_manifest_bindings
            );
        }
        if ctx.stats.saw_wal {
            println!("Columnar WAL references: {}", ctx.stats.wal_refs);
            println!(
                "Columnar WAL references bound: {}",
                ctx.stats.wal_refs_bound
            );
            println!(
                "Columnar WAL references missing: {}",
                ctx.stats.wal_refs_missing
            );
            if ctx.stats.wal_zero_segments_skipped > 0 {
                println!(
                    "Columnar WAL zero segments skipped: {}",
                    ctx.stats.wal_zero_segments_skipped
                );
            }
        }
        if ctx.stats.saw_wal_generations {
            println!(
                "Columnar WAL generation records: {}",
                ctx.stats.wal_gen_records
            );
            println!(
                "Columnar WAL generations bound: {}",
                ctx.stats.wal_gen_bound
            );
            println!(
                "Columnar WAL generations missing: {}",
                ctx.stats.wal_gen_missing
            );
            println!(
                "Columnar WAL aborted generation records ignored: {}",
                ctx.stats.wal_gen_aborted_ignored
            );
        }
        if ctx.mode == Mode::Check {
            println!("Bad checksums:  {}", ctx.stats.badblocks);
            if ctx.stats.saw_columnar {
                println!("Bad columnar files: {}", ctx.stats.bad_columnar);
            }
            if ctx.stats.saw_archive {
                println!("Bad columnar archive files: {}", ctx.stats.bad_archive);
            }
            if ctx.stats.saw_manifest_binding {
                println!(
                    "Bad columnar manifest bindings: {}",
                    ctx.stats.bad_manifest_bindings
                );
            }
            if ctx.stats.saw_wal {
                println!("Bad columnar WAL references: {}", ctx.stats.bad_wal_refs);
            }
            if ctx.stats.saw_wal_generations {
                println!(
                    "Bad columnar WAL generations: {}",
                    ctx.stats.bad_wal_generations
                );
            }
            if ctx.stats.bad_wal_xacts > 0 {
                println!("Bad WAL transaction records: {}", ctx.stats.bad_wal_xacts);
            }
            println!("Data checksum version: {}", cf.data_checksum_version);
            if ctx.stats.badblocks > 0
                || ctx.stats.bad_columnar > 0
                || ctx.stats.bad_archive > 0
                || ctx.stats.bad_wal_refs > 0
                || ctx.stats.bad_wal_generations > 0
                || ctx.stats.bad_wal_xacts > 0
                || ctx.stats.wal_gen_missing > 0
                || ctx.stats.bad_manifest_bindings > 0
                || ctx.stats.wal_refs_missing > 0
            {
                std::process::exit(1);
            }
        } else if ctx.mode == Mode::Enable {
            println!("Files written:  {}", ctx.stats.files_written);
            println!("Blocks written: {}", ctx.stats.blocks_written);
        }
    }

    /* Make the data durable, then update the control file so the switch is
     * consistent on disk. */
    if opt.mode == Mode::Enable || opt.mode == Mode::Disable {
        cf.data_checksum_version = if opt.mode == Mode::Enable {
            PG_DATA_CHECKSUM_VERSION
        } else {
            0
        };
        if opt.do_sync {
            log_info("syncing data directory");
            sync_pgdata(&datadir);
        }
        log_info("updating control file");
        if let Err(e) = controldata_utils::update_controlfile(&datadir, &mut cf, opt.do_sync) {
            pg_fatal(e.message());
        }
        if opt.verbose {
            println!("Data checksum version: {}", cf.data_checksum_version);
        }
        if opt.mode == Mode::Enable {
            println!("Checksums enabled in cluster");
        } else {
            println!("Checksums disabled in cluster");
        }
    }

    std::process::exit(0);
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn checksum_c_corpus_golden() {
        // Same goldens as contrib/pageinspect expected/checksum.out (BLCKSZ 8K).
        let p01 = [0x01u8; BLCKSZ];
        assert_eq!(pg_checksum_page(&p01, 0) as i16, 1175);
        assert_eq!(pg_checksum_page(&p01, 50) as i16, 1225);
        assert_eq!(pg_checksum_page(&p01, 100) as i16, 1139);
        let mut pabcd = [0u8; BLCKSZ];
        for (i, x) in pabcd.iter_mut().enumerate() {
            *x = if i % 2 == 0 { 0xab } else { 0xcd };
        }
        assert_eq!(pg_checksum_page(&pabcd, 0) as i16, -30781);
        assert_eq!(RELSEG_SIZE, 131072);
    }

    #[test]
    fn page_header_field_offsets_match_c() {
        let mut page = [0u8; BLCKSZ];
        assert!(page_is_new(&page));
        page[14..16].copy_from_slice(&64u16.to_ne_bytes());
        assert!(!page_is_new(&page));
        set_page_checksum(&mut page, 0xABCD);
        assert_eq!(&page[8..10], &0xABCDu16.to_ne_bytes());
        assert_eq!(page_checksum(&page), 0xABCD);
    }

    #[test]
    fn c_atoi_matches_segment_suffix_parsing() {
        assert_eq!(c_atoi(""), 0);
        assert_eq!(c_atoi("42"), 42);
        assert_eq!(c_atoi("  42xyz"), 42);
        assert_eq!(c_atoi("-7"), -7);
        assert_eq!(c_atoi("foo"), 0);
    }

    #[test]
    fn option_int_matches_option_parse_int() {
        assert!(matches!(parse_option_int(""), IntParse::Ok));
        assert!(matches!(parse_option_int("   "), IntParse::Ok));
        assert!(matches!(parse_option_int(" 12 "), IntParse::Ok));
        assert!(matches!(parse_option_int("2147483647"), IntParse::Ok));
        assert!(matches!(
            parse_option_int("2147483648"),
            IntParse::OutOfRange
        ));
        assert!(matches!(parse_option_int("-1"), IntParse::OutOfRange));
        assert!(matches!(parse_option_int("12x"), IntParse::Invalid));
        assert!(matches!(parse_option_int("+"), IntParse::Invalid));
    }

    #[test]
    fn skipfile_matches_c_exclusions() {
        assert!(skipfile("pg_control"));
        assert!(skipfile("pg_filenode.map"));
        assert!(skipfile("PG_VERSION"));
        assert!(skipfile("pg_internal.init"));
        assert!(skipfile("pg_internal.init.123"));
        assert!(!skipfile("pg_control.1"));
        assert!(!skipfile("12345"));
        assert!(!skipfile("12345_fsm"));
    }

    #[test]
    fn pgrcolumnar_table_dir_names_match_format_crate() {
        for good in [
            "pgrc_0",
            "pgrc_16393",
            "pgrc_18446744073709551615",
            "pgrc_t0_16393",
            "pgrc_t7_1",
            "pgrc_t4294967295_42",
        ] {
            assert!(is_pgrcolumnar_table_dir(good), "{good}");
        }
        for bad in [
            "",
            "pgrc_",
            "pgrc_016393",
            "pgrc_16393_fsm",
            "pgrc_abc",
            "pgrc_t",
            "pgrc_t3",
            "pgrc_t3_",
            "pgrc_t03_1",
            "pgrc_t_1",
            "pgrc_t4294967296_1",
            "pgrc_t1_016393",
            "pgrc_t1_1_2",
            "16393",
            "12345",
            "pgrc_notatable",
        ] {
            assert!(!is_pgrcolumnar_table_dir(bad), "{bad}");
        }
    }

    #[test]
    fn os_error_strips_rust_suffix() {
        let e = io::Error::from_raw_os_error(2);
        assert_eq!(os_error(&e), "No such file or directory");
    }
}
