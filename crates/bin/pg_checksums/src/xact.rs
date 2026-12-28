//! Offline publisher transaction-status evidence for `pg_checksums --wal-dir`.
//!
//! `XLOG_SMGR_TABLE_DIR_GEN` records (and columnar manifests/`WALGEN`
//! stamps) name their publisher by a 64-bit epoch-qualified
//! `publisher_fxid`. A publish that never committed can leave its
//! `TABLE_DIR_GEN` WAL record ahead of the live effective `CURRENT` generation;
//! the offline checker may ignore such an ahead record only when the
//! publisher transaction is provably aborted.
//!
//! Evidence sources (all read-only):
//!
//! - `pg_xact` CLOG plus `global/pg_control`: the shutdown checkpoint's
//!   `checkPointCopy.nextXid` bounds a full-xid reconstruction
//!   (`FullTransactionIdFromAllowableAt`), and `oldestXid` rejects slots that
//!   may have been truncated/frozen/recycled. A missing/truncated SLRU page is
//!   unavailable, never guessed. CLOG `COMMITTED` is committed, `ABORTED` is
//!   aborted, and `SUB_COMMITTED` is resolved through `pg_subtrans` parent
//!   links when complete (otherwise unknown). In a clean primary
//!   `DB_SHUTDOWNED` image, CLOG `IN_PROGRESS` with no matching prepared file
//!   is a crash-implicit abort; in `DB_SHUTDOWNED_IN_RECOVERY` (cleanly
//!   stopped standby/PITR) and read-only `DB_IN_ARCHIVE_RECOVERY`
//!   (crash-stopped standby copy) explicit CLOG `COMMITTED`/`ABORTED`
//!   statuses remain durable and are trusted, while `IN_PROGRESS` could still
//!   commit upstream and stays `InProgress`.
//! - Standard `RM_XACT_ID` WAL records (`COMMIT`, `ABORT`, `PREPARE`,
//!   `COMMIT_PREPARED`, `ABORT_PREPARED`) decoded while scanning `--wal-dir`.
//!   WAL records carry only the bare 32-bit xid; a record is correlated to a
//!   publisher fxid only when the fxid passes the same unique
//!   `nextXid`/`oldestXid` full-xid validation, the record was logged after
//!   the publisher's own `TABLE_DIR_GEN` record (rejecting older-epoch WAL),
//!   and (for clean primary shutdown) not after the shutdown checkpoint.
//!   Contradictory terminal records (commit vs abort, or a PREPARE after a
//!   terminal record) conflict and fail closed.
//! - `pg_twophase/<epoch:08X><xid:08X>` presence marks an unresolved prepared
//!   transaction; a terminal WAL record resolves it, while CLOG
//!   `IN_PROGRESS`/missing CLOG with only a prepared file stays `InProgress`.
//!
//! CLOG and WAL evidence are combined: agreement reports both sources,
//! complementary evidence (e.g. missing/truncated CLOG plus a correlated WAL
//! terminal record) is accepted with an explicit source, and any contradiction
//! (CLOG aborted vs WAL commit, etc.) belongs to `Unknown` with a typed
//! diagnostic. Malformed `RM_XACT` records are reported by the WAL scanner and
//! fail the check/refuse repair; they are never silently ignored.

use std::collections::{BTreeMap, BTreeSet};
use std::fs::File;
use std::io::{Read, Seek, SeekFrom};

use controldata_utils::{
    ControlFileData, DB_IN_ARCHIVE_RECOVERY, DB_SHUTDOWNED, DB_SHUTDOWNED_IN_RECOVERY,
};
use types_core::xact::{
    TRANSACTION_STATUS_ABORTED, TRANSACTION_STATUS_COMMITTED, TRANSACTION_STATUS_IN_PROGRESS,
    TRANSACTION_STATUS_SUB_COMMITTED,
};
use types_core::{
    FirstNormalFullTransactionId, FullTransactionId, TimeLineID, TransactionId,
    TransactionIdIsNormal, XLogRecPtr, BLCKSZ,
};

const CLOG_BITS_PER_XACT: u32 = 2;
const CLOG_XACTS_PER_BYTE: u32 = 4;
const CLOG_XACTS_PER_PAGE: u32 = BLCKSZ as u32 * CLOG_XACTS_PER_BYTE;
const SLRU_PAGES_PER_SEGMENT: u32 = 32;

const SUBTRANS_XACTS_PER_PAGE: u32 = (BLCKSZ / core::mem::size_of::<TransactionId>()) as u32;
const MAX_SUBTRANS_DEPTH: usize = 1024;

// RM_XACT record opcodes and xinfo flags (access/xact.h, PG 18.6).
const RM_XACT_ID: u8 = 1;
const XLOG_XACT_COMMIT: u8 = 0x00;
const XLOG_XACT_PREPARE: u8 = 0x10;
const XLOG_XACT_ABORT: u8 = 0x20;
const XLOG_XACT_COMMIT_PREPARED: u8 = 0x30;
const XLOG_XACT_ABORT_PREPARED: u8 = 0x40;
const XLOG_XACT_ASSIGNMENT: u8 = 0x50;
const XLOG_XACT_INVALIDATIONS: u8 = 0x60;
const XLOG_XACT_OPMASK: u8 = 0x70;
const XLOG_XACT_HAS_INFO: u8 = 0x80;

const XACT_XINFO_HAS_DBINFO: u32 = 1 << 0;
const XACT_XINFO_HAS_SUBXACTS: u32 = 1 << 1;
const XACT_XINFO_HAS_RELFILELOCATORS: u32 = 1 << 2;
const XACT_XINFO_HAS_INVALS: u32 = 1 << 3;
const XACT_XINFO_HAS_TWOPHASE: u32 = 1 << 4;
const XACT_XINFO_HAS_ORIGIN: u32 = 1 << 5;
const XACT_XINFO_HAS_GID: u32 = 1 << 7;
const XACT_XINFO_HAS_DROPPED_STATS: u32 = 1 << 8;

const TWOPHASE_MAGIC: u32 = 0x57F9_4534;
const TWOPHASE_HEADER_LEN: usize = 72;
const GIDSIZE: usize = 200;

pub(crate) const XACT_RMID: u8 = RM_XACT_ID;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum PublisherStatus {
    Committed,
    Aborted,
    InProgress,
    Unknown,
}

