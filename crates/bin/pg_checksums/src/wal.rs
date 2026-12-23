//! Read-only WAL scan for pgrust `pgrcolumnar` `FILE_REF` records.
//!
//! `pg_checksums --check --wal-dir=DIR` uses the referenced file identity
//! carried by `FILE_REF` WAL records to bind archived `.pgrc` parts and
//! `pg_pgrc_spool` entries to the table file they hold and to detect missing
//! archived/spooled references. Only WAL records from the compiled-in `pgrc`
//! resource manager (`RM_PGRC_ID`) whose masked info byte is
//! `XLOG_PGRC_FILE_REF` are decoded; every other record (builtin PostgreSQL
//! records, other `pgrc` record kinds) is skipped without inspecting its
//! payload.
//!
//! Supported WAL scope: exact `<24-hex>` segment file names directly in each
//! `--wal-dir` directory (`.history`, `.backup`, `.partial`, `archive_status`
//! and other files are ignored). Segments are grouped by timeline and scanned
//! in contiguous segment-number runs; all timelines present are scanned.
//! Multi-segment records and clean zeroed WAL tails are handled through the
//! shared `xlogreader` decoder. Everything here is read-only.

use std::collections::BTreeMap;
use std::fs::File;
use std::io::{self, Read, Seek, SeekFrom};
use std::path::Path;

use mcx::MemoryContext;
use pgrc_format::spool::checked_masked_crc;
use pgrc_format::spool::{archive_name, spool_name};
use pgrc_format::wal::{DirLoc, FileRefRec, SmallMasks, XLOG_PGRC_FILE_REF};
use types_core::{RmgrId, TimeLineID, XLogRecPtr, XLogSegNo, RM_PGRC_ID};
use types_error::{PgError, PgResult};
use xlogreader::{
    XLogFileName, XLogReaderRoutine, XLogReaderState, XLogSegmentRoutine, XLOG_PAGE_MAGIC,
};
use xlogreader_seams::{XLogReaderState as ReaderView, XLOG_BLCKSZ};

const XLOG_FNAME_LEN: usize = 24;
const WAL_SEG_MIN_SIZE: u32 = 1024 * 1024;
const WAL_SEG_MAX_SIZE: u32 = 1024 * 1024 * 1024;
/// `XLR_INFO_MASK` in xlogrecord.h: the high nibble carries the rmgr info id.
const XLR_INFO_MASK: u8 = 0x0F;

fn io_error(e: &io::Error) -> String {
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

/// One `FILE_REF` WAL record, reduced to the binding information an offline
/// archive/spool check needs. `timeline`, `lsn`, and `archive_name` come from
/// the WAL segment the record lives in; `dir`/`file_name`/`len`/`crc`/`masks`
/// come from the decoded record payload.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct WalRef {
    pub timeline: TimeLineID,
    pub lsn: XLogRecPtr,
    pub archive_name: String,
    pub spool_name: String,
    pub dir: DirLoc,
    pub file_name: String,
    pub len: u64,
    pub crc: u32,
    pub masks: SmallMasks,
}

impl WalRef {
    pub(crate) fn lsn_text(&self) -> String {
        format!("{:X}/{:08X}", (self.lsn >> 32) as u32, self.lsn as u32)
    }

    pub(crate) fn identity_text(&self) -> String {
        format!(
            "{}/{}/{}/{}",
            self.dir.spc, self.dir.db, self.dir.relnumber, self.file_name
        )
    }
}

/// Check that the bytes at `path` are the file a `FILE_REF` names: same
/// length and same masked CRC with the record's publish-time patch masks.
pub(crate) fn verify_reference_file(path: &str, reference: &WalRef) -> Result<(), String> {
    let bytes =
        std::fs::read(path).map_err(|e| format!("could not read file: {}", io_error(&e)))?;
    if bytes.len() as u64 != reference.len {
        return Err(format!(
            "length {} does not match referenced length {}",
            bytes.len(),
            reference.len
        ));
    }
    match checked_masked_crc(&bytes, &reference.masks) {
        Some(actual) if actual == reference.crc => Ok(()),
        Some(actual) => Err(format!(
            "masked crc {actual:08X} does not match referenced masked crc {:08X}",
            reference.crc
        )),
        None => Err(format!(
            "FILE_REF masks do not fit file length {}",
            bytes.len()
        )),
    }
}

fn is_xlog_file_name(name: &str) -> bool {
    name.len() == XLOG_FNAME_LEN
        && name
            .bytes()
            .all(|b| b.is_ascii_digit() || (b'A'..=b'F').contains(&b))
}

