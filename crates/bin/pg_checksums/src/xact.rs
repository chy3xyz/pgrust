//! Offline publisher transaction-status evidence for `pg_checksums --wal-dir`.
//!
//! `XLOG_SMGR_TABLE_DIR_GEN` records (and columnar manifests/`WALGEN`
//! stamps) name their publisher by a 64-bit epoch-qualified
//! `publisher_fxid`. A publish that never committed can leave its
//! `TABLE_DIR_GEN` WAL record ahead of the live effective `CURRENT` generation;
//! the offline checker may ignore such an ahead record only when the
//! publisher transaction is provably aborted.
//!
//! The simplest robust offline source is the stopped cluster's own
//! `pg_xact` CLOG plus `global/pg_control`:
//!
//! - `pg_control.checkPointCopy.nextXid` comes from the shutdown checkpoint
//!   (`state == DB_SHUTDOWNED`), so a publisher fxid is accepted only when it
//!   is below `nextXid` and equals the unique full xid reconstructed from its
//!   32-bit xid in the current/previous epoch (`FullTransactionIdFromAllowableAt`).
//!   A fxid older than that recent-past window has a recycled CLOG slot and
//!   is reported `Unknown` (fail closed).
//! - `pg_xact/<segno:04X>` uses the same SLRU layout as the server:
//!   2 bits per xid, `BLCKSZ * 4` xids per page, 32 pages per segment.
//!   A missing/truncated segment or page yields `Unknown`, never a guessed
//!   status.
//! - CLOG `COMMITTED` is committed; `ABORTED` is explicitly aborted;
//!   `SUB_COMMITTED` is left `Unknown` (offline subtransaction resolution
//!   is not attempted).
//! - CLOG `IN_PROGRESS` is a crash-implicit abort only when the cluster is
//!   cleanly shut down as a primary (`DB_SHUTDOWNED`, not
//!   `DB_SHUTDOWNED_IN_RECOVERY`), the xid is in the recent-past window below
//!   `nextXid`, and no prepared-transaction state file
//!   (`pg_twophase/<epoch:08X><xid:08X>`) exists for the fxid. A prepared
//!   transaction could still commit; a recovery/standby image could contain a
//!   publisher that is in progress upstream; both stay `InProgress`/`Unknown`
//!   and fail closed.
//!
//! WAL commit/abort records are intentionally not the primary evidence:
//! `RM_XACT` records carry the bare 32-bit `xl_xid` (no epoch) and a
//! crash-killed publisher has no abort record at all. CLOG plus the shutdown
//! checkpoint's full `nextXid` validates the epoch-qualified fxid directly
//! and is read-only.

use std::fs::File;
use std::io::{Read, Seek, SeekFrom};

use controldata_utils::{ControlFileData, DB_SHUTDOWNED};
use types_core::xact::{
    TRANSACTION_STATUS_ABORTED, TRANSACTION_STATUS_COMMITTED, TRANSACTION_STATUS_IN_PROGRESS,
    TRANSACTION_STATUS_SUB_COMMITTED,
};
use types_core::{
    FirstNormalFullTransactionId, FullTransactionId, TransactionId, TransactionIdIsNormal, BLCKSZ,
};

const CLOG_BITS_PER_XACT: u32 = 2;
const CLOG_XACTS_PER_BYTE: u32 = 4;
const CLOG_XACTS_PER_PAGE: u32 = BLCKSZ as u32 * CLOG_XACTS_PER_BYTE;
const SLRU_PAGES_PER_SEGMENT: u32 = 32;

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

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct PublisherVerdict {
    pub(crate) status: PublisherStatus,
    pub(crate) reason: String,
}

impl PublisherVerdict {
    fn new(status: PublisherStatus, reason: impl Into<String>) -> Self {
        PublisherVerdict {
            status,
            reason: reason.into(),
        }
    }

    pub(crate) fn is_aborted(&self) -> bool {
        self.status == PublisherStatus::Aborted
    }

    pub(crate) fn describe(&self) -> String {
        format!("{} ({})", self.status.label(), self.reason)
    }
}

enum ClogRead {
    Status(i32),
    Unavailable(String),
}

