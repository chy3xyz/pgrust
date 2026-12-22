//! C: src/bin/pg_waldump/pg_waldump.c (PostgreSQL 18.6) — decodes and
//! displays PostgreSQL write-ahead logs.
//!
//! Ported frontend behavior: getopt_long-compatible option handling (all
//! PG18 options plus the early `-V/--version` and `-?/--help` forms),
//! WAL-directory/segment discovery (`-p/--path`, positional STARTSEG
//! [ENDSEG], `$PGDATA/pg_wal`), segment-size validation from the long page
//! header, record listing through the landed xlogreader + rmgrdesc tables,
//! `--start`, `--end`, `--limit`, `--rmgr` (including `list` and custom###),
//! `--xid`, `--relation`, `--block`, `--fork`, `--fullpage`, `--bkp-details`,
//! `--quiet`, `--stats`/`--stats=record`/`--stats=rmgr`, `--follow`, and
//! `--save-fullpage=DIR`.
//!
//! pgrust-specific extensions: `-D/--pgdata=DIR` is equivalent to passing the
//! data directory to `-p/--path` (WAL segments are found under `DIR/pg_wal`),
//! and `--stats-only` is an alias for `--stats`.
//!
//! pgrust-specific differences:
//! - `--rmgr=list` also prints the compiled-in pgrust `pgrc` resource
//!   manager (`RM_PGRC_ID = 150`) and records from it are decoded through
//!   `rmgrdesc::pgrcdesc`; native PG18 treats that slot as `custom150`.
//! - The record-line formatter and frontend `timestamptz_to_str` callback are
//!   shared with the `waldesc` development oracle (`crates/bin/waldesc`).
//! - Read-only: no lock/data-directory writes; error text for OS failures
//!   strips Rust's ` (os error N)` suffix, matching C `%m`.
//! - An all-zero trailing WAL range after the last decodable record (the
//!   zeroed tail left by a clean shutdown) ends the scan cleanly with exit 0
//!   instead of C's `invalid record length ... got 0` fatal error. Only an
//!   entirely zero range from `EndRecPtr` to the requested end is accepted;
//!   any nonzero trailing bytes, corrupt record header, or bad checksum
//!   still produce the PostgreSQL 18 error and exit 1.

#![allow(non_snake_case)]
#![allow(non_upper_case_globals)]

use std::fs::{self, File};
use std::io::{self, Read, Seek, SeekFrom, Write};
use std::process::exit;
use std::time::Duration;

use mcx::MemoryContext;
use stringinfo::StringInfo;
use types_core::{ForkNumber, TimeLineID, TransactionId, XLogRecPtr, XLogSegNo};
use types_error::{PgError, PgResult};
use xlogreader::{XLogReaderRoutine, XLogReaderState, XLogSegmentRoutine};
use xlogreader_seams::{XLogReaderState as ReaderView, XLOG_BLCKSZ};
use xlogstats::{XLogRecStats, XLogStats};

/// The PostgreSQL version whose pg_waldump behavior this port tracks.
pub const PG_WALDUMP_VERSION: &str = "18.6";