fn is_valid_wal_seg_size(size: u32) -> bool {
    size > 0 && (size & (size - 1)) == 0 && (WAL_SEG_MIN_SIZE..=WAL_SEG_MAX_SIZE).contains(&size)
}

fn xlog_from_filename(fname: &str, seg_size: i32) -> (TimeLineID, XLogSegNo) {
    let parse8 = |s: &str| -> u32 { u32::from_str_radix(s, 16).unwrap_or(0) };
    let tli = parse8(&fname[0..8]);
    let log = parse8(&fname[8..16]) as u64;
    let seg = parse8(&fname[16..24]) as u64;
    let per = 0x1_0000_0000u64 / seg_size as u64;
    (tli, log * per + seg)
}

/// Read the WAL segment size out of a segment's long page header (offset 32 in
/// the first page), matching pg_waldump's WAL-directory discovery.
fn segment_size_of(path: &str, name: &str) -> Result<u32, String> {
    let mut file = File::open(path)
        .map_err(|e| format!("could not open file \"{name}\": {}", io_error(&e)))?;
    let mut buf = [0u8; XLOG_BLCKSZ];
    let mut n = 0usize;
    while n < buf.len() {
        match file.read(&mut buf[n..]) {
            Ok(0) => break,
            Ok(k) => n += k,
            Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
            Err(e) => {
                return Err(format!("could not read file \"{name}\": {}", io_error(&e)));
            }
        }
    }
    if n != XLOG_BLCKSZ {
        return Err(format!(
            "could not read file \"{name}\": read {n} of {XLOG_BLCKSZ}"
        ));
    }
    let magic = u16::from_ne_bytes([buf[0], buf[1]]);
    if magic != XLOG_PAGE_MAGIC {
        return Err(format!(
            "invalid WAL page magic 0x{magic:04X} in file \"{name}\""
        ));
    }
    let seg_size = u32::from_ne_bytes([buf[32], buf[33], buf[34], buf[35]]);
    if !is_valid_wal_seg_size(seg_size) {
        let noun = if seg_size == 1 { "byte" } else { "bytes" };
        return Err(format!(
            "invalid WAL segment size in WAL file \"{name}\" ({seg_size} {noun})\n\
             The WAL segment size must be a power of two between 1 MB and 1 GB."
        ));
    }
    Ok(seg_size)
}

struct WalRunSource {
    dir: String,
    seg_size: i32,
    timeline: TimeLineID,
    file: Option<File>,
    open_segno: XLogSegNo,
    endptr: XLogRecPtr,
}

impl WalRunSource {
    /// True when every byte from `from` to the end of its WAL segment (or
    /// `endptr` if earlier) is zero. The zeroed tail left by a clean shutdown
    /// ends the scan of a segment run: later contiguous segments are recycled
    /// or future segments, not newer records after a zero gap. A missing or
    /// unreadable segment returns false so the reader's error is preserved.
    fn is_zero_tail(&self, from: XLogRecPtr) -> bool {
        if from == 0 || from >= self.endptr {
            return false;
        }
        let seg_size = self.seg_size as u64;
        let segno = from / seg_size;
        let range_end = self.endptr.min((segno + 1) * seg_size);
        if range_end <= from {
            return false;
        }
        let off = from % seg_size;
        let fname = XLogFileName(self.timeline, segno, self.seg_size);
        let path = format!("{}/{}", self.dir, fname);
        let mut file = match File::open(&path) {
            Ok(f) => f,
            Err(_) => return false,
        };
        if file.seek(SeekFrom::Start(off)).is_err() {
            return false;
        }
        let mut buf = [0u8; 64 * 1024];
        let mut remaining = (range_end - from) as usize;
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
        true
    }

    fn open_segment(&mut self, v: &mut ReaderView, segno: XLogSegNo) -> PgResult<()> {
        self.file = None;
        let fname = XLogFileName(self.timeline, segno, self.seg_size);
        let path = format!("{}/{}", self.dir, fname);
        match File::open(&path) {
            Ok(f) => {
                self.file = Some(f);
                self.open_segno = segno;
                v.seg.ws_tli = self.timeline;
                v.seg.ws_segno = segno;
                v.seg.ws_file = -1;
                Ok(())
            }
            Err(e) => Err(fatal_err(format!(
                "could not open file \"{fname}\": {}",
                io_error(&e)
            ))),
        }
    }
}