pub(crate) struct XactStatusOracle {
    datadir: String,
    control_state: i32,
    next_full: u64,
}

impl XactStatusOracle {
    pub(crate) fn new(datadir: &str, cf: &ControlFileData) -> Self {
        XactStatusOracle {
            datadir: datadir.to_string(),
            control_state: cf.state,
            next_full: cf.checkPointCopy.nextXid.value,
        }
    }

    /// Classify the publisher transaction of a 64-bit epoch-qualified fxid
    /// from offline `pg_xact` + shutdown `pg_control` evidence. Anything
    /// missing, truncated, ambiguous, recycled, subcommitted, prepared, or
    /// from a non-clean-primary-shutdown image returns `Unknown` or
    /// `InProgress` so callers keep the conservative refusal.
    pub(crate) fn verdict(&self, fxid: u64) -> PublisherVerdict {
        let xid = fxid as TransactionId;
        if !TransactionIdIsNormal(xid) {
            return PublisherVerdict::new(
                PublisherStatus::Unknown,
                format!("publisher fxid {fxid} does not name a normal transaction id"),
            );
        }
        let next_full = FullTransactionId::from_u64(self.next_full);
        if self.next_full < FirstNormalFullTransactionId.value {
            return PublisherVerdict::new(
                PublisherStatus::Unknown,
                format!(
                    "pg_control checkpoint nextXid {} is unavailable for full-xid validation",
                    self.next_full
                ),
            );
        }
        if fxid >= self.next_full {
            return PublisherVerdict::new(
                PublisherStatus::Unknown,
                format!(
                    "publisher fxid {fxid} is not below pg_control checkpoint nextXid {}",
                    self.next_full
                ),
            );
        }
        let reconstructed = full_xid_from_allowable_at(next_full, xid);
        if reconstructed.to_u64() != fxid {
            return PublisherVerdict::new(
                PublisherStatus::Unknown,
                format!(
                    "publisher fxid {fxid} does not match full xid {} reconstructed from pg_control nextXid {} (clog slot epoch/recycling is ambiguous)",
                    reconstructed.to_u64(),
                    self.next_full
                ),
            );
        }
        match read_clog_status(&self.datadir, xid) {
            ClogRead::Unavailable(why) => PublisherVerdict::new(
                PublisherStatus::Unknown,
                format!("pg_xact status for xid {xid} unavailable: {why}"),
            ),
            ClogRead::Status(TRANSACTION_STATUS_COMMITTED) => PublisherVerdict::new(
                PublisherStatus::Committed,
                format!("pg_xact marks xid {xid} committed"),
            ),
            ClogRead::Status(TRANSACTION_STATUS_ABORTED) => PublisherVerdict::new(
                PublisherStatus::Aborted,
                format!("pg_xact marks xid {xid} aborted"),
            ),
            ClogRead::Status(TRANSACTION_STATUS_SUB_COMMITTED) => PublisherVerdict::new(
                PublisherStatus::Unknown,
                format!(
                    "pg_xact marks xid {xid} subcommitted; offline pg_subtrans parent resolution is not attempted"
                ),
            ),
            ClogRead::Status(TRANSACTION_STATUS_IN_PROGRESS) => {
                if self.control_state != DB_SHUTDOWNED {
                    return PublisherVerdict::new(
                        PublisherStatus::InProgress,
                        format!(
                            "pg_xact marks xid {xid} in progress and pg_control is not a clean primary shutdown (state {}); cannot prove the publisher will never commit",
                            self.control_state
                        ),
                    );
                }
                match prepared_file_state(&self.datadir, fxid) {
                    Err(why) => PublisherVerdict::new(
                        PublisherStatus::Unknown,
                        format!("could not check prepared-transaction state for fxid {fxid}: {why}"),
                    ),
                    Ok(true) => PublisherVerdict::new(
                        PublisherStatus::InProgress,
                        format!(
                            "pg_xact marks xid {xid} in progress and prepared-transaction state file exists for fxid {fxid}"
                        ),
                    ),
                    Ok(false) => PublisherVerdict::new(
                        PublisherStatus::Aborted,
                        format!(
                            "pg_xact marks xid {xid} in progress at clean primary shutdown with no prepared transaction; crash-implicit abort"
                        ),
                    ),
                }
            }
            ClogRead::Status(other) => PublisherVerdict::new(
                PublisherStatus::Unknown,
                format!("pg_xact has unrecognized status {other} for xid {xid}"),
            ),
        }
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

fn clog_file_name(segno: u32) -> String {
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

fn read_clog_status(datadir: &str, xid: TransactionId) -> ClogRead {
    let (segno, rpageno, byte_in_page, shift) = clog_location(xid);
    let path = format!("{datadir}/pg_xact/{}", clog_file_name(segno));
    let mut file = match File::open(&path) {
        Ok(f) => f,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
            return ClogRead::Unavailable(format!("segment file \"{path}\" is missing"));
        }
        Err(e) => {
            return ClogRead::Unavailable(format!("could not open \"{path}\": {e}"));
        }
    };
    let page_off = (rpageno * BLCKSZ) as u64;
    if let Err(e) = file.seek(SeekFrom::Start(page_off)) {
        return ClogRead::Unavailable(format!("could not seek \"{path}\": {e}"));
    }
    let mut page = [0u8; BLCKSZ];
    if let Err(e) = file.read_exact(&mut page) {
        return ClogRead::Unavailable(format!(
            "could not read full SLRU page at offset {page_off} of \"{path}\": {e}"
        ));
    }
    let byte = page[byte_in_page];
    let status = ((byte as u32 >> shift) & 0x3) as i32;
    ClogRead::Status(status)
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
        assert_eq!(clog_file_name(0), "0000");
        assert_eq!(clog_file_name(1), "0001");
        assert_eq!(clog_file_name(0x0FFF), "0FFF");
    }

    #[test]
    fn unavailable_control_next_xid_and_non_normal_fxid_fail_closed() {
        let dir = std::env::temp_dir().join(format!("pg_checksums_xact_{}", std::process::id()));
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
    }

    #[test]
    fn clog_status_and_prepared_state_classification() {
        let dir =
            std::env::temp_dir().join(format!("pg_checksums_xact_status_{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(dir.join("pg_xact")).unwrap();
        let datadir = dir.to_string_lossy().into_owned();
        let mut cf = ControlFileData::ZEROED;
        cf.state = DB_SHUTDOWNED;
        cf.checkPointCopy.nextXid = FullTransactionId::from_epoch_and_xid(0, 20);
        let oracle = XactStatusOracle::new(&datadir, &cf);

        let mut page = vec![0u8; BLCKSZ];
        // xid 10 committed (byte 2, bits 4-5), xid 11 aborted (bits 6-7),
        // xid 12 subcommitted (byte 3, bits 0-1), xid 13 in progress (0).
        page[2] = (1 << 4) | (2 << 6);
        page[3] = 3;
        std::fs::write(dir.join("pg_xact/0000"), &page).unwrap();
        assert_eq!(oracle.verdict(10).status, PublisherStatus::Committed);
        assert_eq!(oracle.verdict(11).status, PublisherStatus::Aborted);
        assert_eq!(oracle.verdict(12).status, PublisherStatus::Unknown);
        // Clean primary shutdown + no prepared file: in-progress is crash-implicit abort.
        assert_eq!(oracle.verdict(13).status, PublisherStatus::Aborted);

        // Preparing xid 13 makes in-progress ambiguous -> fail closed.
        std::fs::create_dir_all(dir.join("pg_twophase")).unwrap();
        std::fs::write(dir.join("pg_twophase/000000000000000D"), b"x").unwrap();
        assert_eq!(oracle.verdict(13).status, PublisherStatus::InProgress);

        // Recovery/standby shutdown cannot prove an in-progress publisher dead.
        cf.state = controldata_utils::DB_SHUTDOWNED_IN_RECOVERY;
        let oracle = XactStatusOracle::new(&datadir, &cf);
        assert_eq!(oracle.verdict(14).status, PublisherStatus::InProgress);

        let _ = std::fs::remove_dir_all(&dir);
    }
}