const PROGNAME: &str = "pg_waldump";
const XLOGDIR: &str = "pg_wal";
const XLOG_FNAME_LEN: usize = 24;
const WAL_SEG_MIN_SIZE: u32 = 1024 * 1024;
const WAL_SEG_MAX_SIZE: u32 = 1024 * 1024 * 1024;
const INVALID_BLOCK_NUMBER: u32 = u32::MAX;

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();

    if let Some(first) = args.first() {
        if first == "--help" || first == "-?" {
            usage();
            return;
        }
        if first == "--version" || first == "-V" {
            println!("{PROGNAME} (PostgreSQL) {PG_WALDUMP_VERSION} (pgrust)");
            return;
        }
    } else {
        log_error("no arguments specified");
        bad_argument();
    }

    let mut cfg = Config::default();
    let mut opts_seen = ParsedArgs {
        waldir: None,
        timeline: 1,
        startptr: 0,
        endptr: 0,
        operands: Vec::new(),
    };
    parse_args(&args, &mut cfg, &mut opts_seen);

    if cfg.filter_by_relation_block_enabled && !cfg.filter_by_relation_enabled {
        log_error("option -B/--block requires option -R/--relation to be specified");
        bad_argument();
    }
    if opts_seen.operands.len() > 2 {
        log_error(&format!(
            "too many command-line arguments (first is \"{}\")",
            opts_seen.operands[2]
        ));
        bad_argument();
    }

    let mut waldir = opts_seen.waldir.take();
    if let Some(dir) = &waldir {
        if let Err(e) = fs::read_dir(dir) {
            log_error(&format!(
                "could not open directory \"{dir}\": {}",
                os_error(&e)
            ));
            bad_argument();
        }
    }

    if let Some(path) = &cfg.save_fullpage_path {
        create_fullpage_directory(path);
    }

    let mut wal_seg_sz: i32 = 0;
    let mut timeline = opts_seen.timeline;
    let mut startptr = opts_seen.startptr;
    let mut endptr = opts_seen.endptr;

    if !opts_seen.operands.is_empty() {
        let start_arg = opts_seen.operands[0].clone();
        let (directory, fname) = split_path(&start_arg);

        if waldir.is_none() {
            if let Some(dir) = &directory {
                waldir = Some(dir.clone());
                if let Err(e) = fs::read_dir(dir) {
                    pg_fatal(&format!(
                        "could not open directory \"{dir}\": {}",
                        os_error(&e)
                    ));
                }
            }
        }
        let target =
            match identify_target_directory(waldir.as_deref(), Some(&fname), &mut wal_seg_sz) {
                Ok(dir) => dir,
                Err(msg) => pg_fatal(&msg),
            };
        waldir = Some(target.clone());
        if open_file_in_directory(&target, &fname).is_none() {
            pg_fatal(&format!("could not open file \"{fname}\""));
        }

        let (file_tli, segno) = xlog_from_filename(&fname, wal_seg_sz);
        timeline = file_tli;

        if startptr == 0 {
            startptr = segno * wal_seg_sz as u64;
        } else if !xl_byte_in_seg(startptr, segno, wal_seg_sz) {
            log_error(&format!(
                "start WAL location {:X}/{:X} is not inside file \"{fname}\"",
                (startptr >> 32) as u32,
                startptr as u32
            ));
            bad_argument();
        }

        if opts_seen.operands.len() < 2 && endptr == 0 {
            endptr = (segno + 1) * wal_seg_sz as u64;
        }

        let mut check_segno = segno;
        if opts_seen.operands.len() >= 2 {
            let end_arg = opts_seen.operands[1].clone();
            let (_, end_fname) = split_path(&end_arg);
            if open_file_in_directory(&target, &end_fname).is_none() {
                pg_fatal(&format!("could not open file \"{end_fname}\""));
            }
            let (end_tli, end_segno) = xlog_from_filename(&end_fname, wal_seg_sz);
            timeline = end_tli;
            if end_segno < segno {
                pg_fatal(&format!("ENDSEG {end_arg} is before STARTSEG {start_arg}"));
            }
            if endptr == 0 {
                endptr = (end_segno + 1) * wal_seg_sz as u64;
            }
            check_segno = end_segno;
        }

        if !xl_byte_in_seg(endptr, check_segno, wal_seg_sz)
            && endptr != (check_segno + 1) * wal_seg_sz as u64
        {
            let last_arg = opts_seen
                .operands
                .last()
                .map(String::as_str)
                .unwrap_or(&start_arg);
            log_error(&format!(
                "end WAL location {:X}/{:X} is not inside file \"{last_arg}\"",
                (endptr >> 32) as u32,
                endptr as u32
            ));
            bad_argument();
        }
    } else {
        let target = match identify_target_directory(waldir.as_deref(), None, &mut wal_seg_sz) {
            Ok(dir) => dir,
            Err(msg) => pg_fatal(&msg),
        };
        waldir = Some(target);
    }

    if startptr == 0 {
        log_error("no start WAL location given");
        bad_argument();
    }
    let waldir = match waldir {
        Some(d) => d,
        None => pg_fatal("could not find any WAL file"),
    };

    relpath::init_seams();
    waldesc::install_frontend_timestamptz();

    let ctx = Box::leak(Box::new(MemoryContext::new("pg_waldump")));
    let mcx = ctx.mcx();
    let mut src = WalDirSource {
        dir: waldir,
        seg_size: wal_seg_sz,
        timeline,
        file: None,
        open_segno: 0,
        endptr,
        endptr_reached: false,
    };
    let mut reader = match XLogReaderState::allocate(mcx, wal_seg_sz) {
        Ok(r) => r,
        Err(_) => pg_fatal("out of memory while allocating a WAL reading processor"),
    };

    let first_record = match reader.XLogFindNextRecord(&mut src, startptr) {
        Ok(r) => r,
        Err(e) => pg_fatal(e.message()),
    };
    if first_record == 0 {
        pg_fatal(&format!(
            "could not find a valid record after {:X}/{:X}",
            (startptr >> 32) as u32,
            startptr as u32
        ));
    }
    if first_record != startptr && xl_segment_offset(startptr, wal_seg_sz) != 0 {
        let skipped = first_record - startptr;
        let msg = if skipped == 1 {
            format!(
                "first record is after {:X}/{:X}, at {:X}/{:X}, skipping over {} byte",
                (startptr >> 32) as u32,
                startptr as u32,
                (first_record >> 32) as u32,
                first_record as u32,
                skipped
            )
        } else {
            format!(
                "first record is after {:X}/{:X}, at {:X}/{:X}, skipping over {} bytes",
                (startptr >> 32) as u32,
                startptr as u32,
                (first_record >> 32) as u32,
                first_record as u32,
                skipped
            )
        };
        log_info(&msg);
    }

    let mut stats = Box::new(XLogStats::ZEROED);
    if cfg.stats && !cfg.quiet {
        stats.startptr = first_record;
    }

    let stdout = io::stdout();
    let mut out = io::BufWriter::new(stdout.lock());
    let mut buf = match StringInfo::new_in(mcx) {
        Ok(b) => b,
        Err(_) => pg_fatal("out of memory"),
    };

    let last_error: Option<String> = 'records: loop {
        let read = reader.XLogReadRecord(&mut src);
        match read {
            Ok(Some(_)) => {}
            Ok(None) => {
                let msg = reader.errormsg().map(str::to_owned);
                // A cleanly shut-down cluster leaves the rest of its active
                // WAL segment zeroed. Treat only an all-zero trailing range
                // as clean end-of-WAL; nonzero bytes or other decode errors
                // keep the PostgreSQL error below. `--follow` still waits.
                if msg.is_some() && !cfg.follow && src.is_zero_tail(reader.v.EndRecPtr) {
                    break 'records None;
                }
                if !cfg.follow || src.endptr_reached {
                    break 'records msg;
                }
                reader.XLogReaderResetError();
                std::thread::sleep(Duration::from_millis(1000));
                continue;
            }
            Err(e) => {
                let _ = out.flush();
                pg_fatal(e.message());
            }
        }

        let rmid = reader.XLogRecGetRmid();
        if cfg.filter_by_rmgr_enabled && !cfg.filter_by_rmgr[rmid as usize] {
            continue;
        }
        if cfg.filter_by_xid_enabled && cfg.filter_by_xid != reader.XLogRecGetXid() {
            continue;
        }
        let match_block = if cfg.filter_by_relation_block_enabled {
            Some(cfg.filter_by_relation_block)
        } else {
            None
        };
        if cfg.filter_by_extended
            && !record_matches_relation_block(
                &reader,
                cfg.filter_by_relation,
                match_block,
                cfg.filter_by_relation_forknum,
            )
        {
            continue;
        }
        if cfg.filter_by_fpw && !record_has_fpw(&reader) {
            continue;
        }

        if !cfg.quiet {
            if cfg.stats {
                xlogstats::XLogRecStoreStats(&mut stats, &reader.v);
                stats.endptr = reader.v.EndRecPtr;
            } else {
                buf.reset();
                let outcome = waldesc::format_record(&reader, &mut buf, cfg.bkp_details);
                let lsn = reader.v.ReadRecPtr;
                if let Some(e) = outcome.append_error {
                    let _ = out.flush();
                    log_error(&format!(
                        "could not format WAL record at {:X}/{:X}: {}",
                        (lsn >> 32) as u32,
                        lsn as u32,
                        e.message()
                    ));
                }
                if let Some(e) = outcome.rm_desc_error {
                    let _ = out.flush();
                    log_error(&format!(
                        "could not describe WAL record at {:X}/{:X}: {}",
                        (lsn >> 32) as u32,
                        lsn as u32,
                        e.message()
                    ));
                }
                if let Some(e) = outcome.block_ref_error {
                    let _ = out.flush();
                    log_error(&format!(
                        "could not describe block references at {:X}/{:X}: {}",
                        (lsn >> 32) as u32,
                        lsn as u32,
                        e.message()
                    ));
                }
                let _ = out.write_all(buf.as_bytes());
            }
        }

        if let Some(path) = &cfg.save_fullpage_path {
            if let Err(msg) = save_fpws(&mut reader, path) {
                let _ = out.flush();
                pg_fatal(&msg);
            }
        }

        cfg.already_displayed_records += 1;
        if cfg.stop_after_records > 0 && cfg.already_displayed_records >= cfg.stop_after_records {
            break 'records None;
        }
    };

    if cfg.stats && !cfg.quiet {
        display_stats(&mut out, &stats, cfg.stats_per_record);
    }
    let _ = out.flush();

    if let Some(msg) = last_error {
        let lsn = reader.v.ReadRecPtr;
        pg_fatal(&format!(
            "error in WAL record at {:X}/{:X}: {msg}",
            (lsn >> 32) as u32,
            lsn as u32
        ));
    }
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

fn bad_argument() -> ! {
    usage_hint();
    exit(1);
}

fn pg_fatal(msg: &str) -> ! {
    log_error(msg);
    exit(1);
}

fn os_error(e: &io::Error) -> String {
    let s = e.to_string();
    if let Some(idx) = s.rfind(" (os error ") {
        if s.ends_with(')') {
            return s[..idx].to_string();
        }
    }
    s
}

fn fatal_err(msg: String) -> Box<PgError> {
    Box::new(PgError::error(msg))
}