impl XLogSegmentRoutine for WalRunSource {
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

impl XLogReaderRoutine for WalRunSource {
    fn page_read(
        &mut self,
        v: &mut ReaderView,
        target_page_ptr: XLogRecPtr,
        req_len: i32,
        _target_rec_ptr: XLogRecPtr,
        cur_page: &mut [u8],
    ) -> PgResult<i32> {
        let count: i32 = if target_page_ptr >= self.endptr {
            return Ok(-1);
        } else if target_page_ptr + XLOG_BLCKSZ as u64 <= self.endptr {
            XLOG_BLCKSZ as i32
        } else if req_len > 0 && target_page_ptr + req_len as u64 <= self.endptr {
            (self.endptr - target_page_ptr) as i32
        } else {
            return Ok(-1);
        };

        let mut recptr = target_page_ptr;
        let mut nbytes = count as usize;
        let mut p = 0usize;
        while nbytes > 0 {
            let seg_size = self.seg_size as u64;
            let segno = recptr / seg_size;
            let startoff = (recptr % seg_size) as usize;
            if self.file.is_none() || self.open_segno != segno {
                self.open_segment(v, segno)?;
            }
            let segbytes = nbytes.min(seg_size as usize - startoff);
            let fname = XLogFileName(self.timeline, segno, self.seg_size);
            let file = match self.file.as_mut() {
                Some(f) => f,
                None => return Ok(-1),
            };
            if let Err(e) = file.seek(SeekFrom::Start(startoff as u64)) {
                return Err(fatal_err(format!(
                    "could not read from file \"{fname}\", offset {startoff}: {}",
                    io_error(&e)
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
                        io_error(&e)
                    )));
                }
            }
        }
        v.seg.ws_tli = self.timeline;
        Ok(count)
    }
}

fn scan_run(
    dir: &str,
    seg_size: i32,
    timeline: TimeLineID,
    first_segno: XLogSegNo,
    last_segno: XLogSegNo,
    ctx: &'static MemoryContext,
    refs: &mut BTreeMap<(TimeLineID, XLogRecPtr), WalRef>,
) -> Result<(), String> {
    let startptr = first_segno * seg_size as u64;
    let endptr = (last_segno + 1) * seg_size as u64;
    let mut src = WalRunSource {
        dir: dir.to_string(),
        seg_size,
        timeline,
        file: None,
        open_segno: 0,
        endptr,
    };
    let mut reader = XLogReaderState::allocate(ctx.mcx(), seg_size)
        .map_err(|_| "out of memory while allocating a WAL reading processor".to_string())?;

    let first_record = match reader.XLogFindNextRecord(&mut src, startptr) {
        Ok(r) => r,
        Err(e) => {
            return Err(format!(
                "could not find a valid WAL record after {:X}/{:X}: {}",
                (startptr >> 32) as u32,
                startptr as u32,
                e.message()
            ));
        }
    };
    if first_record == 0 {
        if src.is_zero_tail(startptr) || src.is_zero_tail(startptr + 40) {
            return Ok(());
        }
        return Err(format!(
            "could not find a valid WAL record after {:X}/{:X} in \"{dir}\"",
            (startptr >> 32) as u32,
            startptr as u32
        ));
    }

    loop {
        match reader.XLogReadRecord(&mut src) {
            Ok(Some(_)) => {}
            Ok(None) => {
                let msg = reader.errormsg().map(str::to_owned);
                match msg {
                    None => break,
                    Some(msg) => {
                        let end = reader.v.EndRecPtr;
                        if src.is_zero_tail(end) {
                            break;
                        }
                        let lsn = reader.v.ReadRecPtr;
                        return Err(format!(
                            "error in WAL record at {:X}/{:X} in \"{dir}\": {msg}",
                            (lsn >> 32) as u32,
                            lsn as u32
                        ));
                    }
                }
            }
            Err(e) => {
                return Err(format!("could not read WAL in \"{dir}\": {}", e.message()));
            }
        }

        let rmid: RmgrId = reader.XLogRecGetRmid();
        if rmid != RM_PGRC_ID {
            continue;
        }
        let info = reader.XLogRecGetInfo();
        if info & !XLR_INFO_MASK != XLOG_PGRC_FILE_REF {
            continue;
        }
        let lsn = reader.v.ReadRecPtr;
        let lsn_text = format!("{:X}/{:08X}", (lsn >> 32) as u32, lsn as u32);
        let data = reader.XLogRecGetData();
        let rec = FileRefRec::decode(data).map_err(|e| {
            format!("could not decode pgrc FILE_REF record at LSN {lsn_text} in \"{dir}\": {e}")
        })?;
        let segno = lsn / seg_size as u64;
        let seg_file_name = XLogFileName(timeline, segno, seg_size);
        let new_ref = WalRef {
            timeline,
            lsn,
            archive_name: archive_name(&seg_file_name, lsn, seg_size as u64),
            spool_name: spool_name(lsn),
            dir: rec.dir,
            file_name: rec.name.to_string(),
            len: rec.len,
            crc: rec.crc,
            masks: rec.masks,
        };
        let key = (timeline, lsn);
        match refs.get(&key) {
            Some(prev) if prev != &new_ref => {
                return Err(format!(
                    "conflicting duplicate pgrc FILE_REF record at LSN {lsn_text} timeline {timeline} in \"{dir}\""
                ));
            }
            Some(_) => {}
            None => {
                refs.insert(key, new_ref);
            }
        }
    }
    Ok(())
}

