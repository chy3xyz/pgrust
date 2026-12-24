//! Read-only WAL scan for pgrust `pgrcolumnar` records used by
//! `pg_checksums --check --wal-dir=DIR`.
//!
//! Two record kinds are decoded:
//! - `RM_PGRC_ID` records whose masked info byte is `XLOG_PGRC_FILE_REF`
//!   carry referenced file identity, used to bind archived `.pgrc` parts and
//!   `pg_pgrc_spool` entries to the table file they hold and detect missing
//!   archived/spooled references.
//! - `RM_SMGR_ID` records whose masked info byte is `0x80`
//!   (`storage_xlog::XLOG_SMGR_TABLE_DIR_GEN`) carry a 12-byte relation
//!   locator plus the 32-byte `WalGen` chain stamp (generation, publisher,
//!   base generation, base publisher), used to bind WAL publishes to the live
//!   `dir/WALGEN` stamp and manifest generation chain.
//!
//! Every other record (builtin PostgreSQL records, other resource managers,
//! other `pgrc`/`smgr` record kinds) is skipped without inspecting its
//! payload.
//!
//! Supported WAL scope: exact `<24-hex>` segment file names directly in each
//! `--wal-dir` directory (`.history`, `.backup`, `.partial`, `archive_status`
//! and other files are ignored). Segments are grouped by timeline and scanned
//! in contiguous segment-number runs; all timelines present are scanned.
//! Multi-segment records and clean zeroed WAL tails are handled through the
//! shared `xlogreader` decoder. Everything here is read-only.
//!
//! All-zero WAL segments (W194): a segment file whose every byte is zero is a
//! preallocated future/uninitialized segment, not a corrupt page. It carries
//! no records, so it is skipped and reported (counted in the summary) when it
//! trails the last initialized segment of its timeline -- the same treatment
//! as a clean zeroed tail inside a segment. An all-zero segment followed by
//! an initialized segment on the same timeline is instead a fatal
//! `missing_records` gap: WAL insert proceeds in segment order, so a later
//! initialized segment proves records were written through the zero segment,
//! and skipping it could hide missing FILE_REF/TABLE_DIR_GEN/XACT records
//! needed for binding. No checkpoint-end/insert LSN is stored in
//! `pg_control` (only the checkpoint redo lower bound), so such a segment
//! cannot be proven to be preallocation beyond the checkpoint end. A
//! partially zero segment (zero magic but any nonzero byte) or any other bad
//! page magic keeps the typed `invalid WAL page magic` failure. This
//! classification happens here, before run grouping, so the FILE_REF
//! generation binding, the XACT WAL scan, and `--repair-walgen` (all fed by
//! [`scan_wal_dirs`]) share identical semantics; the W154 recycled
//! stale-page resume inside initialized segments is unchanged.

use std::collections::BTreeMap;
use std::fs::File;
use std::io::{self, Read, Seek, SeekFrom};
use std::path::Path;

use crate::xact::{decode_xact_wal_record, XactWalEvidence, XACT_RMID};
use mcx::MemoryContext;
use pgrc_format::spool::checked_masked_crc;
use pgrc_format::spool::{archive_name, spool_name};
use pgrc_format::wal::{DirLoc, FileRefRec, SmallMasks, WalGen, XLOG_PGRC_FILE_REF};
use types_core::{RmgrId, RmgrIds, TimeLineID, XLogRecPtr, XLogSegNo, RM_PGRC_ID};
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
/// `storage_xlog::XLOG_SMGR_TABLE_DIR_GEN` (`pgrc_am::walgen::SMGR_INFO`):
/// the pgrust-only RM_SMGR record carrying a columnar publish's generation
/// stamp. Payload: 12-byte native-endian relation locator + 32-byte `WalGen`.
const XLOG_SMGR_TABLE_DIR_GEN: u8 = 0x80;
const SMGR_TABLE_DIR_GEN_PAYLOAD_LEN: usize = 12 + WalGen::PAYLOAD_LEN;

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

/// One decoded `RM_SMGR_ID` `XLOG_SMGR_TABLE_DIR_GEN` record: a columnar
/// publish's generation stamp for a table locator.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct WalGenRecord {
    pub timeline: TimeLineID,
    pub lsn: XLogRecPtr,
    pub dir: DirLoc,
    pub stamp: WalGen,
}