fn usage() {
    print!(
        r#"{PROGNAME} decodes and displays PostgreSQL write-ahead logs for debugging.

Usage:
  {PROGNAME} [OPTION]... [STARTSEG [ENDSEG]]

Options:
  -b, --bkp-details      output detailed information about backup blocks
  -B, --block=N          with --relation, only show records that modify block N
  -e, --end=RECPTR       stop reading at WAL location RECPTR
  -f, --follow           keep retrying after reaching end of WAL
  -F, --fork=FORK        only show records that modify blocks in fork FORK;
                         valid names are main, fsm, vm, init
  -n, --limit=N          number of records to display
  -p, --path=PATH        directory in which to find WAL segment files or a
                         directory with a ./pg_wal that contains such files
                         (default: current directory, ./pg_wal, $PGDATA/pg_wal)
  -D, --pgdata=DIR       data directory containing ./pg_wal (pgrust extension)
  -q, --quiet            do not print any output, except for errors
  -r, --rmgr=RMGR        only show records generated by resource manager RMGR;
                         use --rmgr=list to list valid resource manager names
  -R, --relation=T/D/R   only show records that modify blocks in relation T/D/R
  -s, --start=RECPTR     start reading at WAL location RECPTR
  -t, --timeline=TLI     timeline from which to read WAL records
                         (default: 1 or the value used in STARTSEG)
  -V, --version          output version information, then exit
  -w, --fullpage         only show records with a full page write
  -x, --xid=XID          only show records with transaction ID XID
  -z, --stats[=record]   show statistics instead of records
                         (optionally, show per-record statistics)
      --stats-only       same as --stats (pgrust extension)
  --save-fullpage=DIR    save full page images to DIR
  -?, --help             show this help, then exit

Report bugs to <pgsql-bugs@lists.postgresql.org>.
PostgreSQL home page: <https://www.postgresql.org/>
"#
    );
}

struct Config {
    quiet: bool,
    bkp_details: bool,
    stop_after_records: i32,
    already_displayed_records: i32,
    follow: bool,
    stats: bool,
    stats_per_record: bool,
    filter_by_rmgr: [bool; 256],
    filter_by_rmgr_enabled: bool,
    filter_by_xid: TransactionId,
    filter_by_xid_enabled: bool,
    filter_by_relation: (u32, u32, u32),
    filter_by_relation_enabled: bool,
    filter_by_extended: bool,
    filter_by_relation_block: u32,
    filter_by_relation_block_enabled: bool,
    filter_by_relation_forknum: Option<ForkNumber>,
    filter_by_fpw: bool,
    save_fullpage_path: Option<String>,
}

impl Default for Config {
    fn default() -> Self {
        Config {
            quiet: false,
            bkp_details: false,
            stop_after_records: -1,
            already_displayed_records: 0,
            follow: false,
            stats: false,
            stats_per_record: false,
            filter_by_rmgr: [false; 256],
            filter_by_rmgr_enabled: false,
            filter_by_xid: 0,
            filter_by_xid_enabled: false,
            filter_by_relation: (0, 0, 0),
            filter_by_relation_enabled: false,
            filter_by_extended: false,
            filter_by_relation_block: 0,
            filter_by_relation_block_enabled: false,
            filter_by_relation_forknum: None,
            filter_by_fpw: false,
            save_fullpage_path: None,
        }
    }
}

struct ParsedArgs {
    waldir: Option<String>,
    timeline: u32,
    startptr: XLogRecPtr,
    endptr: XLogRecPtr,
    operands: Vec<String>,
}

fn init_config(cfg: &mut Config) {
    cfg.stop_after_records = -1;
    cfg.filter_by_relation_forknum = None;
}

fn parse_args(args: &[String], cfg: &mut Config, out: &mut ParsedArgs) {
    init_config(cfg);
    let mut i = 0usize;
    let mut no_more_options = false;
    while i < args.len() {
        let arg = args[i].clone();
        if no_more_options || arg == "-" || !arg.starts_with('-') {
            out.operands.push(arg);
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
            let need_arg = |i: &mut usize| -> String {
                if let Some(v) = &inline_val {
                    return v.clone();
                }
                *i += 1;
                if *i >= args.len() {
                    eprintln!("{PROGNAME}: option '--{name}' requires an argument");
                    usage_hint();
                    exit(1);
                }
                args[*i].clone()
            };
            let reject_inline = |inline: &Option<String>| {
                if inline.is_some() {
                    eprintln!("{PROGNAME}: option '--{name}' doesn't allow an argument");
                    usage_hint();
                    exit(1);
                }
            };
            match name {
                "bkp-details" => {
                    reject_inline(&inline_val);
                    cfg.bkp_details = true;
                }
                "block" => {
                    let v = need_arg(&mut i);
                    match scan_u32(&v, 10) {
                        Some(n) if n != INVALID_BLOCK_NUMBER => {
                            cfg.filter_by_relation_block = n;
                            cfg.filter_by_relation_block_enabled = true;
                            cfg.filter_by_extended = true;
                        }
                        _ => {
                            log_error(&format!("invalid block number: \"{v}\""));
                            bad_argument();
                        }
                    }
                }
                "end" => {
                    let v = need_arg(&mut i);
                    cfg_set_lsn(&v, &mut out.endptr, "end");
                }
                "follow" => {
                    reject_inline(&inline_val);
                    cfg.follow = true;
                }
                "fork" => {
                    let v = need_arg(&mut i);
                    match parse_fork_name(&v) {
                        Some(f) => {
                            cfg.filter_by_relation_forknum = Some(f);
                            cfg.filter_by_extended = true;
                        }
                        None => {
                            log_error(&format!("invalid fork name: \"{v}\""));
                            bad_argument();
                        }
                    }
                }
                "fullpage" => {
                    reject_inline(&inline_val);
                    cfg.filter_by_fpw = true;
                }
                "limit" => {
                    let v = need_arg(&mut i);
                    match scan_i32(&v) {
                        Some(n) => cfg.stop_after_records = n,
                        None => {
                            log_error(&format!("invalid value \"{v}\" for option -n/--limit"));
                            bad_argument();
                        }
                    }
                }
                "path" => {
                    out.waldir = Some(need_arg(&mut i));
                }
                "pgdata" => {
                    out.waldir = Some(need_arg(&mut i));
                }
                "quiet" => {
                    reject_inline(&inline_val);
                    cfg.quiet = true;
                }
                "relation" => {
                    let v = need_arg(&mut i);
                    set_relation(cfg, &v);
                }
                "rmgr" => {
                    let v = need_arg(&mut i);
                    set_rmgr(cfg, &v);
                }
                "start" => {
                    let v = need_arg(&mut i);
                    cfg_set_lsn(&v, &mut out.startptr, "start");
                }
                "timeline" => {
                    let v = need_arg(&mut i);
                    match parse_timeline(&v) {
                        Ok(n) => out.timeline = n,
                        Err(TimelineParse::Invalid) => {
                            log_error(&format!("invalid value \"{v}\" for option -t/--timeline"));
                            bad_argument();
                        }
                        Err(TimelineParse::OutOfRange) => {
                            log_error("-t/--timeline must be in range 1..4294967295");
                            bad_argument();
                        }
                    }
                }
                "xid" => {
                    let v = need_arg(&mut i);
                    match scan_u32(&v, 10) {
                        Some(n) => {
                            cfg.filter_by_xid = n;
                            cfg.filter_by_xid_enabled = true;
                        }
                        None => {
                            log_error(&format!("invalid transaction ID specification: \"{v}\""));
                            bad_argument();
                        }
                    }
                }
                "stats" => {
                    cfg.stats = true;
                    cfg.stats_per_record = false;
                    if let Some(v) = inline_val {
                        if v == "record" {
                            cfg.stats_per_record = true;
                        } else if v != "rmgr" {
                            log_error(&format!("unrecognized value for option --stats: {v}"));
                            bad_argument();
                        }
                    }
                }
                "stats-only" => {
                    reject_inline(&inline_val);
                    cfg.stats = true;
                    cfg.stats_per_record = false;
                }
                "save-fullpage" => {
                    cfg.save_fullpage_path = Some(need_arg(&mut i));
                }
                // Long help/version are recognized by getopt_long but absent
                // from the option switch; pg_waldump only handles them as
                // argv[1] and otherwise falls to bad_argument (hint only).
                "help" | "version" => {
                    reject_inline(&inline_val);
                    bad_argument();
                }
                _ => {
                    eprintln!("{PROGNAME}: unrecognized option '--{long}'");
                    usage_hint();
                    exit(1);
                }
            }
            i += 1;
            continue;
        }

        // Short options, possibly bundled.
        let short = &arg[1..];
        let bytes = short.as_bytes();
        let mut pos = 0usize;
        while pos < bytes.len() {
            let c = bytes[pos] as char;
            let take_arg = |pos: usize, i: &mut usize| -> String {
                if pos + 1 < bytes.len() {
                    return short[pos + 1..].to_string();
                }
                *i += 1;
                if *i >= args.len() {
                    eprintln!("{PROGNAME}: option requires an argument -- '{c}'");
                    usage_hint();
                    exit(1);
                }
                args[*i].clone()
            };
            match bytes[pos] {
                b'b' => cfg.bkp_details = true,
                b'q' => cfg.quiet = true,
                b'f' => cfg.follow = true,
                b'w' => cfg.filter_by_fpw = true,
                b'z' => {
                    cfg.stats = true;
                    cfg.stats_per_record = false;
                }
                b'B' => {
                    let v = take_arg(pos, &mut i);
                    match scan_u32(&v, 10) {
                        Some(n) if n != INVALID_BLOCK_NUMBER => {
                            cfg.filter_by_relation_block = n;
                            cfg.filter_by_relation_block_enabled = true;
                            cfg.filter_by_extended = true;
                        }
                        _ => {
                            log_error(&format!("invalid block number: \"{v}\""));
                            bad_argument();
                        }
                    }
                    break;
                }
                b'e' => {
                    let v = take_arg(pos, &mut i);
                    cfg_set_lsn(&v, &mut out.endptr, "end");
                    break;
                }
                b'F' => {
                    let v = take_arg(pos, &mut i);
                    match parse_fork_name(&v) {
                        Some(f) => {
                            cfg.filter_by_relation_forknum = Some(f);
                            cfg.filter_by_extended = true;
                        }
                        None => {
                            log_error(&format!("invalid fork name: \"{v}\""));
                            bad_argument();
                        }
                    }
                    break;
                }
                b'n' => {
                    let v = take_arg(pos, &mut i);
                    match scan_i32(&v) {
                        Some(n) => cfg.stop_after_records = n,
                        None => {
                            log_error(&format!("invalid value \"{v}\" for option -n/--limit"));
                            bad_argument();
                        }
                    }
                    break;
                }
                b'p' | b'D' => {
                    out.waldir = Some(take_arg(pos, &mut i));
                    break;
                }
                b'r' => {
                    let v = take_arg(pos, &mut i);
                    set_rmgr(cfg, &v);
                    break;
                }
                b'R' => {
                    let v = take_arg(pos, &mut i);
                    set_relation(cfg, &v);
                    break;
                }
                b's' => {
                    let v = take_arg(pos, &mut i);
                    cfg_set_lsn(&v, &mut out.startptr, "start");
                    break;
                }
                b't' => {
                    let v = take_arg(pos, &mut i);
                    match parse_timeline(&v) {
                        Ok(n) => out.timeline = n,
                        Err(TimelineParse::Invalid) => {
                            log_error(&format!("invalid value \"{v}\" for option -t/--timeline"));
                            bad_argument();
                        }
                        Err(TimelineParse::OutOfRange) => {
                            log_error("-t/--timeline must be in range 1..4294967295");
                            bad_argument();
                        }
                    }
                    break;
                }
                b'x' => {
                    let v = take_arg(pos, &mut i);
                    match scan_u32(&v, 10) {
                        Some(n) => {
                            cfg.filter_by_xid = n;
                            cfg.filter_by_xid_enabled = true;
                        }
                        None => {
                            log_error(&format!("invalid transaction ID specification: \"{v}\""));
                            bad_argument();
                        }
                    }
                    break;
                }
                _ => {
                    eprintln!("{PROGNAME}: invalid option -- '{c}'");
                    usage_hint();
                    exit(1);
                }
            }
            pos += 1;
        }
        i += 1;
    }
}

