//! Shared frontend WAL-record rendering for the `waldesc` development oracle
//! and the `pg_waldump` CLI. The record line format is byte-compatible with
//! PG18 pg_waldump: header fields, the rmgr `rm_identify`/`rm_desc` call,
//! and `XLogRecGetBlockRefInfo`.

#![allow(non_snake_case)]
#![allow(non_upper_case_globals)]

use stringinfo::StringInfo;
use types_core::TimestampTz;
use types_error::PgError;
use xlogreader::XLogReaderState;

// pg_waldump/compat.c timestamptz_to_str: localtime + strftime, frontend
// flavor (the backend flavor prints ISO +TZ offsets instead).
pub const USECS_PER_SEC: i64 = 1_000_000;
pub const PG_EPOCH_OFFSET: i64 = 946_684_800; // (POSTGRES_EPOCH_JDATE - UNIX_EPOCH_JDATE) * SECS_PER_DAY

// pg_waldump/compat.c timestamptz_to_time_t: C integer division truncates
// toward zero, so a pre-2000 timestamp keeps its (negative) fraction.
pub fn timestamptz_to_time_t(t: TimestampTz) -> i64 {
    t / USECS_PER_SEC + PG_EPOCH_OFFSET
}

pub fn frontend_timestamptz_to_str(
    t: TimestampTz,
    out: &mut [u8; rmgrdesc::MAXDATELEN + 1],
) -> usize {
    let time = timestamptz_to_time_t(t) as libc::time_t;
    // SAFETY: localtime_r with valid out-param; strftime with NUL-terminated fmt.
    unsafe {
        let mut tm: libc::tm = std::mem::zeroed();
        if libc::localtime_r(&time, &mut tm).is_null() {
            return 0;
        }
        let mut ts = [0u8; rmgrdesc::MAXDATELEN + 1];
        let mut zone = [0u8; rmgrdesc::MAXDATELEN + 1];
        let n = libc::strftime(
            ts.as_mut_ptr() as *mut libc::c_char,
            ts.len(),
            c"%Y-%m-%d %H:%M:%S".as_ptr(),
            &tm,
        );
        let zn = libc::strftime(
            zone.as_mut_ptr() as *mut libc::c_char,
            zone.len(),
            c"%Z".as_ptr(),
            &tm,
        );
        // C: snprintf("%s.%06d %s", ts, (int)(t % USECS_PER_SEC), zone)
        let s = format!(
            "{}.{:06} {}",
            std::str::from_utf8(&ts[..n]).unwrap_or(""),
            t % USECS_PER_SEC,
            std::str::from_utf8(&zone[..zn]).unwrap_or("")
        );
        let b = s.as_bytes();
        let n = b.len().min(rmgrdesc::MAXDATELEN);
        out[..n].copy_from_slice(&b[..n]);
        n
    }
}

/// Install the frontend `timestamptz_to_str` callback used by rmgrdesc.
pub fn install_frontend_timestamptz() {
    rmgrdesc::install_timestamptz_to_str(frontend_timestamptz_to_str);
}

/// C `GetRmgrDesc` over the compiled-in rmgr table: builtins plus the
/// compiled-in pgrcolumnar slot (`RM_PGRC_ID = 150`), else the generated
/// `custom###` name with no desc/identify callbacks (pg_waldump's
/// `default_desc`/`default_identify`).
pub fn rmgr_display(rmid: u8) -> (Option<&'static rmgr::RmgrData>, String) {
    if rmgr::RmgrIdExists(rmid) {
        if let Ok(data) = rmgr::GetRmgr(rmid) {
            return (Some(data), data.rm_name.to_string());
        }
    }
    (None, format!("custom{rmid:03}"))
}

/// Names printed by `--rmgr=list`: every builtin in rmgrlist order, then the
/// pgrust-only compiled-in `pgrc` slot.
pub fn registered_rmgr_names() -> Vec<&'static str> {
    let mut names = Vec::new();
    for rmid in 0..=rmgr::RM_MAX_BUILTIN_ID {
        if let Ok(data) = rmgr::GetRmgr(rmid as u8) {
            names.push(data.rm_name);
        }
    }
    if !names.contains(&rmgr::PGRC_RMGR.rm_name) {
        names.push(rmgr::PGRC_RMGR.rm_name);
    }
    names
}

/// Resolve a builtin (or the compiled-in `pgrc`) resource manager name
/// case-insensitively, matching pg_waldump's `pg_strcasecmp` lookup.
pub fn registered_rmgr_by_name(name: &str) -> Option<u8> {
    for rmid in 0..=rmgr::RM_MAX_BUILTIN_ID {
        if let Ok(data) = rmgr::GetRmgr(rmid as u8) {
            if data.rm_name.eq_ignore_ascii_case(name) {
                return Some(rmid as u8);
            }
        }
    }
    if rmgr::PGRC_RMGR.rm_name.eq_ignore_ascii_case(name) {
        return Some(types_core::RM_PGRC_ID);
    }
    None
}