impl WalGenRecord {
    pub(crate) fn lsn_text(&self) -> String {
        format!("{:X}/{:08X}", (self.lsn >> 32) as u32, self.lsn as u32)
    }
}

/// Result of scanning the provided WAL directories: deduplicated `FILE_REF`
/// records plus decoded `TABLE_DIR_GEN` records and any malformed generation
/// record diagnostics (decoded payloads are validated structurally here; the
/// live table/stamp binding happens later).
#[derive(Default)]
pub(crate) struct WalScan {
    pub references: Vec<WalRef>,
    pub generations: Vec<WalGenRecord>,
    pub malformed_generations: Vec<String>,
    /// Decoded standard `RM_XACT_ID` commit/abort/prepare evidence.
    pub xact: XactWalEvidence,
    /// Malformed standard `RM_XACT_ID` record diagnostics.
    pub malformed_xacts: Vec<String>,
    /// Latest `TABLE_DIR_GEN` record LSN per publisher fxid, used to reject
    /// older-epoch WAL records with the same low 32-bit xid.
    pub publisher_lsns: BTreeMap<u64, XLogRecPtr>,
    /// Trailing all-zero (future/uninitialized) WAL segments that were
    /// skipped, as `"<dir>/<name>" (timeline <tli>, segment <segno>)`.
    pub skipped_zero_segments: Vec<String>,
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

/// Classification of one WAL segment file found in a `--wal-dir` directory.
enum SegmentClass {
    /// First page carries a valid WAL page magic; value is the segment size
    /// from the long page header (offset 32 in the first page), matching
    /// pg_waldump's WAL-directory discovery. Recycled segments whose first
    /// page is stale still classify here (valid magic/size); the reader's
    /// zero-tail/resume logic handles their content.
    Initialized(u32),
    /// Every byte of the file is zero (length in bytes): a preallocated
    /// future/uninitialized segment with no WAL records.
    AllZero(u64),
}

/// Read the WAL segment size out of a segment's long page header (offset 32 in
/// the first page), matching pg_waldump's WAL-directory discovery, or detect
/// a clean all-zero segment. A zero page magic is only accepted when the
/// entire file is zero; any nonzero byte makes it the typed
/// `invalid WAL page magic 0x0000` failure (partially zero/corrupt page).
fn classify_segment(path: &str, name: &str) -> Result<SegmentClass, String> {
    let mut file = File::open(path)
        .map_err(|e| format!("could not open file \"{name}\": {}", io_error(&e)))?;
    let file_len = file
        .metadata()
        .map_err(|e| format!("could not read file \"{name}\": {}", io_error(&e)))?
        .len();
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
        if magic == 0 && buf.iter().all(|&b| b == 0) {
            // Zero first page: clean only if the rest of the file is zero too.
            let mut rest = [0u8; 64 * 1024];
            let mut remaining = file_len.saturating_sub(XLOG_BLCKSZ as u64);
            while remaining > 0 {
                let want = remaining.min(rest.len() as u64) as usize;
                match file.read(&mut rest[..want]) {
                    Ok(0) => {
                        return Err(format!(
                            "could not read file \"{name}\": read {} of {}",
                            file_len - remaining,
                            file_len
                        ));
                    }
                    Ok(k) => {
                        if rest[..k].iter().any(|&b| b != 0) {
                            return Err(format!(
                                "invalid WAL page magic 0x0000 in file \"{name}\": \
                                 segment is partially zero (nonzero bytes after a zero first page)"
                            ));
                        }
                        remaining -= k as u64;
                    }
                    Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
                    Err(e) => {
                        return Err(format!("could not read file \"{name}\": {}", io_error(&e)));
                    }
                }
            }
            return Ok(SegmentClass::AllZero(file_len));
        }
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
    Ok(SegmentClass::Initialized(seg_size))
}

struct WalRunSource {
    dir: String,
    seg_size: i32,
    timeline: TimeLineID,
    file: Option<File>,
    open_segno: XLogSegNo,
    endptr: XLogRecPtr,
}

fn read_zero_range(file: &mut File, off: u64, len: u64) -> bool {
    if file.seek(SeekFrom::Start(off)).is_err() {
        return false;
    }
    let mut buf = [0u8; 64 * 1024];
    let mut remaining = len;
    while remaining > 0 {
        let want = remaining.min(buf.len() as u64) as usize;
        match file.read(&mut buf[..want]) {
            Ok(0) => return false,
            Ok(n) => {
                if buf[..n].iter().any(|&b| b != 0) {
                    return false;
                }
                remaining -= n as u64;
            }
            Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
            Err(_) => return false,
        }
    }
    true
}

impl WalRunSource {
    /// True when `from` starts a clean zeroed stop tail inside its WAL
    /// segment: the rest of the current 8 KiB page from `from` is zero, and
    /// every later page in the segment is zero or an untouched recycled page
    /// carrying a valid WAL page header for a different absolute page
    /// address (recycled segment files keep stale pages beyond the written
    /// prefix). A missing/unreadable segment, a nonzero byte in the current
    /// page, or a page header naming this segment's own address returns
    /// false so the reader's error is preserved.
    fn is_zero_tail(&self, from: XLogRecPtr) -> bool {
        if from == 0 || from >= self.endptr {
            return false;
        }
        let seg_size = self.seg_size as u64;
        let segno = from / seg_size;
        let seg_base = segno * seg_size;
        let seg_end = self.endptr.min((segno + 1) * seg_size);
        if seg_end <= from {
            return false;
        }
        let off = from - seg_base;
        let seg_len = seg_end - seg_base;
        let page_size = XLOG_BLCKSZ as u64;
        let page_start = off / page_size * page_size;
        let current_page_end = (page_start + page_size).min(seg_len);
        let fname = XLogFileName(self.timeline, segno, self.seg_size);
        let path = format!("{}/{}", self.dir, fname);
        let mut file = match File::open(&path) {
            Ok(f) => f,
            Err(_) => return false,
        };
        if !read_zero_range(&mut file, off, current_page_end - off) {
            return false;
        }
        let mut p = current_page_end;
        let mut hdr = [0u8; 40];
        while p < seg_len {
            let plen = (seg_len - p).min(hdr.len() as u64) as usize;
            if file.seek(SeekFrom::Start(p)).is_err() {
                return false;
            }
            let mut got = 0usize;
            while got < plen {
                match file.read(&mut hdr[got..plen]) {
                    Ok(0) => return false,
                    Ok(n) => got += n,
                    Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
                    Err(_) => return false,
                }
            }
            if hdr[..plen].iter().all(|&b| b == 0) {
                p += page_size;
                continue;
            }
            if plen < 16 {
                return false;
            }
            let magic = u16::from_ne_bytes([hdr[0], hdr[1]]);
            let mut pa = [0u8; 8];
            pa.copy_from_slice(&hdr[8..16]);
            let pageaddr = u64::from_ne_bytes(pa);
            let expected = seg_base + p;
            if magic != XLOG_PAGE_MAGIC
                || pageaddr == expected
                || pageaddr == 0
                || pageaddr % page_size != 0
            {
                return false;
            }
            p += page_size;
        }
        true
    }