fn cfg_set_lsn(v: &str, dest: &mut XLogRecPtr, which: &str) {
    match scan_lsn(v) {
        Some(lsn) => *dest = lsn,
        None => {
            log_error(&format!("invalid WAL location: \"{v}\""));
            let _ = which;
            bad_argument();
        }
    }
}

fn set_relation(cfg: &mut Config, v: &str) {
    let parsed = scan_relation(v);
    match parsed {
        Some((spc, db, rel)) if spc != 0 && rel != 0 => {
            cfg.filter_by_relation = (spc, db, rel);
            cfg.filter_by_relation_enabled = true;
            cfg.filter_by_extended = true;
        }
        _ => {
            log_error(&format!("invalid relation specification: \"{v}\""));
            log_error_detail("Expecting \"tablespace OID/database OID/relation filenode\".");
            bad_argument();
        }
    }
}

fn set_rmgr(cfg: &mut Config, optarg: &str) {
    if optarg.eq_ignore_ascii_case("list") {
        for name in waldesc::registered_rmgr_names() {
            println!("{name}");
        }
        exit(0);
    }
    if let Some(rest) = optarg.strip_prefix("custom") {
        if let Some(rmid) = scan_int_width3(rest) {
            if !rmgr::RmgrIdIsCustom(rmid) {
                log_error(&format!(
                    "custom resource manager \"{optarg}\" does not exist"
                ));
                bad_argument();
            }
            cfg.filter_by_rmgr[(rmid & 0xFF) as usize] = true;
            cfg.filter_by_rmgr_enabled = true;
            return;
        }
    }
    if let Some(rmid) = waldesc::registered_rmgr_by_name(optarg) {
        cfg.filter_by_rmgr[rmid as usize] = true;
        cfg.filter_by_rmgr_enabled = true;
    } else {
        log_error(&format!("resource manager \"{optarg}\" does not exist"));
        bad_argument();
    }
}