impl PublisherStatus {
    pub(crate) fn label(self) -> &'static str {
        match self {
            PublisherStatus::Committed => "committed",
            PublisherStatus::Aborted => "aborted",
            PublisherStatus::InProgress => "in-progress",
            PublisherStatus::Unknown => "unknown",
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum EvidenceSource {
    Clog,
    Wal,
    ClogWal,
    PreparedFile,
    None,
}

impl EvidenceSource {
    pub(crate) fn label(self) -> &'static str {
        match self {
            EvidenceSource::Clog => "CLOG",
            EvidenceSource::Wal => "WAL",
            EvidenceSource::ClogWal => "CLOG+WAL",
            EvidenceSource::PreparedFile => "prepared-file",
            EvidenceSource::None => "none",
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct PublisherVerdict {
    pub(crate) status: PublisherStatus,
    pub(crate) reason: String,
    pub(crate) evidence: EvidenceSource,
}

impl PublisherVerdict {
    fn new(status: PublisherStatus, reason: impl Into<String>, evidence: EvidenceSource) -> Self {
        PublisherVerdict {
            status,
            reason: reason.into(),
            evidence,
        }
    }

    pub(crate) fn is_aborted(&self) -> bool {
        self.status == PublisherStatus::Aborted
    }

    pub(crate) fn describe(&self) -> String {
        format!(
            "{} ({}) [evidence: {}]",
            self.status.label(),
            self.reason,
            self.evidence.label()
        )
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum WalXactKind {
    Committed,
    Aborted,
    Prepared,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct WalXactEvent {
    pub timeline: TimeLineID,
    pub lsn: XLogRecPtr,
    pub kind: WalXactKind,
}

/// Decoded `RM_XACT_ID` commit/abort/prepare evidence collected during the
/// read-only WAL scan. Keyed by the bare 32-bit transaction id carried by WAL;
/// full-xid/epoch validation happens in [`XactStatusOracle`].
#[derive(Clone, Debug, Default)]
pub(crate) struct XactWalEvidence {
    events: BTreeMap<TransactionId, Vec<WalXactEvent>>,
}

impl XactWalEvidence {
    pub(crate) fn record(
        &mut self,
        xid: TransactionId,
        timeline: TimeLineID,
        lsn: XLogRecPtr,
        kind: WalXactKind,
    ) {
        self.events.entry(xid).or_default().push(WalXactEvent {
            timeline,
            lsn,
            kind,
        });
    }

    fn events_for(&self, xid: TransactionId) -> &[WalXactEvent] {
        self.events.get(&xid).map(Vec::as_slice).unwrap_or(&[])
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct DecodedXactRecord {
    pub xid: TransactionId,
    pub subxacts: Vec<TransactionId>,
    pub kind: WalXactKind,
}

struct Cursor<'a> {
    data: &'a [u8],
    pos: usize,
    what: &'static str,
}

impl<'a> Cursor<'a> {
    fn new(data: &'a [u8], what: &'static str) -> Self {
        Cursor { data, pos: 0, what }
    }

    fn remaining(&self) -> usize {
        self.data.len().saturating_sub(self.pos)
    }

    fn take(&mut self, n: usize) -> Result<&'a [u8], String> {
        let end = self
            .pos
            .checked_add(n)
            .ok_or_else(|| format!("malformed {} record: length overflow", self.what))?;
        let bytes = self.data.get(self.pos..end).ok_or_else(|| {
            format!(
                "malformed {} record: truncated at offset {}",
                self.what, self.pos
            )
        })?;
        self.pos = end;
        Ok(bytes)
    }

    fn u32(&mut self) -> Result<u32, String> {
        let b = self.take(4)?;
        Ok(u32::from_ne_bytes([b[0], b[1], b[2], b[3]]))
    }

    fn i32(&mut self) -> Result<i32, String> {
        self.u32().map(|v| v as i32)
    }

    fn u64(&mut self) -> Result<u64, String> {
        let b = self.take(8)?;
        Ok(u64::from_ne_bytes([
            b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7],
        ]))
    }

    fn i64(&mut self) -> Result<i64, String> {
        self.u64().map(|v| v as i64)
    }

    fn cstr(&mut self) -> Result<(), String> {
        let start = self.pos;
        while self.pos < self.data.len() {
            if self.data[self.pos] == 0 {
                self.pos += 1;
                return Ok(());
            }
            self.pos += 1;
        }
        Err(format!(
            "malformed {} record: unterminated string at offset {start}",
            self.what
        ))
    }

    fn skip_counted(&mut self, elem_size: usize, label: &str) -> Result<(), String> {
        let n = self.i32()?;
        if n < 0 {
            return Err(format!(
                "malformed {} record: negative {label} count {n}",
                self.what
            ));
        }
        let bytes = (n as usize)
            .checked_mul(elem_size)
            .ok_or_else(|| format!("malformed {} record: {label} count overflow", self.what))?;
        if bytes > self.remaining() {
            return Err(format!(
                "malformed {} record: {label} count {n} exceeds {} remaining bytes",
                self.what,
                self.remaining()
            ));
        }
        self.take(bytes)?;
        Ok(())
    }

    fn read_subxacts(&mut self) -> Result<Vec<TransactionId>, String> {
        let n = self.i32()?;
        if n < 0 {
            return Err(format!(
                "malformed {} record: negative subxact count {n}",
                self.what
            ));
        }
        let count = n as usize;
        let bytes = count
            .checked_mul(4)
            .ok_or_else(|| format!("malformed {} record: subxact count overflow", self.what))?;
        if bytes > self.remaining() {
            return Err(format!(
                "malformed {} record: subxact count {n} exceeds {} remaining bytes",
                self.what,
                self.remaining()
            ));
        }
        let mut out = Vec::with_capacity(count);
        for _ in 0..count {
            let sub = self.u32()?;
            if !TransactionIdIsNormal(sub) {
                return Err(format!(
                    "malformed {} record: invalid subtransaction id {sub}",
                    self.what
                ));
            }
            out.push(sub);
        }
        Ok(out)
    }
}

/// Decode one `RM_XACT_ID` record's main-data payload. Returns `Ok(None)` for
/// valid non-status records (`ASSIGNMENT`/`INVALIDATIONS`), and a typed error
/// for malformed known records or unknown opcodes (which the scanner reports
/// as a bad WAL transaction record).
pub(crate) fn decode_xact_wal_record(
    info: u8,
    header_xid: TransactionId,
    data: &[u8],
) -> Result<Option<DecodedXactRecord>, String> {
    let op = info & XLOG_XACT_OPMASK;
    let has_info = info & XLOG_XACT_HAS_INFO != 0;
    match op {
        XLOG_XACT_COMMIT | XLOG_XACT_ABORT => {
            let what = if op == XLOG_XACT_COMMIT {
                "RM_XACT COMMIT"
            } else {
                "RM_XACT ABORT"
            };
            let (twophase, subxacts) =
                parse_tree_record(has_info, data, op == XLOG_XACT_ABORT, what)?;
            if twophase.is_some() {
                return Err(format!(
                    "malformed {what} record: plain commit/abort carries XACT_XINFO_HAS_TWOPHASE"
                ));
            }
            if !TransactionIdIsNormal(header_xid) {
                return Err(format!(
                    "malformed {what} record: invalid transaction id {header_xid} in WAL header"
                ));
            }
            Ok(Some(DecodedXactRecord {
                xid: header_xid,
                subxacts,
                kind: if op == XLOG_XACT_COMMIT {
                    WalXactKind::Committed
                } else {
                    WalXactKind::Aborted
                },
            }))
        }
        XLOG_XACT_COMMIT_PREPARED | XLOG_XACT_ABORT_PREPARED => {
            let what = if op == XLOG_XACT_COMMIT_PREPARED {
                "RM_XACT COMMIT_PREPARED"
            } else {
                "RM_XACT ABORT_PREPARED"
            };
            let (twophase, subxacts) =
                parse_tree_record(has_info, data, op == XLOG_XACT_ABORT_PREPARED, what)?;
            let xid = twophase.ok_or_else(|| {
                format!(
                    "malformed {what} record: missing XACT_XINFO_HAS_TWOPHASE prepared transaction id"
                )
            })?;
            if !TransactionIdIsNormal(xid) {
                return Err(format!(
                    "malformed {what} record: invalid prepared transaction id {xid}"
                ));
            }
            Ok(Some(DecodedXactRecord {
                xid,
                subxacts,
                kind: if op == XLOG_XACT_COMMIT_PREPARED {
                    WalXactKind::Committed
                } else {
                    WalXactKind::Aborted
                },
            }))
        }
        XLOG_XACT_PREPARE => {
            let (xid, subxacts) = parse_prepare_record(header_xid, data)?;
            Ok(Some(DecodedXactRecord {
                xid,
                subxacts,
                kind: WalXactKind::Prepared,
            }))
        }
        XLOG_XACT_ASSIGNMENT | XLOG_XACT_INVALIDATIONS => Ok(None),
        _ => Err(format!(
            "malformed RM_XACT record: unrecognized opcode 0x{op:02X} (info 0x{info:02X})"
        )),
    }
}

fn parse_tree_record(
    has_info: bool,
    data: &[u8],
    is_abort: bool,
    what: &'static str,
) -> Result<(Option<TransactionId>, Vec<TransactionId>), String> {
    let mut c = Cursor::new(data, what);
    // xl_xact_commit / xl_xact_abort { TimestampTz xact_time; }
    c.i64()?;
    let xinfo = if has_info { c.u32()? } else { 0 };
    if xinfo & XACT_XINFO_HAS_DBINFO != 0 {
        c.u32()?;
        c.u32()?;
    }
    let subxacts = if xinfo & XACT_XINFO_HAS_SUBXACTS != 0 {
        c.read_subxacts()?
    } else {
        Vec::new()
    };
    if xinfo & XACT_XINFO_HAS_RELFILELOCATORS != 0 {
        c.skip_counted(12, "relation locator")?;
    }
    if xinfo & XACT_XINFO_HAS_DROPPED_STATS != 0 {
        c.skip_counted(16, "dropped stats item")?;
    }
    if xinfo & XACT_XINFO_HAS_INVALS != 0 {
        if is_abort {
            return Err(format!(
                "malformed {what} record: XACT_XINFO_HAS_INVALS is invalid on abort"
            ));
        }
        c.skip_counted(16, "invalidation message")?;
    }
    let twophase = if xinfo & XACT_XINFO_HAS_TWOPHASE != 0 {
        let xid = c.u32()?;
        if xinfo & XACT_XINFO_HAS_GID != 0 {
            c.cstr()?;
        }
        Some(xid)
    } else {
        None
    };
    if xinfo & XACT_XINFO_HAS_ORIGIN != 0 {
        c.u64()?;
        c.i64()?;
    }
    Ok((twophase, subxacts))
}

fn parse_prepare_record(
    header_xid: TransactionId,
    data: &[u8],
) -> Result<(TransactionId, Vec<TransactionId>), String> {
    if data.len() < TWOPHASE_HEADER_LEN {
        return Err(format!(
            "malformed RM_XACT PREPARE record: payload is {} bytes (expected at least {TWOPHASE_HEADER_LEN})",
            data.len()
        ));
    }
    let u32_at = |off: usize| {
        let b = &data[off..off + 4];
        u32::from_ne_bytes([b[0], b[1], b[2], b[3]])
    };
    let i32_at = |off: usize| {
        let b = &data[off..off + 4];
        i32::from_ne_bytes([b[0], b[1], b[2], b[3]])
    };
    let u16_at = |off: usize| {
        let b = &data[off..off + 2];
        u16::from_ne_bytes([b[0], b[1]])
    };
    let magic = u32_at(0);
    if magic != TWOPHASE_MAGIC {
        return Err(format!(
            "malformed RM_XACT PREPARE record: magic 0x{magic:08X} (expected 0x{TWOPHASE_MAGIC:08X})"
        ));
    }
    let xid = u32_at(8);
    if !TransactionIdIsNormal(xid) {
        return Err(format!(
            "malformed RM_XACT PREPARE record: invalid transaction id {xid}"
        ));
    }
    if !TransactionIdIsNormal(header_xid) {
        return Err(format!(
            "malformed RM_XACT PREPARE record: invalid WAL header transaction id {header_xid}"
        ));
    }
    if header_xid != xid {
        return Err(format!(
            "malformed RM_XACT PREPARE record: WAL header xid {header_xid} does not match xl_xact_prepare.xid {xid}"
        ));
    }
    let gidlen = u16_at(54) as usize;
    if gidlen == 0 || gidlen > GIDSIZE {
        return Err(format!(
            "malformed RM_XACT PREPARE record: invalid gidlen {gidlen}"
        ));
    }
    let counts = [
        i32_at(28), // nsubxacts
        i32_at(32), // ncommitrels
        i32_at(36), // nabortrels
        i32_at(40), // ncommitstats
        i32_at(44), // nabortstats
        i32_at(48), // ninvalmsgs
    ];
    for (i, &n) in counts.iter().enumerate() {
        if n < 0 {
            return Err(format!(
                "malformed RM_XACT PREPARE record: negative layout count[{i}] = {n}"
            ));
        }
    }
    let maxalign = |n: usize| (n + 7) & !7;
    let mut off = TWOPHASE_HEADER_LEN;
    let gid = data
        .get(
            off..off.checked_add(gidlen).ok_or_else(|| {
                "malformed RM_XACT PREPARE record: gid length overflow".to_string()
            })?,
        )
        .ok_or_else(|| {
            format!("malformed RM_XACT PREPARE record: gidlen {gidlen} exceeds payload")
        })?;
    if gid.last() != Some(&0) {
        return Err(
            "malformed RM_XACT PREPARE record: GID is not NUL-terminated within gidlen".to_string(),
        );
    }
    off += maxalign(gidlen);
    if off > data.len() {
        return Err(format!(
            "malformed RM_XACT PREPARE record: gid padding exceeds payload ({} bytes)",
            data.len()
        ));
    }
    let elem_sizes = [4usize, 12, 12, 16, 16, 16];
    for (&n, &elem) in counts.iter().zip(elem_sizes.iter()) {
        let bytes = (n as usize)
            .checked_mul(elem)
            .ok_or_else(|| "malformed RM_XACT PREPARE record: array size overflow".to_string())?;
        let padded = maxalign(bytes);
        let end = off
            .checked_add(padded)
            .ok_or_else(|| "malformed RM_XACT PREPARE record: array offset overflow".to_string())?;
        if end > data.len() {
            return Err(format!(
                "malformed RM_XACT PREPARE record: array of {n}x{elem} bytes exceeds payload ({} bytes)",
                data.len()
            ));
        }
        off = end;
    }
    let nsub = counts[0] as usize;
    let mut subxacts = Vec::with_capacity(nsub);
    let sub_off = TWOPHASE_HEADER_LEN + maxalign(gidlen);
    for i in 0..nsub {
        let at = sub_off + i * 4;
        let b = data
            .get(at..at + 4)
            .ok_or_else(|| "malformed RM_XACT PREPARE record: truncated subxacts".to_string())?;
        let sub = u32::from_ne_bytes([b[0], b[1], b[2], b[3]]);
        if !TransactionIdIsNormal(sub) {
            return Err(format!(
                "malformed RM_XACT PREPARE record: invalid subtransaction id {sub}"
            ));
        }
        subxacts.push(sub);
    }
    Ok((xid, subxacts))
}

enum ClogRead {
    Status(i32),
    Unavailable(String),
}

enum SubtransRead {
    Parent(TransactionId),
    Unavailable(String),
}

#[derive(Clone, Debug)]
enum WalOutcome {
    None,
    Committed {
        lsn: XLogRecPtr,
        timeline: TimeLineID,
    },
    Aborted {
        lsn: XLogRecPtr,
        timeline: TimeLineID,
    },
    Prepared {
        lsn: XLogRecPtr,
        timeline: TimeLineID,
    },
    Conflict(String),
}

fn lsn_text(lsn: XLogRecPtr) -> String {
    format!("{:X}/{:08X}", (lsn >> 32) as u32, lsn as u32)
}

pub(crate) struct XactStatusOracle {
    datadir: String,
    control_state: i32,
    next_full: u64,
    oldest_xid: TransactionId,
    checkpoint_lsn: XLogRecPtr,
    wal: XactWalEvidence,
    publisher_lsns: BTreeMap<u64, XLogRecPtr>,
}

impl XactStatusOracle {
    #[cfg(test)]
    pub(crate) fn new(datadir: &str, cf: &ControlFileData) -> Self {
        Self::with_wal(datadir, cf, &XactWalEvidence::default(), &BTreeMap::new())
    }

    pub(crate) fn with_wal(
        datadir: &str,
        cf: &ControlFileData,
        wal: &XactWalEvidence,
        publisher_lsns: &BTreeMap<u64, XLogRecPtr>,
    ) -> Self {
        XactStatusOracle {
            datadir: datadir.to_string(),
            control_state: cf.state,
            next_full: cf.checkPointCopy.nextXid.value,
            oldest_xid: cf.checkPointCopy.oldestXid,
            checkpoint_lsn: cf.checkPoint,
            wal: wal.clone(),
            publisher_lsns: publisher_lsns.clone(),
        }
    }

    /// Classify the publisher transaction of a 64-bit epoch-qualified fxid
    /// from offline `pg_xact` + `pg_control` and correlated RM_XACT WAL
    /// evidence. Anything missing, truncated, ambiguous, conflicting,
    /// recycled, unresolved-prepared/subcommitted, or an in-progress
    /// recovery/standby publisher returns `Unknown` or `InProgress` so callers
    /// keep the conservative refusal.
    pub(crate) fn verdict(&self, fxid: u64) -> PublisherVerdict {
        if self.control_state != DB_SHUTDOWNED
            && self.control_state != DB_SHUTDOWNED_IN_RECOVERY
            && self.control_state != DB_IN_ARCHIVE_RECOVERY
        {
            return PublisherVerdict::new(
                PublisherStatus::Unknown,
                format!(
                    "pg_control state {} is not a shutdown or recovery state; offline publisher status is unavailable",
                    self.control_state
                ),
                EvidenceSource::None,
            );
        }
        if let Err(reason) = self.validate_fxid(fxid) {
            return PublisherVerdict::new(PublisherStatus::Unknown, reason, EvidenceSource::None);
        }
        let xid = fxid as TransactionId;
        let root_lsn = self.publisher_lsns.get(&fxid).copied();
        let clog = read_clog_status(&self.datadir, xid);
        if matches!(clog, ClogRead::Status(TRANSACTION_STATUS_SUB_COMMITTED)) {
            return self.resolve_subcommitted(fxid, xid, root_lsn);
        }
        let wal = self.wal_evidence(xid, root_lsn);
        self.classify_leaf(fxid, xid, &clog, &wal)
    }

    /// Validate a publisher fxid against the checkpoint's full `nextXid` and
    /// `oldestXid` window. Recycled/aliased/future/old-frozen slots stay
    /// fail-closed.
    fn validate_fxid(&self, fxid: u64) -> Result<(), String> {
        let xid = fxid as TransactionId;
        if !TransactionIdIsNormal(xid) {
            return Err(format!(
                "publisher fxid {fxid} does not name a normal transaction id"
            ));
        }
        if self.next_full < FirstNormalFullTransactionId.value {
            return Err(format!(
                "pg_control checkpoint nextXid {} is unavailable for full-xid validation",
                self.next_full
            ));
        }
        if fxid >= self.next_full {
            return Err(format!(
                "publisher fxid {fxid} is not below pg_control checkpoint nextXid {}",
                self.next_full
            ));
        }
        let next_full = FullTransactionId::from_u64(self.next_full);
        let reconstructed = full_xid_from_allowable_at(next_full, xid);
        if reconstructed.to_u64() != fxid {
            return Err(format!(
                "publisher fxid {fxid} does not match full xid {} reconstructed from pg_control nextXid {} (clog slot epoch/recycling is ambiguous)",
                reconstructed.to_u64(),
                self.next_full
            ));
        }
        if TransactionIdIsNormal(self.oldest_xid) {
            let oldest_full = full_xid_from_allowable_at(next_full, self.oldest_xid);
            if oldest_full.to_u64() > self.next_full {
                return Err(format!(
                    "pg_control checkpoint oldestXid {} reconstructs to full xid {} above nextXid {}",
                    self.oldest_xid,
                    oldest_full.to_u64(),
                    self.next_full
                ));
            }
            if fxid < oldest_full.to_u64() {
                return Err(format!(
                    "publisher fxid {fxid} is older than pg_control checkpoint oldestXid full xid {} (pg_xact slot may be truncated, frozen, or recycled)",
                    oldest_full.to_u64()
                ));
            }
        }
        Ok(())
    }

    /// Correlate decoded RM_XACT events for `xid` with the publisher epoch,
    /// filtering out records logged before the publisher's own
    /// `TABLE_DIR_GEN` record (an older epoch can share the low 32 bits) and,
    /// for a clean primary shutdown, records beyond the shutdown checkpoint.
    fn wal_evidence(&self, xid: TransactionId, root_lsn: Option<XLogRecPtr>) -> WalOutcome {
        let upper = if self.control_state == DB_SHUTDOWNED && self.checkpoint_lsn != 0 {
            Some(self.checkpoint_lsn)
        } else {
            None
        };
        let mut committed: Option<(XLogRecPtr, TimeLineID)> = None;
        let mut aborted: Option<(XLogRecPtr, TimeLineID)> = None;
        let mut prepared: Option<(XLogRecPtr, TimeLineID)> = None;
        for event in self.wal.events_for(xid) {
            if let Some(pub_lsn) = root_lsn {
                if event.lsn <= pub_lsn {
                    continue;
                }
            }
            if upper.is_some_and(|u| event.lsn > u) {
                continue;
            }
            let slot = match event.kind {
                WalXactKind::Committed => &mut committed,
                WalXactKind::Aborted => &mut aborted,
                WalXactKind::Prepared => &mut prepared,
            };
            if slot.is_none_or(|(prev, _)| event.lsn > prev) {
                *slot = Some((event.lsn, event.timeline));
            }
        }
        if let (Some((c_lsn, c_tli)), Some((a_lsn, a_tli))) = (committed, aborted) {
            return WalOutcome::Conflict(format!(
                "WAL RM_XACT records conflict for xid {xid}: commit at LSN {} (timeline {c_tli}) vs abort at LSN {} (timeline {a_tli})",
                lsn_text(c_lsn),
                lsn_text(a_lsn)
            ));
        }
        if let Some((t_lsn, t_tli)) = committed.or(aborted) {
            if let Some((p_lsn, p_tli)) = prepared {
                if p_lsn > t_lsn {
                    return WalOutcome::Conflict(format!(
                        "WAL RM_XACT PREPARE record at LSN {} (timeline {p_tli}) follows terminal record at LSN {} (timeline {t_tli}) for xid {xid}",
                        lsn_text(p_lsn),
                        lsn_text(t_lsn)
                    ));
                }
            }
            if let Some((lsn, timeline)) = committed {
                return WalOutcome::Committed { lsn, timeline };
            }
            if let Some((lsn, timeline)) = aborted {
                return WalOutcome::Aborted { lsn, timeline };
            }
            return WalOutcome::None;
        }
        if let Some((lsn, timeline)) = prepared {
            return WalOutcome::Prepared { lsn, timeline };
        }
        WalOutcome::None
    }

    fn classify_leaf(
        &self,
        fxid: u64,
        xid: TransactionId,
        clog: &ClogRead,
        wal: &WalOutcome,
    ) -> PublisherVerdict {
        use PublisherStatus::*;
        match clog {
            ClogRead::Status(TRANSACTION_STATUS_COMMITTED) => match wal {
                WalOutcome::Conflict(msg) => PublisherVerdict::new(
                    Unknown,
                    format!("pg_xact marks xid {xid} committed but {msg}"),
                    EvidenceSource::ClogWal,
                ),
                WalOutcome::Aborted { lsn, timeline } => PublisherVerdict::new(
                    Unknown,
                    format!(
                        "conflict: pg_xact marks xid {xid} committed but WAL RM_XACT abort record at LSN {} (timeline {timeline}) records an aborted transaction",
                        lsn_text(*lsn)
                    ),
                    EvidenceSource::ClogWal,
                ),
                WalOutcome::Committed { lsn, timeline } => PublisherVerdict::new(
                    Committed,
                    format!(
                        "pg_xact marks xid {xid} committed; WAL RM_XACT commit record at LSN {} (timeline {timeline}) confirms",
                        lsn_text(*lsn)
                    ),
                    EvidenceSource::ClogWal,
                ),
                WalOutcome::Prepared { lsn, timeline } => PublisherVerdict::new(
                    Committed,
                    format!(
                        "pg_xact marks xid {xid} committed (WAL RM_XACT PREPARE record at LSN {} timeline {timeline} is superseded by the explicit pg_xact terminal status)",
                        lsn_text(*lsn)
                    ),
                    EvidenceSource::Clog,
                ),
                WalOutcome::None => PublisherVerdict::new(
                    Committed,
                    format!("pg_xact marks xid {xid} committed"),
                    EvidenceSource::Clog,
                ),
            },
            ClogRead::Status(TRANSACTION_STATUS_ABORTED) => match wal {
                WalOutcome::Conflict(msg) => PublisherVerdict::new(
                    Unknown,
                    format!("pg_xact marks xid {xid} aborted but {msg}"),
                    EvidenceSource::ClogWal,
                ),
                WalOutcome::Committed { lsn, timeline } => PublisherVerdict::new(
                    Unknown,
                    format!(
                        "conflict: pg_xact marks xid {xid} aborted but WAL RM_XACT commit record at LSN {} (timeline {timeline}) records a committed transaction",
                        lsn_text(*lsn)
                    ),
                    EvidenceSource::ClogWal,
                ),
                WalOutcome::Aborted { lsn, timeline } => PublisherVerdict::new(
                    Aborted,
                    format!(
                        "pg_xact marks xid {xid} aborted; WAL RM_XACT abort record at LSN {} (timeline {timeline}) confirms",
                        lsn_text(*lsn)
                    ),
                    EvidenceSource::ClogWal,
                ),
                WalOutcome::Prepared { lsn, timeline } => PublisherVerdict::new(
                    Aborted,
                    format!(
                        "pg_xact marks xid {xid} aborted (WAL RM_XACT PREPARE record at LSN {} timeline {timeline} is superseded by the explicit pg_xact terminal status)",
                        lsn_text(*lsn)
                    ),
                    EvidenceSource::Clog,
                ),
                WalOutcome::None => PublisherVerdict::new(
                    Aborted,
                    format!("pg_xact marks xid {xid} aborted"),
                    EvidenceSource::Clog,
                ),
            },
            ClogRead::Status(TRANSACTION_STATUS_IN_PROGRESS) => match wal {
                WalOutcome::Conflict(msg) => PublisherVerdict::new(
                    Unknown,
                    format!("pg_xact marks xid {xid} in progress but {msg}"),
                    EvidenceSource::ClogWal,
                ),
                WalOutcome::Committed { lsn, timeline } => PublisherVerdict::new(
                    Committed,
                    format!(
                        "pg_xact marks xid {xid} in progress but WAL RM_XACT commit record at LSN {} (timeline {timeline}) proves committed",
                        lsn_text(*lsn)
                    ),
                    EvidenceSource::ClogWal,
                ),
                WalOutcome::Aborted { lsn, timeline } => PublisherVerdict::new(
                    Aborted,
                    format!(
                        "pg_xact marks xid {xid} in progress but WAL RM_XACT abort record at LSN {} (timeline {timeline}) proves aborted",
                        lsn_text(*lsn)
                    ),
                    EvidenceSource::ClogWal,
                ),
                WalOutcome::Prepared { lsn, timeline } => PublisherVerdict::new(
                    InProgress,
                    format!(
                        "pg_xact marks xid {xid} in progress and WAL RM_XACT PREPARE record at LSN {} (timeline {timeline}) marks it prepared; a prepared transaction could still commit",
                        lsn_text(*lsn)
                    ),
                    EvidenceSource::ClogWal,
                ),
                WalOutcome::None => {
                    if self.control_state != DB_SHUTDOWNED {
                        return PublisherVerdict::new(
                            InProgress,
                            format!(
                                "pg_xact marks xid {xid} in progress and pg_control is not a clean primary shutdown (state {}); cannot prove the publisher will never commit",
                                self.control_state
                            ),
                            EvidenceSource::Clog,
                        );
                    }
                    match prepared_file_state(&self.datadir, fxid) {
                        Err(why) => PublisherVerdict::new(
                            Unknown,
                            format!(
                                "could not check prepared-transaction state for fxid {fxid}: {why}"
                            ),
                            EvidenceSource::Clog,
                        ),
                        Ok(true) => PublisherVerdict::new(
                            InProgress,
                            format!(
                                "pg_xact marks xid {xid} in progress and prepared-transaction state file exists for fxid {fxid}"
                            ),
                            EvidenceSource::Clog,
                        ),
                        Ok(false) => PublisherVerdict::new(
                            Aborted,
                            format!(
                                "pg_xact marks xid {xid} in progress at clean primary shutdown with no prepared transaction; crash-implicit abort"
                            ),
                            EvidenceSource::Clog,
                        ),
                    }
                }
            },
            ClogRead::Unavailable(why) => match wal {
                WalOutcome::Conflict(msg) => PublisherVerdict::new(
                    Unknown,
                    format!("pg_xact status for xid {xid} unavailable: {why}; {msg}"),
                    EvidenceSource::Wal,
                ),
                WalOutcome::Committed { lsn, timeline } => PublisherVerdict::new(
                    Committed,
                    format!(
                        "pg_xact status for xid {xid} unavailable: {why}; WAL RM_XACT commit record at LSN {} (timeline {timeline}) proves committed",
                        lsn_text(*lsn)
                    ),
                    EvidenceSource::Wal,
                ),
                WalOutcome::Aborted { lsn, timeline } => PublisherVerdict::new(
                    Aborted,
                    format!(
                        "pg_xact status for xid {xid} unavailable: {why}; WAL RM_XACT abort record at LSN {} (timeline {timeline}) proves aborted",
                        lsn_text(*lsn)
                    ),
                    EvidenceSource::Wal,
                ),
                WalOutcome::Prepared { lsn, timeline } => PublisherVerdict::new(
                    InProgress,
                    format!(
                        "pg_xact status for xid {xid} unavailable: {why}; WAL RM_XACT PREPARE record at LSN {} (timeline {timeline}) marks it prepared; a prepared transaction could still commit",
                        lsn_text(*lsn)
                    ),
                    EvidenceSource::Wal,
                ),
                WalOutcome::None => match prepared_file_state(&self.datadir, fxid) {
                    Err(err) => PublisherVerdict::new(
                        Unknown,
                        format!(
                            "pg_xact status for xid {xid} unavailable: {why}; could not check prepared-transaction state for fxid {fxid}: {err}"
                        ),
                        EvidenceSource::None,
                    ),
                    Ok(true) => PublisherVerdict::new(
                        InProgress,
                        format!(
                            "pg_xact status for xid {xid} unavailable: {why}; prepared-transaction state file exists for fxid {fxid} (could still commit)"
                        ),
                        EvidenceSource::PreparedFile,
                    ),
                    Ok(false) => PublisherVerdict::new(
                        Unknown,
                        format!(
                            "pg_xact status for xid {xid} unavailable: {why}; no WAL RM_XACT commit/abort/prepare record or prepared-transaction state file proves status"
                        ),
                        EvidenceSource::None,
                    ),
                },
            },
            ClogRead::Status(TRANSACTION_STATUS_SUB_COMMITTED) => PublisherVerdict::new(
                Unknown,
                format!("pg_xact marks xid {xid} subcommitted; unresolved subtransaction status"),
                EvidenceSource::Clog,
            ),
            ClogRead::Status(other) => PublisherVerdict::new(
                Unknown,
                format!("pg_xact has unrecognized status {other} for xid {xid}"),
                EvidenceSource::Clog,
            ),
        }
    }

    fn resolve_subcommitted(
        &self,
        fxid: u64,
        xid: TransactionId,
        root_lsn: Option<XLogRecPtr>,
    ) -> PublisherVerdict {
        use PublisherStatus::*;
        let child_wal = self.wal_evidence(xid, root_lsn);
        match child_wal {
            WalOutcome::Conflict(msg) => {
                return PublisherVerdict::new(
                    Unknown,
                    format!("pg_xact marks xid {xid} subcommitted; {msg}"),
                    EvidenceSource::ClogWal,
                );
            }
            WalOutcome::Committed { lsn, timeline } => {
                return PublisherVerdict::new(
                    Committed,
                    format!(
                        "pg_xact marks xid {xid} subcommitted; WAL RM_XACT commit record at LSN {} (timeline {timeline}) proves committed",
                        lsn_text(lsn)
                    ),
                    EvidenceSource::ClogWal,
                );
            }
            WalOutcome::Aborted { lsn, timeline } => {
                return PublisherVerdict::new(
                    Aborted,
                    format!(
                        "pg_xact marks xid {xid} subcommitted; WAL RM_XACT abort record at LSN {} (timeline {timeline}) proves aborted",
                        lsn_text(lsn)
                    ),
                    EvidenceSource::ClogWal,
                );
            }
            WalOutcome::Prepared { lsn, timeline } => {
                return PublisherVerdict::new(
                    InProgress,
                    format!(
                        "pg_xact marks xid {xid} subcommitted; WAL RM_XACT PREPARE record at LSN {} (timeline {timeline}) marks the transaction prepared; it could still commit",
                        lsn_text(lsn)
                    ),
                    EvidenceSource::ClogWal,
                );
            }
            WalOutcome::None => {}
        }

        let next_full = FullTransactionId::from_u64(self.next_full);
        let mut current_xid = xid;
        let mut current_fxid = fxid;
        let mut seen: BTreeSet<TransactionId> = BTreeSet::new();
        for _ in 0..MAX_SUBTRANS_DEPTH {
            if !seen.insert(current_xid) {
                return PublisherVerdict::new(
                    Unknown,
                    format!(
                        "pg_xact marks xid {xid} subcommitted; pg_subtrans parent chain contains a cycle at xid {current_xid}"
                    ),
                    EvidenceSource::Clog,
                );
            }
            let parent_xid = match read_subtrans_parent(&self.datadir, current_xid) {
                SubtransRead::Parent(p) => p,
                SubtransRead::Unavailable(why) => {
                    return PublisherVerdict::new(
                        Unknown,
                        format!(
                            "pg_xact marks xid {xid} subcommitted; pg_subtrans parent lookup for xid {current_xid} unavailable: {why}"
                        ),
                        EvidenceSource::Clog,
                    );
                }
            };
            if !TransactionIdIsNormal(parent_xid) {
                return PublisherVerdict::new(
                    Unknown,
                    format!(
                        "pg_xact marks xid {xid} subcommitted; pg_subtrans entry for xid {current_xid} has invalid parent xid {parent_xid}"
                    ),
                    EvidenceSource::Clog,
                );
            }
            let parent_full = full_xid_from_allowable_at(next_full, parent_xid);
            if let Err(why) = self.validate_fxid(parent_full.to_u64()) {
                return PublisherVerdict::new(
                    Unknown,
                    format!(
                        "pg_xact marks xid {xid} subcommitted; pg_subtrans parent xid {parent_xid}: {why}"
                    ),
                    EvidenceSource::Clog,
                );
            }
            if parent_full.to_u64() >= current_fxid {
                return PublisherVerdict::new(
                    Unknown,
                    format!(
                        "pg_xact marks xid {xid} subcommitted; pg_subtrans parent fxid {} is not older than child fxid {current_fxid}",
                        parent_full.to_u64()
                    ),
                    EvidenceSource::Clog,
                );
            }
            let parent_clog = read_clog_status(&self.datadir, parent_xid);
            let parent_wal = self.wal_evidence(parent_xid, root_lsn);
            if matches!(
                parent_clog,
                ClogRead::Status(TRANSACTION_STATUS_SUB_COMMITTED)
            ) {
                match parent_wal {
                    WalOutcome::Conflict(msg) => {
                        return PublisherVerdict::new(
                            Unknown,
                            format!(
                                "pg_xact marks xid {xid} subcommitted; pg_subtrans parent xid {parent_xid} is subcommitted and {msg}"
                            ),
                            EvidenceSource::ClogWal,
                        );
                    }
                    WalOutcome::Committed { lsn, timeline } => {
                        return PublisherVerdict::new(
                            Committed,
                            format!(
                                "pg_xact marks xid {xid} subcommitted; pg_subtrans parent xid {parent_xid} is subcommitted with WAL RM_XACT commit record at LSN {} (timeline {timeline})",
                                lsn_text(lsn)
                            ),
                            EvidenceSource::ClogWal,
                        );
                    }
                    WalOutcome::Aborted { lsn, timeline } => {
                        return PublisherVerdict::new(
                            Aborted,
                            format!(
                                "pg_xact marks xid {xid} subcommitted; pg_subtrans parent xid {parent_xid} is subcommitted with WAL RM_XACT abort record at LSN {} (timeline {timeline})",
                                lsn_text(lsn)
                            ),
                            EvidenceSource::ClogWal,
                        );
                    }
                    WalOutcome::Prepared { lsn, timeline } => {
                        return PublisherVerdict::new(
                            InProgress,
                            format!(
                                "pg_xact marks xid {xid} subcommitted; pg_subtrans parent xid {parent_xid} is subcommitted with WAL RM_XACT PREPARE record at LSN {} (timeline {timeline})",
                                lsn_text(lsn)
                            ),
                            EvidenceSource::ClogWal,
                        );
                    }
                    WalOutcome::None => {
                        current_xid = parent_xid;
                        current_fxid = parent_full.to_u64();
                        continue;
                    }
                }
            }
            let parent_verdict =
                self.classify_leaf(parent_full.to_u64(), parent_xid, &parent_clog, &parent_wal);
            let prefix = format!(
                "pg_xact marks xid {xid} subcommitted; pg_subtrans resolves parent xid {parent_xid} (fxid {})",
                parent_full.to_u64()
            );
            return PublisherVerdict::new(
                parent_verdict.status,
                format!(
                    "{prefix} to {}: {}",
                    parent_verdict.status.label(),
                    parent_verdict.reason
                ),
                parent_verdict.evidence,
            );
        }
        PublisherVerdict::new(
            Unknown,
            format!(
                "pg_xact marks xid {xid} subcommitted; pg_subtrans parent chain exceeds {MAX_SUBTRANS_DEPTH} links"
            ),
            EvidenceSource::Clog,
        )
    }
}

/// `FullTransactionIdFromAllowableAt` (access/transam.h): the unique full
/// xid at or before `next_full` whose low 32 bits are `xid`.
fn full_xid_from_allowable_at(
    next_full: FullTransactionId,
    xid: TransactionId,
) -> FullTransactionId {
    if !TransactionIdIsNormal(xid) {
        return FullTransactionId::from_epoch_and_xid(0, xid);
    }
    let mut epoch = next_full.epoch();
    if xid > next_full.xid() {
        epoch = epoch.saturating_sub(1);
    }
    FullTransactionId::from_epoch_and_xid(epoch, xid)
}

fn slru_file_name(segno: u32) -> String {
    format!("{:04X}", segno)
}

fn clog_location(xid: TransactionId) -> (u32, usize, usize, u32) {
    let page = xid / CLOG_XACTS_PER_PAGE;
    let segno = page / SLRU_PAGES_PER_SEGMENT;
    let rpageno = (page % SLRU_PAGES_PER_SEGMENT) as usize;
    let byte_in_page = (xid % CLOG_XACTS_PER_PAGE / CLOG_XACTS_PER_BYTE) as usize;
    let shift = (xid % CLOG_XACTS_PER_BYTE) * CLOG_BITS_PER_XACT;
    (segno, rpageno, byte_in_page, shift)
}

fn read_slru_page(path: &str, rpageno: usize) -> Result<[u8; BLCKSZ], String> {
    let mut file = match File::open(path) {
        Ok(f) => f,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
            return Err(format!("segment file \"{path}\" is missing"));
        }
        Err(e) => return Err(format!("could not open \"{path}\": {e}")),
    };
    let page_off = (rpageno * BLCKSZ) as u64;
    if let Err(e) = file.seek(SeekFrom::Start(page_off)) {
        return Err(format!("could not seek \"{path}\": {e}"));
    }
    let mut page = [0u8; BLCKSZ];
    if let Err(e) = file.read_exact(&mut page) {
        return Err(format!(
            "could not read full SLRU page at offset {page_off} of \"{path}\": {e}"
        ));
    }
    Ok(page)
}

fn read_clog_status(datadir: &str, xid: TransactionId) -> ClogRead {
    let (segno, rpageno, byte_in_page, shift) = clog_location(xid);
    let path = format!("{datadir}/pg_xact/{}", slru_file_name(segno));
    match read_slru_page(&path, rpageno) {
        Ok(page) => {
            let byte = page[byte_in_page];
            let status = ((byte as u32 >> shift) & 0x3) as i32;
            ClogRead::Status(status)
        }
        Err(why) => ClogRead::Unavailable(why),
    }
}

fn read_subtrans_parent(datadir: &str, xid: TransactionId) -> SubtransRead {
    let page = xid / SUBTRANS_XACTS_PER_PAGE;
    let segno = page / SLRU_PAGES_PER_SEGMENT;
    let rpageno = (page % SLRU_PAGES_PER_SEGMENT) as usize;
    let entry = (xid % SUBTRANS_XACTS_PER_PAGE) as usize;
    let path = format!("{datadir}/pg_subtrans/{}", slru_file_name(segno));
    match read_slru_page(&path, rpageno) {
        Ok(page) => {
            let off = entry * core::mem::size_of::<TransactionId>();
            let parent = TransactionId::from_ne_bytes([
                page[off],
                page[off + 1],
                page[off + 2],
                page[off + 3],
            ]);
            SubtransRead::Parent(parent)
        }
        Err(why) => SubtransRead::Unavailable(why),
    }
}

fn prepared_file_state(datadir: &str, fxid: u64) -> Result<bool, String> {
    let epoch = (fxid >> 32) as u32;
    let xid = fxid as TransactionId;
    let path = format!("{datadir}/pg_twophase/{epoch:08X}{xid:08X}");
    match std::fs::symlink_metadata(&path) {
        Ok(_) => Ok(true),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(false),
        Err(e) => Err(format!("could not inspect \"{path}\": {e}")),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn temp_datadir(label: &str) -> std::path::PathBuf {
        let dir =
            std::env::temp_dir().join(format!("pg_checksums_xact_{label}_{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn write_xact_stat(dir: &std::path::Path, xid: u32, status: u8) {
        std::fs::create_dir_all(dir.join("pg_xact")).unwrap();
        let page = xid / CLOG_XACTS_PER_PAGE;
        let segno = page / SLRU_PAGES_PER_SEGMENT;
        let rpageno = (page % SLRU_PAGES_PER_SEGMENT) as usize;
        let path = dir.join(format!("pg_xact/{:04X}", segno));
        let mut bytes = match std::fs::read(&path) {
            Ok(b) => b,
            Err(_) => vec![0u8; (rpageno + 1) * BLCKSZ],
        };
        let need = (rpageno + 1) * BLCKSZ;
        if bytes.len() < need {
            bytes.resize(need, 0);
        }
        let byte = ((xid % CLOG_XACTS_PER_PAGE) / CLOG_XACTS_PER_BYTE) as usize;
        let shift = (xid % CLOG_XACTS_PER_BYTE) * CLOG_BITS_PER_XACT;
        let idx = rpageno * BLCKSZ + byte;
        bytes[idx] = (bytes[idx] & !(0b11u8 << shift)) | (status << shift);
        std::fs::write(&path, &bytes).unwrap();
    }

    fn write_subtrans_parent(dir: &std::path::Path, xid: u32, parent: u32) {
        std::fs::create_dir_all(dir.join("pg_subtrans")).unwrap();
        let page = xid / SUBTRANS_XACTS_PER_PAGE;
        let segno = page / SLRU_PAGES_PER_SEGMENT;
        let rpageno = (page % SLRU_PAGES_PER_SEGMENT) as usize;
        let path = dir.join(format!("pg_subtrans/{:04X}", segno));
        let mut bytes = match std::fs::read(&path) {
            Ok(b) => b,
            Err(_) => vec![0u8; (rpageno + 1) * BLCKSZ],
        };
        let need = (rpageno + 1) * BLCKSZ;
        if bytes.len() < need {
            bytes.resize(need, 0);
        }
        let entry = (xid % SUBTRANS_XACTS_PER_PAGE) as usize;
        let off = rpageno * BLCKSZ + entry * 4;
        bytes[off..off + 4].copy_from_slice(&parent.to_ne_bytes());
        std::fs::write(&path, &bytes).unwrap();
    }

    fn control(state: i32, next_xid: u64) -> ControlFileData {
        let mut cf = ControlFileData::ZEROED;
        cf.state = state;
        cf.checkPointCopy.nextXid = FullTransactionId::from_u64(next_xid);
        cf
    }

    fn commit_prepared_payload(twophase_xid: u32) -> Vec<u8> {
        let mut body = Vec::new();
        body.extend_from_slice(&0i64.to_ne_bytes());
        body.extend_from_slice(&(XACT_XINFO_HAS_TWOPHASE).to_ne_bytes());
        body.extend_from_slice(&twophase_xid.to_ne_bytes());
        body
    }

    fn prepare_payload(xid: u32, subxacts: &[u32]) -> Vec<u8> {
        let mut body = vec![0u8; TWOPHASE_HEADER_LEN];
        body[0..4].copy_from_slice(&TWOPHASE_MAGIC.to_ne_bytes());
        body[8..12].copy_from_slice(&xid.to_ne_bytes());
        body[28..32].copy_from_slice(&(subxacts.len() as i32).to_ne_bytes());
        let gid = b"g\0";
        body[54..56].copy_from_slice(&(gid.len() as u16).to_ne_bytes());
        body.extend_from_slice(gid);
        while !body.len().is_multiple_of(8) {
            body.push(0);
        }
        for sx in subxacts {
            body.extend_from_slice(&sx.to_ne_bytes());
        }
        while !body.len().is_multiple_of(8) {
            body.push(0);
        }
        body
    }

    #[test]
    fn full_xid_reconstruction_respects_epoch_boundary() {
        let next = FullTransactionId::from_epoch_and_xid(1, 100);
        assert_eq!(
            full_xid_from_allowable_at(next, 50).to_u64(),
            FullTransactionId::from_epoch_and_xid(1, 50).to_u64()
        );
        assert_eq!(
            full_xid_from_allowable_at(next, 200).to_u64(),
            FullTransactionId::from_epoch_and_xid(0, 200).to_u64()
        );
        let next = FullTransactionId::from_epoch_and_xid(0, 100);
        assert_eq!(
            full_xid_from_allowable_at(next, 200).to_u64(),
            FullTransactionId::from_epoch_and_xid(0, 200).to_u64()
        );
    }

    #[test]
    fn clog_location_matches_slru_2bit_layout() {
        assert_eq!(clog_location(7), (0, 0, 1, 6));
        assert_eq!(clog_location(32768), (0, 1, 0, 0));
        assert_eq!(clog_location(1_048_576), (1, 0, 0, 0));
        assert_eq!(slru_file_name(0), "0000");
        assert_eq!(slru_file_name(1), "0001");
        assert_eq!(slru_file_name(0x0FFF), "0FFF");
    }

    #[test]
    fn unavailable_control_next_xid_and_non_normal_fxid_fail_closed() {
        let dir = temp_datadir("unavailable");
        let datadir = dir.to_string_lossy().into_owned();
        let mut cf = ControlFileData::ZEROED;
        cf.state = DB_SHUTDOWNED;
        let oracle = XactStatusOracle::new(&datadir, &cf);
        assert_eq!(oracle.verdict(7).status, PublisherStatus::Unknown);
        cf.checkPointCopy.nextXid = FullTransactionId::from_epoch_and_xid(0, 20);
        let oracle = XactStatusOracle::new(&datadir, &cf);
        assert_eq!(oracle.verdict(0).status, PublisherStatus::Unknown);
        // Missing pg_xact directory/segment is unknown, never guessed.
        assert_eq!(oracle.verdict(7).status, PublisherStatus::Unknown);
        // Epoch-aliased fxid cannot use the current CLOG slot.
        let aliased = FullTransactionId::from_epoch_and_xid(1, 7).to_u64();
        assert_eq!(oracle.verdict(aliased).status, PublisherStatus::Unknown);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn clog_status_and_prepared_state_classification() {
        let dir = temp_datadir("clog-status");
        let datadir = dir.to_string_lossy().into_owned();
        let mut cf = control(DB_SHUTDOWNED, 20);
        let oracle = XactStatusOracle::new(&datadir, &cf);
        // xid 10 committed (byte 2, bits 4-5), xid 11 aborted (bits 6-7),
        // xid 12 subcommitted (byte 3, bits 0-1), xid 13 in progress (0).
        write_xact_stat(&dir, 10, 1);
        write_xact_stat(&dir, 11, 2);
        write_xact_stat(&dir, 12, 3);
        assert_eq!(oracle.verdict(10).status, PublisherStatus::Committed);
        assert_eq!(oracle.verdict(11).status, PublisherStatus::Aborted);
        assert_eq!(oracle.verdict(12).status, PublisherStatus::Unknown);
        // Clean primary shutdown + no prepared file: in-progress is crash-implicit abort.
        assert_eq!(oracle.verdict(13).status, PublisherStatus::Aborted);

        // Preparing xid 13 makes in-progress ambiguous -> fail closed.
        write_fake_twophase(&dir, 13);
        assert_eq!(oracle.verdict(13).status, PublisherStatus::InProgress);

        // Recovery/standby shutdown cannot prove an in-progress publisher dead.
        cf.state = DB_SHUTDOWNED_IN_RECOVERY;
        let oracle = XactStatusOracle::new(&datadir, &cf);
        assert_eq!(oracle.verdict(14).status, PublisherStatus::InProgress);
        let _ = std::fs::remove_dir_all(&dir);
    }

    fn write_fake_twophase(dir: &std::path::Path, fxid: u64) {
        std::fs::create_dir_all(dir.join("pg_twophase")).unwrap();
        let epoch = (fxid >> 32) as u32;
        let xid = fxid as u32;
        std::fs::write(
            dir.join(format!("pg_twophase/{epoch:08X}{xid:08X}")),
            b"prepared",
        )
        .unwrap();
    }

    #[test]
    fn recovery_state_trusts_explicit_committed_and_aborted_clog_statuses() {
        let dir = temp_datadir("recovery-explicit");
        let datadir = dir.to_string_lossy().into_owned();
        write_xact_stat(&dir, 10, 1);
        write_xact_stat(&dir, 11, 2);
        write_xact_stat(&dir, 12, 0);
        let oracle = XactStatusOracle::new(&datadir, &control(DB_SHUTDOWNED_IN_RECOVERY, 20));
        let committed = oracle.verdict(10);
        assert_eq!(committed.status, PublisherStatus::Committed);
        assert_eq!(committed.evidence, EvidenceSource::Clog);
        assert!(committed.reason.contains("pg_xact marks xid 10 committed"));
        let aborted = oracle.verdict(11);
        assert_eq!(aborted.status, PublisherStatus::Aborted);
        assert!(aborted.reason.contains("pg_xact marks xid 11 aborted"));
        // In-progress remains ambiguous in recovery even without a prepared file.
        let inprog = oracle.verdict(12);
        assert_eq!(inprog.status, PublisherStatus::InProgress);
        assert!(inprog.reason.contains("not a clean primary shutdown"));
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn archive_recovery_state_trusts_explicit_status_and_keeps_in_progress_fail_closed() {
        let dir = temp_datadir("archive-recovery-explicit");
        let datadir = dir.to_string_lossy().into_owned();
        write_xact_stat(&dir, 10, 1);
        write_xact_stat(&dir, 11, 2);
        write_xact_stat(&dir, 12, 0);
        let oracle = XactStatusOracle::new(&datadir, &control(DB_IN_ARCHIVE_RECOVERY, 20));
        assert_eq!(oracle.verdict(10).status, PublisherStatus::Committed);
        assert_eq!(oracle.verdict(11).status, PublisherStatus::Aborted);
        let inprog = oracle.verdict(12);
        assert_eq!(inprog.status, PublisherStatus::InProgress);
        assert!(inprog
            .reason
            .contains("not a clean primary shutdown (state 5)"));
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn wal_evidence_supplements_missing_or_truncated_clog_with_epoch_correlation() {
        let dir = temp_datadir("wal-supplement");
        let datadir = dir.to_string_lossy().into_owned();
        // xid 10 has no CLOG at all; correlated WAL terminal/prepare records decide.
        let mut pub_lsns = BTreeMap::new();
        pub_lsns.insert(10u64, 100u64);
        let mut wal = XactWalEvidence::default();
        wal.record(10, 1, 200, WalXactKind::Committed);
        let oracle =
            XactStatusOracle::with_wal(&datadir, &control(DB_SHUTDOWNED, 20), &wal, &pub_lsns);
        let v = oracle.verdict(10);
        assert_eq!(v.status, PublisherStatus::Committed);
        assert_eq!(v.evidence, EvidenceSource::Wal);
        assert!(v.reason.contains("WAL RM_XACT commit record"));
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn wal_evidence_correlates_after_publish_lsn_and_rejects_old_epoch_records() {
        let dir = temp_datadir("wal-epoch");
        let datadir = dir.to_string_lossy().into_owned();
        let mut pub_lsns = BTreeMap::new();
        pub_lsns.insert(10u64, 100u64);
        let mut wal = XactWalEvidence::default();
        // An abort record before the publisher's TABLE_DIR_GEN LSN cannot be
        // the same epoch publish; it must not prove the ahead record aborted.
        wal.record(10, 1, 50, WalXactKind::Aborted);
        let oracle =
            XactStatusOracle::with_wal(&datadir, &control(DB_SHUTDOWNED, 20), &wal, &pub_lsns);
        let v = oracle.verdict(10);
        assert_eq!(v.status, PublisherStatus::Unknown);
        assert!(v.reason.contains("no WAL RM_XACT"));

        // A commit/abort record after the publisher LSN is correlated.
        wal.record(10, 1, 150, WalXactKind::Aborted);
        let oracle =
            XactStatusOracle::with_wal(&datadir, &control(DB_SHUTDOWNED, 20), &wal, &pub_lsns);
        assert_eq!(oracle.verdict(10).status, PublisherStatus::Aborted);

        // In clean primary shutdown, a WAL record after the shutdown
        // checkpoint is not applied to this image.
        let mut future = XactWalEvidence::default();
        future.record(10, 1, 250, WalXactKind::Aborted);
        let mut cf = control(DB_SHUTDOWNED, 20);
        cf.checkPoint = 200;
        let oracle = XactStatusOracle::with_wal(&datadir, &cf, &future, &pub_lsns);
        assert_eq!(oracle.verdict(10).status, PublisherStatus::Unknown);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn wal_evidence_conflicts_and_prepared_records_fail_closed_as_required() {
        let dir = temp_datadir("wal-conflict");
        let datadir = dir.to_string_lossy().into_owned();
        write_xact_stat(&dir, 10, 2); // CLOG aborted
        let mut pub_lsns = BTreeMap::new();
        pub_lsns.insert(10u64, 100u64);
        let mut wal = XactWalEvidence::default();
        wal.record(10, 1, 150, WalXactKind::Committed);
        let oracle =
            XactStatusOracle::with_wal(&datadir, &control(DB_SHUTDOWNED, 20), &wal, &pub_lsns);
        let v = oracle.verdict(10);
        assert_eq!(v.status, PublisherStatus::Unknown);
        assert_eq!(v.evidence, EvidenceSource::ClogWal);
        assert!(v.reason.contains("conflict"));

        // WAL self-conflict commit + abort fails closed.
        let mut conflict = XactWalEvidence::default();
        conflict.record(10, 1, 150, WalXactKind::Committed);
        conflict.record(10, 1, 160, WalXactKind::Aborted);
        let oracle =
            XactStatusOracle::with_wal(&datadir, &control(DB_SHUTDOWNED, 20), &conflict, &pub_lsns);
        assert_eq!(oracle.verdict(10).status, PublisherStatus::Unknown);

        // A prepared WAL record without terminal status stays in-progress even
        // on a clean primary shutdown; a prepared file alone also stays in-progress.
        let dir2 = temp_datadir("wal-prepared");
        let datadir2 = dir2.to_string_lossy().into_owned();
        let mut prepare = XactWalEvidence::default();
        prepare.record(10, 1, 150, WalXactKind::Prepared);
        let oracle =
            XactStatusOracle::with_wal(&datadir2, &control(DB_SHUTDOWNED, 20), &prepare, &pub_lsns);
        let v = oracle.verdict(10);
        assert_eq!(v.status, PublisherStatus::InProgress);
        assert!(v.reason.contains("PREPARE"));
        write_fake_twophase(&dir2, 10);
        let v = XactStatusOracle::new(&datadir2, &control(DB_SHUTDOWNED, 20)).verdict(10);
        assert_eq!(v.status, PublisherStatus::InProgress);
        assert_eq!(v.evidence, EvidenceSource::PreparedFile);
        // A terminal prepared WAL record resolves the prepared file.
        let mut commit_prepared = XactWalEvidence::default();
        commit_prepared.record(10, 1, 150, WalXactKind::Committed);
        let oracle = XactStatusOracle::with_wal(
            &datadir2,
            &control(DB_SHUTDOWNED, 20),
            &commit_prepared,
            &pub_lsns,
        );
        assert_eq!(oracle.verdict(10).status, PublisherStatus::Committed);
        let _ = std::fs::remove_dir_all(&dir);
        let _ = std::fs::remove_dir_all(&dir2);
    }

    #[test]
    fn subcommitted_resolves_through_pg_subtrans_or_fails_closed() {
        let dir = temp_datadir("subtrans");
        let datadir = dir.to_string_lossy().into_owned();
        write_xact_stat(&dir, 10, 3); // child subcommitted
        write_xact_stat(&dir, 9, 1); // parent committed
        write_subtrans_parent(&dir, 10, 9);
        let oracle = XactStatusOracle::new(&datadir, &control(DB_SHUTDOWNED, 20));
        let v = oracle.verdict(10);
        assert_eq!(v.status, PublisherStatus::Committed);
        assert!(v.reason.contains("pg_subtrans resolves parent xid 9"));

        write_xact_stat(&dir, 9, 2); // parent aborted
        assert_eq!(oracle.verdict(10).status, PublisherStatus::Aborted);

        // Parent in progress on clean primary shutdown without prepared file is
        // crash-implicit aborted, so the child is aborted too.
        write_xact_stat(&dir, 9, 0);
        assert_eq!(oracle.verdict(10).status, PublisherStatus::Aborted);
        write_fake_twophase(&dir, 9);
        assert_eq!(oracle.verdict(10).status, PublisherStatus::InProgress);

        // Missing or truncated pg_subtrans fails closed.
        std::fs::remove_dir_all(dir.join("pg_subtrans")).unwrap();
        assert_eq!(oracle.verdict(10).status, PublisherStatus::Unknown);
        std::fs::create_dir_all(dir.join("pg_subtrans")).unwrap();
        std::fs::write(dir.join("pg_subtrans/0000"), [0u8; 7]).unwrap();
        let v = oracle.verdict(10);
        assert_eq!(v.status, PublisherStatus::Unknown);
        assert!(v.reason.contains("could not read full SLRU page"));

        // Invalid parent (not older / zero) fails closed.
        write_subtrans_parent(&dir, 10, 11);
        assert_eq!(oracle.verdict(10).status, PublisherStatus::Unknown);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn oldest_xid_and_future_xids_fail_closed() {
        let dir = temp_datadir("oldest");
        let datadir = dir.to_string_lossy().into_owned();
        write_xact_stat(&dir, 10, 2);
        let mut cf = control(DB_SHUTDOWNED, 20);
        cf.checkPointCopy.oldestXid = 11;
        let oracle = XactStatusOracle::new(&datadir, &cf);
        let v = oracle.verdict(10);
        assert_eq!(v.status, PublisherStatus::Unknown);
        assert!(v
            .reason
            .contains("older than pg_control checkpoint oldestXid"));
        // Below nextXid but future low32 below current next.xid reconstructs
        // to a different full xid when the epoch differs.
        let aliased = FullTransactionId::from_epoch_and_xid(1, 10).to_u64();
        assert_eq!(oracle.verdict(aliased).status, PublisherStatus::Unknown);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn xact_wal_record_decoder_validates_commit_abort_prepare_and_prepared() {
        // Plain commit/abort: 8-byte xact_time.
        let time = 0i64.to_ne_bytes();
        let commit = decode_xact_wal_record(XLOG_XACT_COMMIT, 10, &time)
            .unwrap()
            .unwrap();
        assert_eq!(commit.xid, 10);
        assert_eq!(commit.kind, WalXactKind::Committed);
        let abort = decode_xact_wal_record(XLOG_XACT_ABORT, 11, &time)
            .unwrap()
            .unwrap();
        assert_eq!(abort.kind, WalXactKind::Aborted);
        // Commit with subxacts and dbinfo.
        let mut body = Vec::new();
        body.extend_from_slice(&time);
        let xinfo = XACT_XINFO_HAS_DBINFO | XACT_XINFO_HAS_SUBXACTS;
        body.extend_from_slice(&xinfo.to_ne_bytes());
        body.extend_from_slice(&1663u32.to_ne_bytes());
        body.extend_from_slice(&5u32.to_ne_bytes());
        body.extend_from_slice(&2i32.to_ne_bytes());
        body.extend_from_slice(&12u32.to_ne_bytes());
        body.extend_from_slice(&13u32.to_ne_bytes());
        let decoded = decode_xact_wal_record(XLOG_XACT_COMMIT | XLOG_XACT_HAS_INFO, 10, &body)
            .unwrap()
            .unwrap();
        assert_eq!(decoded.subxacts, vec![12, 13]);

        // Prepared commit uses payload twophase xid, header xid is ignored.
        let prep = commit_prepared_payload(10);
        let decoded =
            decode_xact_wal_record(XLOG_XACT_COMMIT_PREPARED | XLOG_XACT_HAS_INFO, 0, &prep)
                .unwrap()
                .unwrap();
        assert_eq!(decoded.xid, 10);
        assert_eq!(decoded.kind, WalXactKind::Committed);

        // PREPARE header+payload agree.
        let prepare = prepare_payload(10, &[11, 12]);
        let decoded = decode_xact_wal_record(XLOG_XACT_PREPARE, 10, &prepare)
            .unwrap()
            .unwrap();
        assert_eq!(decoded.xid, 10);
        assert_eq!(decoded.kind, WalXactKind::Prepared);
        assert_eq!(decoded.subxacts, vec![11, 12]);

        // Non-status opcodes skipped.
        assert!(decode_xact_wal_record(XLOG_XACT_ASSIGNMENT, 10, &[])
            .unwrap()
            .is_none());
        assert!(decode_xact_wal_record(XLOG_XACT_INVALIDATIONS, 10, &[])
            .unwrap()
            .is_none());
    }

    #[test]
    fn malformed_xact_records_are_rejected() {
        // Truncated plain commit/abort and invalid header xid.
        assert!(decode_xact_wal_record(XLOG_XACT_COMMIT, 10, &[0u8; 3]).is_err());
        assert!(decode_xact_wal_record(XLOG_XACT_ABORT, 0, &0i64.to_ne_bytes()).is_err());
        // Oversized/negative subxact counts.
        let mut body = Vec::new();
        body.extend_from_slice(&0i64.to_ne_bytes());
        body.extend_from_slice(&XACT_XINFO_HAS_SUBXACTS.to_ne_bytes());
        body.extend_from_slice(&(-1i32).to_ne_bytes());
        assert!(decode_xact_wal_record(XLOG_XACT_COMMIT | XLOG_XACT_HAS_INFO, 10, &body).is_err());
        let mut body = Vec::new();
        body.extend_from_slice(&0i64.to_ne_bytes());
        body.extend_from_slice(&XACT_XINFO_HAS_SUBXACTS.to_ne_bytes());
        body.extend_from_slice(&i32::MAX.to_ne_bytes());
        assert!(decode_xact_wal_record(XLOG_XACT_COMMIT | XLOG_XACT_HAS_INFO, 10, &body).is_err());
        // Prepared commit missing HAS_TWOPHASE or invalid prepared xid.
        let mut body = Vec::new();
        body.extend_from_slice(&0i64.to_ne_bytes());
        body.extend_from_slice(&0u32.to_ne_bytes());
        assert!(
            decode_xact_wal_record(XLOG_XACT_COMMIT_PREPARED | XLOG_XACT_HAS_INFO, 0, &body)
                .is_err()
        );
        let bad_prep = commit_prepared_payload(0);
        assert!(decode_xact_wal_record(
            XLOG_XACT_COMMIT_PREPARED | XLOG_XACT_HAS_INFO,
            0,
            &bad_prep
        )
        .is_err());
        // PREPARE: truncated header, wrong magic, mismatched header xid, bad gid.
        assert!(decode_xact_wal_record(XLOG_XACT_PREPARE, 10, &[0u8; 70]).is_err());
        let mut prep = prepare_payload(10, &[]);
        let mut bad_magic = prep.clone();
        bad_magic[0..4].copy_from_slice(&0u32.to_ne_bytes());
        assert!(decode_xact_wal_record(XLOG_XACT_PREPARE, 10, &bad_magic).is_err());
        assert!(decode_xact_wal_record(XLOG_XACT_PREPARE, 11, &prep).is_err());
        prep[54..56].copy_from_slice(&0u16.to_ne_bytes());
        assert!(decode_xact_wal_record(XLOG_XACT_PREPARE, 10, &prep).is_err());
        // Unknown RM_XACT opcode.
        assert!(decode_xact_wal_record(0x70, 10, &[]).is_err());
    }
}
