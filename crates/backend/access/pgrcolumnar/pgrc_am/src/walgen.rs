//! The generation stamp WAL carries (D3150; user ruling 2026-10-07: an error for now, never a silent empty or stale
//! table).
//!
//! A table's part files, manifests and sections are written outside WAL, so a node that rebuilds a cluster from a base
//! backup and WAL (a streaming standby, a PITR target) has only the files the backup copied. Every publish logs one
//! small record, `XLOG_SMGR_TABLE_DIR_GEN` (storage_xlog): the generation it published, its publisher, and the
//! generation it chained on with that one's publisher. Redo writes the record into the table directory as
//! [`WALGEN_FILE_NAME`] (creating the directory when the backup had none), replacing the previous stamp: publishes of a
//! table are serialized, so the newer record's base supersedes every older entry. At load the catalog judges the stamp
//! against the files: an entry whose publisher committed and whose generation is above the directory's effective one
//! names a generation this node replayed and has no files for.
//!
//! Legacy policy: a directory whose manifests predate D3150 (no generation carries [`MANIFEST_RESERVED_WALGEN`]) may
//! have no `WALGEN` file and still loads; once a logged publish writes the stamp, the manifest bit requires the file
//! and a removed or corrupt `WALGEN` fails the load.

use std::collections::BTreeMap;

pub use pgrc_format::wal::{WalGen, WALGEN_FILE_NAME, WALGEN_TMP_FILE_NAME};

// D3150 recovery-only memory of the `TABLE_DIR_GEN` stamps redo replayed in this startup, keyed by table directory.
// End-of-recovery cleanup uses it to restore `WALGEN` to the effective committed generation after an aborted
// publisher (whose stamp redo wrote) is reclaimed; cleared at recovery startup and after cleanup.
pgsync::process_global! {
    static RECOVERY_STAMPS: pgsync::Mutex<BTreeMap<String, Vec<WalGen>>> =
        pgsync::Mutex::new(BTreeMap::new());
}

pub fn clear_recovery_stamps() {
    pgsync::lock(&RECOVERY_STAMPS).clear();
}

pub fn note_recovery_stamp(dir: &str, stamp: WalGen) {
    let mut stamps = pgsync::lock(&RECOVERY_STAMPS);
    let entries = stamps.entry(dir.to_string()).or_default();
    if !entries.contains(&stamp) {
        entries.push(stamp);
    }
}

/// The replayed stamp for the committed effective generation `(gen, publisher, base_gen)`, if redo saw exactly one
/// matching record. A conflicting duplicate returns `None` (cleanup leaves the live stamp unchanged).
pub fn recovery_stamp_for(dir: &str, gen: u64, publisher: u64, base_gen: u64) -> Option<WalGen> {
    let stamps = pgsync::lock(&RECOVERY_STAMPS);
    let entries = stamps.get(dir)?;
    let mut found: Option<WalGen> = None;
    for &stamp in entries {
        if stamp.gen != gen || stamp.publisher_fxid != publisher || stamp.base_gen != base_gen {
            continue;
        }
        if stamp.base_gen != 0 && stamp.base_publisher_fxid == 0 {
            continue;
        }
        if found.is_some_and(|prev| prev != stamp) {
            return None;
        }
        found = Some(stamp);
    }
    found
}

/// The record's info byte under RM_SMGR_ID (storage_xlog's `XLOG_SMGR_TABLE_DIR_GEN`; pgrust-only, beside 0x70
/// CREATE_TABLE_DIR). The publisher (pgrc_am) and redo (storage_xlog) both read it from here.
pub const SMGR_INFO: u8 = 0x80;

/// The generation an entry list says this directory lacks: the highest `gen` among entries whose publisher
/// `committed`, when it is above `effective` (the directory's newest committed generation, 0 = none).
pub fn missing_generation(
    entries: &[(u64, u64)],
    effective: u64,
    committed: &dyn Fn(u64) -> bool,
) -> Option<u64> {
    entries
        .iter()
        .filter(|(g, x)| *g > effective && committed(*x))
        .map(|(g, _)| *g)
        .max()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn stamp_round_trips_through_payload_and_file() {
        let w = WalGen {
            gen: 7,
            publisher_fxid: 900,
            base_gen: 6,
            base_publisher_fxid: 850,
        };
        assert_eq!(WalGen::from_payload(&w.payload()), Some(w));
        assert_eq!(
            WalGen::decode_entries(w.encode().as_bytes()),
            Some(vec![(6, 850), (7, 900)])
        );
        let first = WalGen {
            gen: 1,
            publisher_fxid: 740,
            base_gen: 0,
            base_publisher_fxid: 0,
        };
        assert_eq!(
            WalGen::decode_entries(first.encode().as_bytes()),
            Some(vec![(1, 740)])
        );
        assert_eq!(WalGen::decode_entries(b"garbage\n1 2\n"), None);
        assert_eq!(WalGen::from_payload(&[0u8; 31]), None);
    }

    #[test]
    fn stamp_entries_are_structurally_checked() {
        assert_eq!(WalGen::check_entries(&[(1, 740)]), Ok(()));
        assert_eq!(WalGen::check_entries(&[(6, 850), (7, 900)]), Ok(()));
        assert!(WalGen::check_entries(&[]).is_err());
        assert!(WalGen::check_entries(&[(0, 740)]).is_err());
        assert!(WalGen::check_entries(&[(1, 0)]).is_err());
        assert!(WalGen::check_entries(&[(7, 850), (7, 900)]).is_err());
        assert!(WalGen::check_entries(&[(8, 850), (7, 900)]).is_err());
        assert!(WalGen::check_entries(&[(1, 2), (2, 3), (3, 4)]).is_err());
    }

    #[test]
    fn a_committed_generation_above_the_files_is_missing() {
        let committed = |x: u64| x != 900; // 900 aborted
                                           // the base committed and is here, the newer publisher aborted: nothing missing
        assert_eq!(
            missing_generation(&[(6, 850), (7, 900)], 6, &committed),
            None
        );
        // the backup stopped at generation 5: the committed base 6 is missing
        assert_eq!(
            missing_generation(&[(6, 850), (7, 900)], 5, &committed),
            Some(6)
        );
        // no directory at all (effective 0), first generation committed
        assert_eq!(missing_generation(&[(1, 740)], 0, &committed), Some(1));
        // every generation present (a crash-recovered primary)
        assert_eq!(
            missing_generation(&[(1, 740), (2, 741)], 2, &|_| true),
            None
        );
    }
}