fn parse_fork_name(name: &str) -> Option<ForkNumber> {
    match name {
        "main" => Some(ForkNumber::MAIN_FORKNUM),
        "fsm" => Some(ForkNumber::FSM_FORKNUM),
        "vm" => Some(ForkNumber::VISIBILITYMAP_FORKNUM),
        "init" => Some(ForkNumber::INIT_FORKNUM),
        _ => None,
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum TimelineParse {
    Invalid,
    OutOfRange,
}

/// C strtoul(optarg, &endptr, 0) with trailing-whitespace-only acceptance,
/// then range 1..UINT_MAX.
fn parse_timeline(s: &str) -> Result<u32, TimelineParse> {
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
    let mut base = 10u64;
    let digits_start;
    if i < b.len() && b[i] == b'0' {
        if i + 1 < b.len() && (b[i + 1] == b'x' || b[i + 1] == b'X') {
            // 0x prefix only counts when at least one hex digit follows;
            // otherwise strtoul base 0 consumes the leading 0 only.
            if i + 2 < b.len() && (b[i + 2] as char).is_ascii_hexdigit() {
                base = 16;
                i += 2;
                digits_start = i;
            } else {
                digits_start = i;
            }
        } else {
            base = 8;
            digits_start = i;
        }
    } else {
        digits_start = i;
    }
    let mut j = digits_start;
    let mut val: u64 = 0;
    let mut overflow = false;
    while j < b.len() {
        let d = match b[j] {
            b'0'..=b'9' => (b[j] - b'0') as u64,
            b'a'..=b'f' => (b[j] - b'a' + 10) as u64,
            b'A'..=b'F' => (b[j] - b'A' + 10) as u64,
            _ => break,
        };
        if d >= base {
            break;
        }
        val = match val.checked_mul(base).and_then(|x| x.checked_add(d)) {
            Some(v) => v,
            None => {
                overflow = true;
                u64::MAX
            }
        };
        j += 1;
    }
    if j == digits_start {
        // No conversion. strtoul leaves endptr at the original string, then
        // the C caller skips trailing whitespace and checks for NUL.
        if s.chars().all(|c| c.is_ascii_whitespace()) {
            return Err(TimelineParse::OutOfRange);
        }
        return Err(TimelineParse::Invalid);
    }
    while j < b.len() && b[j].is_ascii_whitespace() {
        j += 1;
    }
    if j != b.len() {
        return Err(TimelineParse::Invalid);
    }
    if overflow {
        return Err(TimelineParse::OutOfRange);
    }
    if neg {
        val = val.wrapping_neg();
    }
    if val < 1 || val > u32::MAX as u64 {
        return Err(TimelineParse::OutOfRange);
    }
    Ok(val as u32)
}

struct Scanner<'a> {
    b: &'a [u8],
    i: usize,
}

impl<'a> Scanner<'a> {
    fn new(s: &'a str) -> Self {
        Scanner {
            b: s.as_bytes(),
            i: 0,
        }
    }
    fn skip_ws(&mut self) {
        while self.i < self.b.len() && self.b[self.i].is_ascii_whitespace() {
            self.i += 1;
        }
    }
    fn parse_u32(
        &mut self,
        radix: u32,
        allow_prefix: bool,
        max_digits: Option<usize>,
    ) -> Option<u32> {
        self.skip_ws();
        let mut neg = false;
        if self.i < self.b.len() && (self.b[self.i] == b'+' || self.b[self.i] == b'-') {
            neg = self.b[self.i] == b'-';
            self.i += 1;
        }
        if allow_prefix
            && radix == 16
            && self.i + 1 < self.b.len()
            && self.b[self.i] == b'0'
            && (self.b[self.i + 1] == b'x' || self.b[self.i + 1] == b'X')
        {
            self.i += 2;
        }
        let start = self.i;
        let mut val: u32 = 0;
        while self.i < self.b.len() {
            if let Some(max) = max_digits {
                if self.i - start >= max {
                    break;
                }
            }
            let d = match self.b[self.i] {
                b'0'..=b'9' => (self.b[self.i] - b'0') as u32,
                b'a'..=b'f' => (self.b[self.i] - b'a' + 10) as u32,
                b'A'..=b'F' => (self.b[self.i] - b'A' + 10) as u32,
                _ => break,
            };
            if d >= radix {
                break;
            }
            val = val.wrapping_mul(radix).wrapping_add(d);
            self.i += 1;
        }
        if self.i == start {
            return None;
        }
        if neg {
            val = val.wrapping_neg();
        }
        Some(val)
    }
}

fn scan_u32(s: &str, radix: u32) -> Option<u32> {
    let mut sc = Scanner::new(s);
    sc.parse_u32(radix, radix == 16, None)
}

fn scan_i32(s: &str) -> Option<i32> {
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
    let start = i;
    let mut val: i64 = 0;
    while i < b.len() && b[i].is_ascii_digit() {
        val = val.wrapping_mul(10).wrapping_add((b[i] - b'0') as i64);
        i += 1;
    }
    if i == start {
        return None;
    }
    if neg {
        val = val.wrapping_neg();
    }
    Some(val as i32)
}

fn scan_lsn(s: &str) -> Option<u64> {
    let mut sc = Scanner::new(s);
    let hi = sc.parse_u32(16, true, None)?;
    if sc.i >= sc.b.len() || sc.b[sc.i] != b'/' {
        return None;
    }
    sc.i += 1;
    let lo = sc.parse_u32(16, true, None)?;
    Some(((hi as u64) << 32) | lo as u64)
}

fn scan_relation(s: &str) -> Option<(u32, u32, u32)> {
    let mut sc = Scanner::new(s);
    let a = sc.parse_u32(10, false, None)?;
    if sc.i >= sc.b.len() || sc.b[sc.i] != b'/' {
        return None;
    }
    sc.i += 1;
    let b = sc.parse_u32(10, false, None)?;
    if sc.i >= sc.b.len() || sc.b[sc.i] != b'/' {
        return None;
    }
    sc.i += 1;
    let c = sc.parse_u32(10, false, None)?;
    Some((a, b, c))
}

/// C sscanf(rest, "%03d", &rmid) == 1 for the custom### form: optional sign,
/// up to three decimal characters, trailing bytes ignored.
fn scan_int_width3(s: &str) -> Option<i32> {
    let b = s.as_bytes();
    let mut i = 0usize;
    while i < b.len() && b[i].is_ascii_whitespace() {
        i += 1;
    }
    let mut neg = false;
    let mut consumed = 0usize;
    if i < b.len() && (b[i] == b'+' || b[i] == b'-') && consumed < 3 {
        neg = b[i] == b'-';
        i += 1;
        consumed += 1;
    }
    let start = i;
    let mut val: i64 = 0;
    while i < b.len() && consumed < 3 && b[i].is_ascii_digit() {
        val = val * 10 + (b[i] - b'0') as i64;
        i += 1;
        consumed += 1;
    }
    if i == start {
        return None;
    }
    if neg {
        val = -val;
    }
    Some(val as i32)
}

fn is_power_of_two(x: u32) -> bool {
    x > 0 && (x & (x - 1)) == 0
}

fn is_valid_wal_seg_size(size: u32) -> bool {
    is_power_of_two(size) && (WAL_SEG_MIN_SIZE..=WAL_SEG_MAX_SIZE).contains(&size)
}

fn is_xlog_file_name(name: &str) -> bool {
    name.len() == XLOG_FNAME_LEN
        && name
            .bytes()
            .all(|b| b.is_ascii_digit() || (b'A'..=b'F').contains(&b))
}

fn split_path(path: &str) -> (Option<String>, String) {
    match path.rfind('/') {
        Some(idx) => (Some(path[..idx].to_string()), path[idx + 1..].to_string()),
        None => (None, path.to_string()),
    }
}

fn os_error_kind(e: &io::Error) -> io::ErrorKind {
    e.kind()
}

fn open_file_in_directory(directory: &str, fname: &str) -> Option<File> {
    let fpath = format!("{directory}/{fname}");
    match File::open(&fpath) {
        Ok(f) => Some(f),
        Err(e) if os_error_kind(&e) == io::ErrorKind::NotFound => None,
        Err(e) => pg_fatal(&format!(
            "could not open file \"{fname}\": {}",
            os_error(&e)
        )),
    }
}

fn search_directory(directory: &str, fname: Option<&str>, wal_seg_sz: &mut i32) -> bool {
    let chosen: String;
    let file: File;
    match fname {
        Some(name) => {
            chosen = name.to_string();
            match open_file_in_directory(directory, &chosen) {
                Some(f) => file = f,
                None => return false,
            }
        }
        None => {
            let rd = match fs::read_dir(directory) {
                Ok(rd) => rd,
                Err(_) => return false,
            };
            let mut found: Option<(String, File)> = None;
            for ent in rd {
                let ent = match ent {
                    Ok(e) => e,
                    Err(_) => continue,
                };
                let name = ent.file_name().to_string_lossy().into_owned();
                if is_xlog_file_name(&name) {
                    match open_file_in_directory(directory, &name) {
                        Some(f) => found = Some((name, f)),
                        None => return false,
                    }
                    break;
                }
            }
            match found {
                Some((n, f)) => {
                    chosen = n;
                    file = f;
                }
                None => return false,
            }
        }
    }

    let mut buf = [0u8; XLOG_BLCKSZ];
    let mut file = file;
    let mut n = 0usize;
    loop {
        match file.read(&mut buf[n..]) {
            Ok(0) => break,
            Ok(k) => {
                n += k;
                if n == XLOG_BLCKSZ {
                    break;
                }
            }
            Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
            Err(e) => pg_fatal(&format!(
                "could not read file \"{chosen}\": {}",
                os_error(&e)
            )),
        }
    }
    if n != XLOG_BLCKSZ {
        pg_fatal(&format!(
            "could not read file \"{chosen}\": read {n} of {XLOG_BLCKSZ}"
        ));
    }
    let seg_size = u32::from_ne_bytes([buf[32], buf[33], buf[34], buf[35]]);
    if !is_valid_wal_seg_size(seg_size) {
        if seg_size == 1 {
            log_error(&format!(
                "invalid WAL segment size in WAL file \"{chosen}\" ({seg_size} byte)"
            ));
        } else {
            log_error(&format!(
                "invalid WAL segment size in WAL file \"{chosen}\" ({seg_size} bytes)"
            ));
        }
        log_error_detail("The WAL segment size must be a power of two between 1 MB and 1 GB.");
        exit(1);
    }
    *wal_seg_sz = seg_size as i32;
    true
}

fn identify_target_directory(
    directory: Option<&str>,
    fname: Option<&str>,
    wal_seg_sz: &mut i32,
) -> Result<String, String> {
    if let Some(dir) = directory {
        if search_directory(dir, fname, wal_seg_sz) {
            return Ok(dir.to_string());
        }
        let fpath = format!("{dir}/{XLOGDIR}");
        if search_directory(&fpath, fname, wal_seg_sz) {
            return Ok(fpath);
        }
    } else {
        if search_directory(".", fname, wal_seg_sz) {
            return Ok(".".to_string());
        }
        if search_directory(XLOGDIR, fname, wal_seg_sz) {
            return Ok(XLOGDIR.to_string());
        }
        if let Ok(datadir) = std::env::var("PGDATA") {
            let fpath = format!("{datadir}/{XLOGDIR}");
            if search_directory(&fpath, fname, wal_seg_sz) {
                return Ok(fpath);
            }
        }
    }
    match fname {
        Some(f) => Err(format!("could not locate WAL file \"{f}\"")),
        None => Err("could not find any WAL file".to_string()),
    }
}

fn xlog_segments_per_xlog_id(wal_segsz_bytes: i32) -> u64 {
    0x1_0000_0000u64 / wal_segsz_bytes as u64
}

fn xlog_file_name(tli: TimeLineID, segno: XLogSegNo, wal_segsz_bytes: i32) -> String {
    let per = xlog_segments_per_xlog_id(wal_segsz_bytes);
    format!(
        "{tli:08X}{:08X}{:08X}",
        (segno / per) as u32,
        (segno % per) as u32
    )
}

fn xl_segment_offset(xlogptr: XLogRecPtr, wal_segsz_bytes: i32) -> u32 {
    (xlogptr & (wal_segsz_bytes as u64 - 1)) as u32
}

fn xl_byte_in_seg(xlogptr: XLogRecPtr, segno: XLogSegNo, wal_segsz_bytes: i32) -> bool {
    xlogptr / wal_segsz_bytes as u64 == segno
}

fn xlog_from_filename(fname: &str, wal_segsz_bytes: i32) -> (TimeLineID, XLogSegNo) {
    let mut b = [0u8; XLOG_FNAME_LEN];
    let src = fname.as_bytes();
    let n = src.len().min(XLOG_FNAME_LEN);
    b[..n].copy_from_slice(&src[..n]);
    let parse8 = |s: &[u8]| -> u32 {
        let mut v: u32 = 0;
        for &c in s {
            let d = match c {
                b'0'..=b'9' => (c - b'0') as u32,
                b'a'..=b'f' => (c - b'a' + 10) as u32,
                b'A'..=b'F' => (c - b'A' + 10) as u32,
                _ => 0,
            };
            v = v.wrapping_mul(16).wrapping_add(d);
        }
        v
    };
    let tli = parse8(&b[0..8]);
    let log = parse8(&b[8..16]);
    let seg = parse8(&b[16..24]);
    let per = xlog_segments_per_xlog_id(wal_segsz_bytes);
    (tli, log as u64 * per + seg as u64)
}

fn create_fullpage_directory(path: &str) {
    match fs::metadata(path) {
        Err(e) if e.kind() == io::ErrorKind::NotFound => {
            if let Err(e) = fs::create_dir_all(path) {
                pg_fatal(&format!(
                    "could not create directory \"{path}\": {}",
                    os_error(&e)
                ));
            }
        }
        Err(e) => pg_fatal(&format!(
            "could not access directory \"{path}\": {}",
            os_error(&e)
        )),
        Ok(meta) => {
            if !meta.is_dir() {
                pg_fatal(&format!("directory \"{path}\" exists but is not empty"));
            }
            match fs::read_dir(path) {
                Err(e) => pg_fatal(&format!(
                    "could not access directory \"{path}\": {}",
                    os_error(&e)
                )),
                Ok(mut rd) => {
                    if rd.next().is_some() {
                        pg_fatal(&format!("directory \"{path}\" exists but is not empty"));
                    }
                }
            }
        }
    }
}

struct WalDirSource {
    dir: String,
    seg_size: i32,
    timeline: TimeLineID,
    file: Option<File>,
    open_segno: XLogSegNo,
    endptr: XLogRecPtr,
    endptr_reached: bool,
}

impl WalDirSource {
    /// True when every byte from `from` through the end of the requested scan
    /// range is zero. The end is the explicit `--end`/positional segment
    /// boundary, or the end of the segment containing `from` when the scan
    /// had no explicit end. Missing/truncated files return false so the
    /// reader's original error is preserved.
    fn is_zero_tail(&self, from: XLogRecPtr) -> bool {
        if from == 0 {
            return false;
        }
        let seg_size = self.seg_size as u64;
        let range_end = if self.endptr != 0 {
            self.endptr
        } else {
            (from / seg_size + 1) * seg_size
        };
        if from >= range_end {
            return false;
        }
        let mut buf = [0u8; 64 * 1024];
        let mut pos = from;
        while pos < range_end {
            let segno = pos / seg_size;
            let off = pos % seg_size;
            let seg_end = range_end.min((segno + 1) * seg_size);
            let fname = xlog_file_name(self.timeline, segno, self.seg_size);
            let path = format!("{}/{}", self.dir, fname);
            let mut file = match File::open(&path) {
                Ok(f) => f,
                Err(_) => return false,
            };
            if let Err(e) = file.seek(SeekFrom::Start(off)) {
                if e.kind() == io::ErrorKind::Interrupted {
                    continue;
                }
                return false;
            }
            let mut remaining = (seg_end - pos) as usize;
            while remaining > 0 {
                let want = remaining.min(buf.len());
                match file.read(&mut buf[..want]) {
                    Ok(0) => return false,
                    Ok(n) => {
                        if buf[..n].iter().any(|&b| b != 0) {
                            return false;
                        }
                        remaining -= n;
                    }
                    Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
                    Err(_) => return false,
                }
            }
            pos = seg_end;
        }
        true
    }

    fn open_segment(&mut self, v: &mut ReaderView, segno: XLogSegNo) -> PgResult<()> {
        if self.file.is_some() {
            self.file = None;
        }
        let fname = xlog_file_name(self.timeline, segno, self.seg_size);
        let path = format!("{}/{}", self.dir, fname);
        let mut last_enoent: Option<io::Error> = None;
        for _ in 0..10 {
            match File::open(&path) {
                Ok(f) => {
                    self.file = Some(f);
                    self.open_segno = segno;
                    v.seg.ws_tli = self.timeline;
                    v.seg.ws_segno = segno;
                    v.seg.ws_file = -1;
                    return Ok(());
                }
                Err(e) if e.kind() == io::ErrorKind::NotFound => {
                    last_enoent = Some(e);
                    std::thread::sleep(Duration::from_millis(500));
                }
                Err(e) => {
                    return Err(fatal_err(format!(
                        "could not open file \"{fname}\": {}",
                        os_error(&e)
                    )));
                }
            }
        }
        let errtext = match &last_enoent {
            Some(e) => os_error(e),
            None => "No such file or directory".to_string(),
        };
        Err(fatal_err(format!(
            "could not find file \"{fname}\": {errtext}"
        )))
    }
}

impl XLogSegmentRoutine for WalDirSource {
    fn segment_open(
        &mut self,
        _v: &mut ReaderView,
        _next_seg_no: XLogSegNo,
        _tli: &mut TimeLineID,
    ) -> PgResult<()> {
        Ok(())
    }
    fn segment_close(&mut self, v: &mut ReaderView) {
        self.file = None;
        v.seg.ws_file = -1;
    }
}

impl XLogReaderRoutine for WalDirSource {
    fn page_read(
        &mut self,
        v: &mut ReaderView,
        target_page_ptr: XLogRecPtr,
        req_len: i32,
        _target_rec_ptr: XLogRecPtr,
        cur_page: &mut [u8],
    ) -> PgResult<i32> {
        let count: i32 = if self.endptr != 0 {
            if target_page_ptr + XLOG_BLCKSZ as u64 <= self.endptr {
                XLOG_BLCKSZ as i32
            } else if target_page_ptr + req_len as u64 <= self.endptr {
                (self.endptr - target_page_ptr) as i32
            } else {
                self.endptr_reached = true;
                return Ok(-1);
            }
        } else {
            XLOG_BLCKSZ as i32
        };

        let mut recptr = target_page_ptr;
        let mut nbytes = count as usize;
        let mut p = 0usize;
        while nbytes > 0 {
            let segno = recptr / self.seg_size as u64;
            let startoff = xl_segment_offset(recptr, self.seg_size) as usize;
            if self.file.is_none() || self.open_segno != segno {
                self.open_segment(v, segno)?;
            }
            let segbytes = nbytes.min(self.seg_size as usize - startoff);
            let fname = xlog_file_name(self.timeline, segno, self.seg_size);
            let file = match self.file.as_mut() {
                Some(f) => f,
                None => return Ok(-1),
            };
            if let Err(e) = file.seek(SeekFrom::Start(startoff as u64)) {
                return Err(fatal_err(format!(
                    "could not read from file \"{fname}\", offset {startoff}: {}",
                    os_error(&e)
                )));
            }
            match file.read(&mut cur_page[p..p + segbytes]) {
                Ok(0) => {
                    return Err(fatal_err(format!(
                        "could not read from file \"{fname}\", offset {startoff}: read 0 of {segbytes}"
                    )));
                }
                Ok(n) => {
                    recptr += n as u64;
                    nbytes -= n;
                    p += n;
                }
                Err(e) => {
                    return Err(fatal_err(format!(
                        "could not read from file \"{fname}\", offset {startoff}: {}",
                        os_error(&e)
                    )));
                }
            }
        }
        v.seg.ws_tli = self.timeline;
        Ok(count)
    }
}

fn record_matches_relation_block(
    reader: &XLogReaderState<'_>,
    match_locator: (u32, u32, u32),
    match_block: Option<u32>,
    match_fork: Option<ForkNumber>,
) -> bool {
    let max_block_id = reader.XLogRecMaxBlockId();
    if max_block_id < 0 {
        return false;
    }
    for block_id in 0..=max_block_id {
        let Some((loc, fork, blk, _)) = reader.XLogRecGetBlockTagExtended(block_id as u8) else {
            continue;
        };
        if (match_fork.is_none() || match_fork == Some(fork))
            && (match_locator == (0, 0, 0)
                || match_locator == (loc.spcOid, loc.dbOid, loc.relNumber))
            && (match_block.is_none() || match_block == Some(blk))
        {
            return true;
        }
    }
    false
}

fn record_has_fpw(reader: &XLogReaderState<'_>) -> bool {
    let max_block_id = reader.XLogRecMaxBlockId();
    if max_block_id < 0 {
        return false;
    }
    for block_id in 0..=max_block_id {
        let id = block_id as u8;
        if !reader.XLogRecHasBlockRef(id) {
            continue;
        }
        if reader.XLogRecHasBlockImage(id) {
            return true;
        }
    }
    false
}

fn save_fpws(reader: &mut XLogReaderState<'_>, savepath: &str) -> Result<(), String> {
    const FORK_NAMES: [&str; 4] = ["main", "fsm", "vm", "init"];
    let max_block_id = reader.XLogRecMaxBlockId();
    if max_block_id < 0 {
        return Ok(());
    }
    for block_id in 0..=max_block_id {
        let id = block_id as u8;
        if !reader.XLogRecHasBlockRef(id) || !reader.XLogRecHasBlockImage(id) {
            continue;
        }
        let mut page = [0u8; types_core::BLCKSZ];
        if !reader.RestoreBlockImage(id, &mut page) {
            let msg = reader.errormsg_buf_raw().unwrap_or_default().to_string();
            return Err(msg);
        }
        let (rnode, fork, blk, _) = match reader.XLogRecGetBlockTagExtended(id) {
            Some(v) => v,
            None => return Err("could not locate backup block".to_string()),
        };
        let fork_name = match fork {
            ForkNumber::MAIN_FORKNUM => FORK_NAMES[0],
            ForkNumber::FSM_FORKNUM => FORK_NAMES[1],
            ForkNumber::VISIBILITYMAP_FORKNUM => FORK_NAMES[2],
            ForkNumber::INIT_FORKNUM => FORK_NAMES[3],
            ForkNumber::InvalidForkNumber => {
                return Err(format!("invalid fork number: {}", fork as i32 as u32));
            }
        };
        let lsn = reader.v.ReadRecPtr;
        let filename = format!(
            "{savepath}/{:08X}-{:08X}-{:08X}.{}.{}.{}.{}_{}",
            reader.v.seg.ws_tli,
            (lsn >> 32) as u32,
            lsn as u32,
            rnode.spcOid,
            rnode.dbOid,
            rnode.relNumber,
            blk,
            fork_name
        );
        let mut file = match File::create(&filename) {
            Ok(f) => f,
            Err(e) => {
                return Err(format!(
                    "could not open file \"{filename}\": {}",
                    os_error(&e)
                ));
            }
        };
        if let Err(e) = file.write_all(&page) {
            return Err(format!(
                "could not write file \"{filename}\": {}",
                os_error(&e)
            ));
        }
        if let Err(e) = file.flush() {
            return Err(format!(
                "could not close file \"{filename}\": {}",
                os_error(&e)
            ));
        }
    }
    Ok(())
}

fn dump_stats_row(
    out: &mut impl Write,
    name: &str,
    n: u64,
    total_count: u64,
    rec_len: u64,
    total_rec_len: u64,
    fpi_len: u64,
    total_fpi_len: u64,
    tot_len: u64,
    total_len: u64,
) {
    let n_pct = if total_count != 0 {
        100.0 * n as f64 / total_count as f64
    } else {
        0.0
    };
    let rec_len_pct = if total_rec_len != 0 {
        100.0 * rec_len as f64 / total_rec_len as f64
    } else {
        0.0
    };
    let fpi_len_pct = if total_fpi_len != 0 {
        100.0 * fpi_len as f64 / total_fpi_len as f64
    } else {
        0.0
    };
    let tot_len_pct = if total_len != 0 {
        100.0 * tot_len as f64 / total_len as f64
    } else {
        0.0
    };
    let _ = writeln!(
        out,
        "{name:<27} {:>20} ({:6.2}) {:>20} ({:6.2}) {:>20} ({:6.2}) {:>20} ({:6.2})",
        n, n_pct, rec_len, rec_len_pct, fpi_len, fpi_len_pct, tot_len, tot_len_pct
    );
}

fn display_stats(out: &mut impl Write, stats: &XLogStats, stats_per_record: bool) {
    if stats.endptr == 0 {
        return;
    }
    let mut total_count: u64 = 0;
    let mut total_rec_len: u64 = 0;
    let mut total_fpi_len: u64 = 0;
    for ri in 0..=xlogstats::RM_MAX_ID {
        if !rmgr::RmgrIdIsValid(ri as i32) {
            continue;
        }
        total_count += stats.rmgr_stats[ri].count;
        total_rec_len += stats.rmgr_stats[ri].rec_len;
        total_fpi_len += stats.rmgr_stats[ri].fpi_len;
    }
    let total_len = total_rec_len + total_fpi_len;

    let _ = writeln!(
        out,
        "WAL statistics between {:X}/{:X} and {:X}/{:X}:",
        (stats.startptr >> 32) as u32,
        stats.startptr as u32,
        (stats.endptr >> 32) as u32,
        stats.endptr as u32
    );

    let header1 = format!(
        "{:<27} {:>20} {:>8} {:>20} {:>8} {:>20} {:>8} {:>20} {:>8}\n",
        "Type", "N", "(%)", "Record size", "(%)", "FPI size", "(%)", "Combined size", "(%)"
    );
    let header2 = format!(
        "{:<27} {:>20} {:>8} {:>20} {:>8} {:>20} {:>8} {:>20} {:>8}\n",
        "----", "-", "---", "-----------", "---", "--------", "---", "-------------", "---"
    );
    let _ = out.write_all(header1.as_bytes());
    let _ = out.write_all(header2.as_bytes());

    for ri in 0..=xlogstats::RM_MAX_ID {
        if !rmgr::RmgrIdIsValid(ri as i32) {
            continue;
        }
        let (builtin, rm_name) = waldesc::rmgr_display(ri as u8);
        if !stats_per_record {
            let rs = &stats.rmgr_stats[ri];
            let tot_len = rs.rec_len + rs.fpi_len;
            if rmgr::RmgrIdIsCustom(ri as i32) && rs.count == 0 {
                continue;
            }
            dump_stats_row(
                out,
                &rm_name,
                rs.count,
                total_count,
                rs.rec_len,
                total_rec_len,
                rs.fpi_len,
                total_fpi_len,
                tot_len,
                total_len,
            );
        } else {
            for rj in 0..xlogstats::MAX_XLINFO_TYPES {
                let rs: &XLogRecStats = &stats.record_stats[ri][rj];
                if rs.count == 0 {
                    continue;
                }
                let id: String = match builtin.and_then(|d| (d.rm_identify)((rj << 4) as u8)) {
                    Some(id) => id.to_string(),
                    None => format!("UNKNOWN ({:x})", rj << 4),
                };
                let name = format!("{rm_name}/{id}");
                let tot_len = rs.rec_len + rs.fpi_len;
                dump_stats_row(
                    out,
                    &name,
                    rs.count,
                    total_count,
                    rs.rec_len,
                    total_rec_len,
                    rs.fpi_len,
                    total_fpi_len,
                    tot_len,
                    total_len,
                );
            }
        }
    }

    let sep = format!(
        "{:<27} {:>20} {:>8} {:>20} {:>8} {:>20} {:>8} {:>20}\n",
        "", "--------", "", "--------", "", "--------", "", "--------"
    );
    let _ = out.write_all(sep.as_bytes());

    let rec_len_pct = if total_len != 0 {
        100.0 * total_rec_len as f64 / total_len as f64
    } else {
        0.0
    };
    let fpi_len_pct = if total_len != 0 {
        100.0 * total_fpi_len as f64 / total_len as f64
    } else {
        0.0
    };
    let rec_pct = format!("[{rec_len_pct:.2}%]");
    let fpi_pct = format!("[{fpi_len_pct:.2}%]");
    let _ = writeln!(
        out,
        "{:<27} {:>20} {:<9}{:>20} {:<9}{:>20} {:<9}{:>20} {:<6}",
        "Total",
        stats.count,
        "",
        total_rec_len,
        rec_pct,
        total_fpi_len,
        fpi_pct,
        total_len,
        "[100%]"
    );
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn lsn_and_relation_scans_follow_c_sscanf() {
        assert_eq!(scan_lsn("0/02000028"), Some(0x0200_0028));
        assert_eq!(scan_lsn("1/0"), Some(0x1_0000_0000));
        assert_eq!(scan_lsn("bad"), None);
        assert_eq!(scan_lsn("0/"), None);
        assert_eq!(scan_relation("1663/5/16384"), Some((1663, 5, 16384)));
        assert_eq!(scan_relation("1/2"), None);
        assert_eq!(scan_u32("4294967295", 10), Some(u32::MAX));
        assert_eq!(scan_i32("-1"), Some(-1));
        assert_eq!(scan_i32("3x"), Some(3));
    }

    #[test]
    fn timeline_parse_matches_strtoul_base_zero() {
        assert_eq!(parse_timeline("1"), Ok(1));
        assert_eq!(parse_timeline("0x10"), Ok(16));
        assert_eq!(parse_timeline(" 016 "), Ok(14));
        assert_eq!(parse_timeline("0"), Err(TimelineParse::OutOfRange));
        assert_eq!(parse_timeline("-1"), Err(TimelineParse::OutOfRange));
        assert_eq!(parse_timeline("x"), Err(TimelineParse::Invalid));
        assert_eq!(parse_timeline("1x"), Err(TimelineParse::Invalid));
        assert_eq!(parse_timeline(""), Err(TimelineParse::OutOfRange));
    }

    #[test]
    fn custom_rmgr_width_three() {
        assert_eq!(scan_int_width3("128"), Some(128));
        assert_eq!(scan_int_width3("999"), Some(999));
        assert_eq!(scan_int_width3("abc"), None);
        assert_eq!(scan_int_width3("12x"), Some(12));
    }

    #[test]
    fn segment_size_and_names() {
        assert!(is_valid_wal_seg_size(1024 * 1024));
        assert!(!is_valid_wal_seg_size(512 * 1024));
        assert!(!is_valid_wal_seg_size(3 * 1024 * 1024));
        assert_eq!(
            xlog_file_name(1, 2, 16 * 1024 * 1024),
            "000000010000000000000002"
        );
        let (tli, segno) = xlog_from_filename("000000010000000000000002", 16 * 1024 * 1024);
        assert_eq!((tli, segno), (1, 2));
        assert!(is_xlog_file_name("00000001000000000000000A"));
        assert!(!is_xlog_file_name("00000001000000000000000a"));
        assert_eq!(
            split_path("dir/000000010000000000000001").0.as_deref(),
            Some("dir")
        );
        assert_eq!(split_path("foo").0, None);
    }
}