/// Scan every exact `<24-hex>` WAL segment file in each given directory and
/// return the deduplicated `FILE_REF` records in `(timeline, lsn)` order.
pub(crate) fn scan_wal_dirs(dirs: &[String]) -> Result<Vec<WalRef>, String> {
    let ctx: &'static MemoryContext =
        Box::leak(Box::new(MemoryContext::new("pg_checksums WAL scan")));
    let mut refs: BTreeMap<(TimeLineID, XLogRecPtr), WalRef> = BTreeMap::new();
    let mut global_seg_size: Option<u32> = None;

    for dir in dirs {
        let rd = std::fs::read_dir(dir)
            .map_err(|e| format!("could not open directory \"{dir}\": {}", io_error(&e)))?;
        let mut names: Vec<String> = Vec::new();
        for ent in rd {
            let ent =
                ent.map_err(|e| format!("could not read directory \"{dir}\": {}", io_error(&e)))?;
            let name = ent.file_name().to_string_lossy().into_owned();
            if !is_xlog_file_name(&name) {
                continue;
            }
            let path = format!("{dir}/{name}");
            if !Path::new(&path).is_file() {
                continue;
            }
            names.push(name);
        }
        names.sort();
        if names.is_empty() {
            return Err(format!(
                "could not find any WAL segment file in directory \"{dir}\""
            ));
        }

        let seg_size = segment_size_of(&format!("{dir}/{}", names[0]), &names[0])?;
        if let Some(prev) = global_seg_size {
            if prev != seg_size {
                return Err(format!(
                    "WAL segment size mismatch in directory \"{dir}\": {seg_size} bytes (previous {prev} bytes)"
                ));
            }
        } else {
            global_seg_size = Some(seg_size);
        }
        let seg_size_i32 = seg_size as i32;

        let mut by_tli: BTreeMap<TimeLineID, Vec<XLogSegNo>> = BTreeMap::new();
        for name in &names {
            let path = format!("{dir}/{name}");
            let this_size = segment_size_of(&path, name)?;
            if this_size != seg_size {
                return Err(format!(
                    "WAL segment size mismatch in file \"{path}\": {this_size} bytes (expected {seg_size} bytes)"
                ));
            }
            let (tli, segno) = xlog_from_filename(name, seg_size_i32);
            by_tli.entry(tli).or_default().push(segno);
        }

        for (tli, mut segnos) in by_tli {
            segnos.sort_unstable();
            segnos.dedup();
            let mut run_start = segnos[0];
            let mut prev = segnos[0];
            for &segno in segnos.iter().skip(1) {
                if segno != prev + 1 {
                    scan_run(dir, seg_size_i32, tli, run_start, prev, ctx, &mut refs)?;
                    run_start = segno;
                }
                prev = segno;
            }
            scan_run(dir, seg_size_i32, tli, run_start, prev, ctx, &mut refs)?;
        }
    }

    Ok(refs.into_values().collect())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn xlog_segment_names_require_24_upper_hex() {
        assert!(is_xlog_file_name("000000010000000000000001"));
        assert!(!is_xlog_file_name("00000001000000000000000g"));
        assert!(!is_xlog_file_name("000000010000000000000001.partial"));
        assert!(!is_xlog_file_name("000000010000000000000001.00001000.pgrc"));
    }

    #[test]
    fn segment_sizes_match_pg_rules() {
        assert!(is_valid_wal_seg_size(1024 * 1024));
        assert!(is_valid_wal_seg_size(16 * 1024 * 1024));
        assert!(is_valid_wal_seg_size(1024 * 1024 * 1024));
        assert!(!is_valid_wal_seg_size(0));
        assert!(!is_valid_wal_seg_size(1024));
        assert!(!is_valid_wal_seg_size(3 * 1024 * 1024));
        assert!(!is_valid_wal_seg_size(2 * 1024 * 1024 * 1024));
    }
}