/// Errors returned while formatting a record line. The buffer always holds
/// the bytes that were successfully formatted before the error.
#[derive(Default)]
pub struct RecordFormatOutcome {
    pub append_error: Option<Box<PgError>>,
    pub rm_desc_error: Option<Box<PgError>>,
    pub block_ref_error: Option<Box<PgError>>,
}

fn append(buf: &mut StringInfo<'_>, out: &mut RecordFormatOutcome, s: &str) {
    if out.append_error.is_some() {
        return;
    }
    if let Err(e) = buf.append_str(s) {
        out.append_error = Some(e);
    }
}

/// Render one `XLogDumpDisplayRecord` line (without the C `printf` newline
/// behavior: the record header/descriptor and block-ref info are appended,
/// where the normal `!bkp_details` block-ref info ends with a newline).
pub fn format_record(
    reader: &XLogReaderState<'_>,
    buf: &mut StringInfo<'_>,
    bkp_details: bool,
) -> RecordFormatOutcome {
    let mut outcome = RecordFormatOutcome::default();
    let rmid = reader.XLogRecGetRmid();
    let (builtin, rm_name) = rmgr_display(rmid);
    let (rec_len, _fpi_len) = xlogstats::XLogRecGetLen(&reader.v);
    let info = reader.XLogRecGetInfo();
    let lsn = reader.v.ReadRecPtr;
    let prev = reader.XLogRecGetPrev();

    let header = format!(
        "rmgr: {:<11} len (rec/tot): {:>6}/{:>6}, tx: {:>10}, lsn: {:X}/{:08X}, prev {:X}/{:08X}, ",
        rm_name,
        rec_len,
        reader.XLogRecGetTotalLen(),
        reader.XLogRecGetXid(),
        (lsn >> 32) as u32,
        lsn as u32,
        (prev >> 32) as u32,
        prev as u32,
    );
    append(buf, &mut outcome, &header);

    match builtin.and_then(|d| (d.rm_identify)(info)) {
        Some(id) => append(buf, &mut outcome, &format!("desc: {id} ")),
        None => append(
            buf,
            &mut outcome,
            &format!("desc: UNKNOWN ({:x}) ", info & 0xF0),
        ),
    }

    if let Some(data) = builtin {
        if let Err(e) = (data.rm_desc)(buf, &reader.v) {
            outcome.rm_desc_error = Some(e);
        }
    } else {
        append(buf, &mut outcome, &format!("rmid: {rmid}"));
    }

    if let Err(e) =
        rmgrdesc::xlogdesc::XLogRecGetBlockRefInfo(&reader.v, true, bkp_details, buf, None)
    {
        outcome.block_ref_error = Some(e);
    }
    outcome
}

#[cfg(test)]
mod truncation_tests {
    // compat.c:31 divides toward zero: -1 us is second 0 of the epoch, not
    // second -1 (div_euclid printed one second early for every t < 0).
    #[test]
    fn pre_epoch_microseconds_truncate_toward_zero() {
        assert_eq!(super::timestamptz_to_time_t(-1), super::PG_EPOCH_OFFSET);
        assert_eq!(
            super::timestamptz_to_time_t(-999_999),
            super::PG_EPOCH_OFFSET
        );
        assert_eq!(
            super::timestamptz_to_time_t(-1_000_000),
            super::PG_EPOCH_OFFSET - 1
        );
        assert_eq!(
            super::timestamptz_to_time_t(1_500_000),
            super::PG_EPOCH_OFFSET + 1
        );
    }
}

// glibc accepts quoted POSIX TZ abbreviations of any length; tzcode
// platforms (macOS) clip them at 16, so only glibc can fill the buffer.
#[cfg(all(test, target_os = "linux"))]
mod tests {
    // The workspace's libc (0.2.189) does not bind tzset; declare it directly.
    extern "C" {
        fn tzset();
    }

    #[test]
    fn zone_abbreviation_of_maxdatelen_fits_the_strftime_buffer() {
        let abbr = "A".repeat(64);
        let tz = std::ffi::CString::new(format!("<{abbr}>0")).unwrap();
        // SAFETY: NUL-terminated name and value; tzset re-reads TZ.
        unsafe {
            libc::setenv(c"TZ".as_ptr(), tz.as_ptr(), 1);
            tzset();
        }
        let mut out = [0u8; rmgrdesc::MAXDATELEN + 1];
        let n = super::frontend_timestamptz_to_str(0, &mut out);
        let s = std::str::from_utf8(&out[..n]).unwrap().to_string();
        // SAFETY: as above.
        unsafe {
            libc::unsetenv(c"TZ".as_ptr());
            tzset();
        }
        assert_eq!(s, format!("2000-01-01 00:00:00.000000 {abbr}"));
    }
}