    /// True when the segment's first page carries this timeline's long page
    /// header for exactly this segment number (not an untouched recycled
    /// page from an older segment or an all-zero unused file).
    fn segment_header_matches(&self, segno: XLogSegNo) -> bool {
        let seg_base = segno * self.seg_size as u64;
        let fname = XLogFileName(self.timeline, segno, self.seg_size);
        let path = format!("{}/{}", self.dir, fname);
        let mut file = match File::open(&path) {
            Ok(f) => f,
            Err(_) => return false,
        };
        let mut hdr = [0u8; 16];
        let mut got = 0usize;
        while got < hdr.len() {
            match file.read(&mut hdr[got..]) {
                Ok(0) => return false,
                Ok(n) => got += n,
                Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
                Err(_) => return false,
            }
        }
        let magic = u16::from_ne_bytes([hdr[0], hdr[1]]);
        let mut pa = [0u8; 8];
        pa.copy_from_slice(&hdr[8..16]);
        let pageaddr = u64::from_ne_bytes(pa);
        magic == XLOG_PAGE_MAGIC && pageaddr == seg_base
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

#[allow(clippy::too_many_arguments)]
fn scan_run(
    dir: &str,
    seg_size: i32,
    timeline: TimeLineID,
    first_segno: XLogSegNo,
    last_segno: XLogSegNo,
    ctx: &'static MemoryContext,
    refs: &mut BTreeMap<(TimeLineID, XLogRecPtr), WalRef>,
    gens: &mut BTreeMap<(TimeLineID, XLogRecPtr), WalGenRecord>,
    malformed_gens: &mut Vec<String>,
    xact_events: &mut XactWalEvidence,
    malformed_xacts: &mut Vec<String>,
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

    'records: loop {
        match reader.XLogReadRecord(&mut src) {
            Ok(Some(_)) => {}
            Ok(None) => {
                let msg = reader.errormsg().map(str::to_owned);
                match msg {
                    None => break,
                    Some(msg) => {
                        let end = reader.v.EndRecPtr;
                        if src.is_zero_tail(end) {
                            // A zeroed stop tail can sit at the end of a
                            // switched/checkpointed segment while the next
                            // contiguous segment carries newer records (or be
                            // followed by an untouched recycled segment).
                            // Resume only at a later segment whose first page
                            // is initialized for that exact segment number.
                            let mut next_segno = end / seg_size as u64 + 1;
                            let mut resumed = false;
                            while next_segno <= last_segno {
                                if !src.segment_header_matches(next_segno) {
                                    break;
                                }
                                let nextptr = next_segno * seg_size as u64;
                                match reader.XLogFindNextRecord(&mut src, nextptr) {
                                    Ok(0) => {
                                        next_segno += 1;
                                    }
                                    Ok(_) => {
                                        resumed = true;
                                        break;
                                    }
                                    Err(e) => {
                                        return Err(format!(
                                            "could not find a valid WAL record after {:X}/{:X}: {}",
                                            (nextptr >> 32) as u32,
                                            nextptr as u32,
                                            e.message()
                                        ));
                                    }
                                }
                            }
                            if resumed {
                                continue 'records;
                            }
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
        let info = reader.XLogRecGetInfo();
        if rmid == XACT_RMID {
            let lsn = reader.v.ReadRecPtr;
            let lsn_text = format!("{:X}/{:08X}", (lsn >> 32) as u32, lsn as u32);
            match decode_xact_wal_record(info, reader.XLogRecGetXid(), reader.XLogRecGetData()) {
                Ok(Some(decoded)) => {
                    xact_events.record(decoded.xid, timeline, lsn, decoded.kind);
                    for subxact in decoded.subxacts {
                        xact_events.record(subxact, timeline, lsn, decoded.kind);
                    }
                }
                Ok(None) => {}
                Err(why) => malformed_xacts.push(format!(
                    "malformed RM_XACT record at LSN {lsn_text} timeline {timeline} in \"{dir}\": {why}"
                )),
            }
        } else if rmid == RM_PGRC_ID && info & !XLR_INFO_MASK == XLOG_PGRC_FILE_REF {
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
        } else if rmid == RmgrIds::RM_SMGR_ID as RmgrId
            && info & !XLR_INFO_MASK == XLOG_SMGR_TABLE_DIR_GEN
        {
            let lsn = reader.v.ReadRecPtr;
            let lsn_text = format!("{:X}/{:08X}", (lsn >> 32) as u32, lsn as u32);
            let data = reader.XLogRecGetData();
            if data.len() != SMGR_TABLE_DIR_GEN_PAYLOAD_LEN {
                malformed_gens.push(format!(
                    "malformed SMGR TABLE_DIR_GEN record at LSN {lsn_text} timeline {timeline} in \"{dir}\": payload is {} bytes (expected {SMGR_TABLE_DIR_GEN_PAYLOAD_LEN}: 12-byte locator + 32-byte WalGen)",
                    data.len()
                ));
                continue;
            }
            let u32_at = |at: usize| {
                u32::from_ne_bytes([data[at], data[at + 1], data[at + 2], data[at + 3]])
            };
            let dir_loc = DirLoc {
                spc: u32_at(0),
                db: u32_at(4),
                relnumber: u32_at(8),
            };
            let Some(stamp) = WalGen::from_payload(&data[12..]) else {
                malformed_gens.push(format!(
                    "malformed SMGR TABLE_DIR_GEN record at LSN {lsn_text} timeline {timeline} in \"{dir}\" for {}/{}/{}: invalid WalGen payload",
                    dir_loc.spc, dir_loc.db, dir_loc.relnumber
                ));
                continue;
            };
            let entries: Vec<(u64, u64)> = if stamp.base_gen == 0 {
                if stamp.base_publisher_fxid != 0 {
                    malformed_gens.push(format!(
                        "malformed SMGR TABLE_DIR_GEN record at LSN {lsn_text} timeline {timeline} in \"{dir}\" for {}/{}/{}: generation {} has base generation 0 with non-zero base publisher {}",
                        dir_loc.spc, dir_loc.db, dir_loc.relnumber, stamp.gen, stamp.base_publisher_fxid
                    ));
                    continue;
                }
                vec![(stamp.gen, stamp.publisher_fxid)]
            } else {
                vec![
                    (stamp.base_gen, stamp.base_publisher_fxid),
                    (stamp.gen, stamp.publisher_fxid),
                ]
            };
            if let Err(why) = WalGen::check_entries(&entries) {
                malformed_gens.push(format!(
                    "malformed SMGR TABLE_DIR_GEN record at LSN {lsn_text} timeline {timeline} in \"{dir}\" for {}/{}/{} (gen {}, publisher {}, base {}, base publisher {}): {why}",
                    dir_loc.spc,
                    dir_loc.db,
                    dir_loc.relnumber,
                    stamp.gen,
                    stamp.publisher_fxid,
                    stamp.base_gen,
                    stamp.base_publisher_fxid
                ));
                continue;
            }
            let new_gen = WalGenRecord {
                timeline,
                lsn,
                dir: dir_loc,
                stamp,
            };
            let key = (timeline, lsn);
            match gens.get(&key) {
                Some(prev) if prev != &new_gen => {
                    return Err(format!(
                        "conflicting duplicate SMGR TABLE_DIR_GEN record at LSN {lsn_text} timeline {timeline} in \"{dir}\""
                    ));
                }
                Some(_) => {}
                None => {
                    gens.insert(key, new_gen);
                }
            }
        } else {
            continue;
        }
    }
    Ok(())
}

/// Scan every exact `<24-hex>` WAL segment file in each given directory and
/// return the deduplicated `FILE_REF` and `TABLE_DIR_GEN` records in
/// `(timeline, lsn)` order plus any malformed generation-record diagnostics.
/// Trailing all-zero segments are skipped and listed in
/// `WalScan::skipped_zero_segments`; a zero segment before an initialized
/// segment on the same timeline is a fatal `missing_records` gap.
pub(crate) fn scan_wal_dirs(dirs: &[String]) -> Result<WalScan, String> {
    let ctx: &'static MemoryContext =
        Box::leak(Box::new(MemoryContext::new("pg_checksums WAL scan")));
    let mut refs: BTreeMap<(TimeLineID, XLogRecPtr), WalRef> = BTreeMap::new();
    let mut gens: BTreeMap<(TimeLineID, XLogRecPtr), WalGenRecord> = BTreeMap::new();
    let mut malformed_gens: Vec<String> = Vec::new();
    let mut xact_events = XactWalEvidence::default();
    let mut malformed_xacts: Vec<String> = Vec::new();
    let mut skipped_zero_segments: Vec<String> = Vec::new();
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

        // Classify every segment first: all-zero segments carry no segment
        // size in a page header, so the directory segment size must come
        // from an initialized segment (or a previous directory, or the
        // zero files' own lengths when nothing is initialized).
        let mut classes: Vec<(String, SegmentClass)> = Vec::with_capacity(names.len());
        for name in &names {
            let path = format!("{dir}/{name}");
            classes.push((name.clone(), classify_segment(&path, name)?));
        }
        let mut seg_size: Option<u32> = None;
        for (name, class) in &classes {
            if let SegmentClass::Initialized(size) = class {
                match seg_size {
                    None => seg_size = Some(*size),
                    Some(expected) if expected != *size => {
                        return Err(format!(
                            "WAL segment size mismatch in file \"{dir}/{name}\": {size} bytes (expected {expected} bytes)"
                        ));
                    }
                    Some(_) => {}
                }
            }
        }
        if seg_size.is_none() {
            if let Some(prev) = global_seg_size {
                seg_size = Some(prev);
            } else {
                // No initialized segment anywhere yet: infer from the
                // all-zero files' lengths (preallocated segments are
                // exactly one segment long).
                let Some((first_name, first)) = classes.first() else {
                    return Err(format!(
                        "could not find any WAL segment file in directory \"{dir}\""
                    ));
                };
                let SegmentClass::AllZero(first_len) = first else {
                    return Err(format!(
                        "could not determine WAL segment size in directory \"{dir}\""
                    ));
                };
                let inferred = *first_len;
                for (name, class) in &classes[1..] {
                    if let SegmentClass::AllZero(len) = class {
                        if *len != inferred {
                            return Err(format!(
                                "WAL segment size mismatch in file \"{dir}/{name}\": {len} bytes (expected {inferred} bytes)"
                            ));
                        }
                    }
                }
                let inferred_u32 = u32::try_from(inferred).unwrap_or(u32::MAX);
                if !is_valid_wal_seg_size(inferred_u32) {
                    let noun = if inferred == 1 { "byte" } else { "bytes" };
                    return Err(format!(
                        "invalid WAL segment size in WAL file \"{first_name}\" ({inferred} {noun})\n\
                         The WAL segment size must be a power of two between 1 MB and 1 GB."
                    ));
                }
                seg_size = Some(inferred_u32);
            }
        }
        let Some(seg_size) = seg_size else {
            return Err(format!(
                "could not determine WAL segment size in directory \"{dir}\""
            ));
        };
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

        // Per timeline: initialized segment numbers, plus all-zero segment
        // numbers with their file names.
        let mut by_tli: BTreeMap<TimeLineID, Vec<XLogSegNo>> = BTreeMap::new();
        let mut zero_by_tli: BTreeMap<TimeLineID, Vec<(XLogSegNo, String)>> = BTreeMap::new();
        for (name, class) in &classes {
            let (tli, segno) = xlog_from_filename(name, seg_size_i32);
            match class {
                SegmentClass::Initialized(_) => {
                    by_tli.entry(tli).or_default().push(segno);
                }
                SegmentClass::AllZero(len) => {
                    if *len != u64::from(seg_size) {
                        return Err(format!(
                            "all-zero WAL segment file \"{dir}/{name}\" has length {len} bytes, expected WAL segment size {seg_size} bytes"
                        ));
                    }
                    zero_by_tli
                        .entry(tli)
                        .or_default()
                        .push((segno, name.clone()));
                }
            }
        }

        // All-zero semantics per timeline (see module docs): trailing zero
        // segments are skipped/reported; a zero segment with an initialized
        // segment after it on the same timeline is a missing_records gap.
        for (tli, zeros) in &zero_by_tli {
            for (segno, name) in zeros {
                let next_valid = by_tli
                    .get(tli)
                    .and_then(|v| v.iter().filter(|&&s| s > *segno).min().copied());
                if let Some(next) = next_valid {
                    let next_name = XLogFileName(*tli, next, seg_size_i32);
                    return Err(format!(
                        "all-zero WAL segment file \"{dir}/{name}\" (timeline {tli}, segment {segno}) is followed by initialized WAL segment \"{next_name}\" on the same timeline in directory \"{dir}\": WAL records may be missing (missing_records gap); a zero segment is only skipped when it trails the last initialized segment of its timeline"
                    ));
                }
                skipped_zero_segments.push(format!(
                    "\"{dir}/{name}\" (timeline {tli}, segment {segno})"
                ));
            }
        }

        for (tli, mut segnos) in by_tli {
            segnos.sort_unstable();
            segnos.dedup();
            let mut run_start = segnos[0];
            let mut prev = segnos[0];
            for &segno in segnos.iter().skip(1) {
                if segno != prev + 1 {
                    scan_run(
                        dir,
                        seg_size_i32,
                        tli,
                        run_start,
                        prev,
                        ctx,
                        &mut refs,
                        &mut gens,
                        &mut malformed_gens,
                        &mut xact_events,
                        &mut malformed_xacts,
                    )?;
                    run_start = segno;
                }
                prev = segno;
            }
            scan_run(
                dir,
                seg_size_i32,
                tli,
                run_start,
                prev,
                ctx,
                &mut refs,
                &mut gens,
                &mut malformed_gens,
                &mut xact_events,
                &mut malformed_xacts,
            )?;
        }
    }

    let mut publisher_lsns: BTreeMap<u64, XLogRecPtr> = BTreeMap::new();
    for rec in gens.values() {
        let slot = publisher_lsns
            .entry(rec.stamp.publisher_fxid)
            .or_insert(rec.lsn);
        if rec.lsn > *slot {
            *slot = rec.lsn;
        }
    }
    Ok(WalScan {
        references: refs.into_values().collect(),
        generations: gens.into_values().collect(),
        malformed_generations: malformed_gens,
        xact: xact_events,
        malformed_xacts,
        publisher_lsns,
        skipped_zero_segments,
    })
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
