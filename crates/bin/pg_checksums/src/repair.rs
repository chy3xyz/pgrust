//! Offline WALGEN repair planner/writer for `pg_checksums --repair-walgen`.
//!
//! This mode reconstructs a missing/corrupt/stale `WALGEN` stamp only when the
//! expected `(gen, publisher, base, base publisher)` chain is provable from
//! the table directory's valid `CURRENT`/manifest chain and/or matching WAL
//! `XLOG_SMGR_TABLE_DIR_GEN` records. It is deliberately strict:
//!
//! - the cluster control file must be shut down (checked by `main`);
//! - `CURRENT`, every manifest, part, sidecar and extension must pass the
//!   existing read-only `pg_checksums --check` validation first;
//! - a legacy unstamped directory (no manifest carries
//!   `MANIFEST_RESERVED_WALGEN`) with no `WALGEN`/WAL generation records is
//!   left untouched;
//! - the effective manifest must be stamped and its `publisher_fxid` /
//!   `prev_gen` must agree with the reconstructed stamp;
//! - if WAL generation records are supplied for the locator, the newest WAL
//!   generation must equal the live effective generation and all observed
//!   records/base links must agree; records ahead of the effective generation
//!   whose `publisher_fxid` is provably aborted from offline `pg_xact` +
//!   shutdown `pg_control` evidence are ignored and counted (committed,
//!   prepared, in-progress, unknown, or ambiguous ahead records still refuse);
//! - a non-zero base generation needs a base publisher from a held base
//!   manifest and/or WAL records, and every available source must agree;
//! - the complete candidate `WALGEN` image is validated through the same
//!   `walgen::bind_table` rules (`check_candidate_stamp`) before any write;
//! - all tables are planned before any write, so an ambiguous/missing
//!   generation aborts the run without changing anything.
//!
//! Writing uses `WALGEN.tmp` (create_new) -> write -> fsync file -> rename to
//! `WALGEN` -> fsync table directory, the same durable-replace shape as the
//! publisher/redo. Failure before the rename preserves the old `WALGEN`
//! untouched and removes the tmp file (or reports it if cleanup fails); a
//! pre-existing `WALGEN.tmp` leftover is refused before any write. A failure
//! after the rename (directory fsync) is reported loud and a rerun is an
//! idempotent no-op once the replaced stamp validates.

use std::collections::BTreeSet;
use std::fs::{self, OpenOptions};
use std::io::Write;

use pgrc_format::manifest::MANIFEST_RESERVED_WALGEN;
use pgrc_format::wal::{WalGen, WALGEN_FILE_NAME, WALGEN_TMP_FILE_NAME};

use controldata_utils::ControlFileData;

use crate::binding::{self, TableBinding};
use crate::columnar;
use crate::wal::{self, WalGenRecord};
use crate::walgen;
use crate::xact::XactStatusOracle;

#[derive(Debug)]
pub(crate) enum RepairError {
    /// Planning/validation refused before any file was written.
    Refused(String),
    /// A planned stamp write failed; earlier tables may already be repaired.
    WriteFailed { message: String, repaired: i64 },
}

impl RepairError {
    pub(crate) fn message(&self) -> &str {
        match self {
            RepairError::Refused(m) | RepairError::WriteFailed { message: m, .. } => m,
        }
    }
}

#[derive(Debug, Default)]
pub(crate) struct RepairSummary {
    pub(crate) repaired: i64,
    pub(crate) already_valid: i64,
    pub(crate) legacy_skipped: i64,
    pub(crate) aborted_ignored: i64,
    pub(crate) skipped_zero_segments: i64,
    pub(crate) repaired_dirs: Vec<String>,
    pub(crate) notes: Vec<String>,
}

enum TablePlan {
    Legacy,
    AlreadyValid,
    Repair {
        dir: String,
        bytes: Vec<u8>,
        details: String,
    },
}

fn io_text(e: &std::io::Error) -> String {
    let s = e.to_string();
    if let Some(idx) = s.rfind(" (os error ") {
        if s.ends_with(')') {
            return s[..idx].to_string();
        }
    }
    s
}

fn collect_table_dirs(dir: &str, depth: usize, out: &mut Vec<(String, u64)>) -> Result<(), String> {
    if depth > 16 {
        return Ok(());
    }
    let rd = fs::read_dir(dir)
        .map_err(|e| format!("could not open directory \"{dir}\": {}", io_text(&e)))?;
    let mut names: Vec<String> = Vec::new();
    for ent in rd {
        let ent =
            ent.map_err(|e| format!("could not read directory \"{dir}\": {}", io_text(&e)))?;
        names.push(ent.file_name().to_string_lossy().into_owned());
    }
    names.sort();
    for name in names {
        if name == "." || name == ".." || name == ".DS_Store" || name.starts_with("pgsql_tmp") {
            continue;
        }
        let path = format!("{dir}/{name}");
        let meta = match fs::metadata(&path) {
            Ok(m) => m,
            Err(_) => continue,
        };
        if !meta.is_dir() {
            continue;
        }
        if let Some((temp, relnumber)) = crate::parse_pgrcolumnar_table_dir(&name) {
            if temp.is_none() {
                out.push((path, relnumber));
            }
            continue;
        }
        collect_table_dirs(&path, depth + 1, out)?;
    }
    Ok(())
}

/// Validate a table directory's non-WALGEN files and bind manifests/parts.
/// Returns the live WALGEN bytes when present (even if corrupt; it is the
/// file being repaired).
fn load_table(
    dir: &str,
    relfilenumber: u64,
) -> Result<(TableBinding, Option<Vec<u8>>), Vec<String>> {
    let entries = match fs::read_dir(dir) {
        Ok(d) => d,
        Err(e) => {
            return Err(vec![format!(
                "could not open table directory \"{dir}\": {}",
                io_text(&e)
            )])
        }
    };
    let mut files: Vec<String> = Vec::new();
    for ent in entries {
        let ent = match ent {
            Ok(e) => e,
            Err(e) => {
                return Err(vec![format!(
                    "could not read table directory \"{dir}\": {}",
                    io_text(&e)
                )])
            }
        };
        let name = ent.file_name().to_string_lossy().into_owned();
        if name == "." || name == ".." || name == ".DS_Store" {
            continue;
        }
        let path = format!("{dir}/{name}");
        match fs::symlink_metadata(&path) {
            Ok(m) if m.file_type().is_file() => files.push(name),
            _ => {}
        }
    }
    files.sort();
    let mut state = columnar::DirState::new();
    let mut walgen_bytes: Option<Vec<u8>> = None;
    let mut errors: Vec<String> = Vec::new();
    for name in files {
        let path = format!("{dir}/{name}");
        let bytes = match fs::read(&path) {
            Ok(b) => b,
            Err(e) => {
                errors.push(format!("could not read file \"{path}\": {}", io_text(&e)));
                continue;
            }
        };
        state.record_file(&name, &bytes);
        if name == WALGEN_FILE_NAME {
            // The stamp itself is validated by the repair planner/candidate
            // check; corrupt/missing WALGEN is what this mode repairs.
            walgen_bytes = Some(bytes);
            continue;
        }
        if name == WALGEN_TMP_FILE_NAME {
            errors.push(format!(
                "stale WALGEN.tmp present in table directory \"{dir}\"; remove it after confirming no writer or interrupted repair is responsible"
            ));
            continue;
        }
        if let Err(msg) = columnar::validate_file(&mut state, dir, &name, &bytes) {
            errors.push(format!(
                "columnar file \"{path}\" failed integrity check: {msg}"
            ));
        }
    }
    if !errors.is_empty() {
        return Err(errors);
    }
    match binding::validate_table_binding(&state, dir, relfilenumber) {
        Ok(table) => Ok((table, walgen_bytes)),
        Err(errs) => Err(errs
            .into_iter()
            .map(|e| format!("columnar table directory \"{dir}\" failed manifest binding: {e}"))
            .collect()),
    }
}

fn resolve_publisher(values: &BTreeSet<u64>, what: &str) -> Result<u64, String> {
    if values.is_empty() {
        return Err(format!(
            "missing {what}: no held manifest or matching WAL record"
        ));
    }
    if values.len() > 1 {
        let list = values
            .iter()
            .map(u64::to_string)
            .collect::<Vec<_>>()
            .join(", ");
        return Err(format!("ambiguous {what}: conflicting values [{list}]"));
    }
    match values.iter().next() {
        Some(&v) => Ok(v),
        None => Err(format!(
            "missing {what}: no held manifest or matching WAL record"
        )),
    }
}

fn plan_table(
    table: &TableBinding,
    current: Option<&[u8]>,
    all_records: &[WalGenRecord],
    oracle: &XactStatusOracle,
) -> Result<(TablePlan, i64, Vec<String>), String> {
    let locator = format!("{}/{}/{}", table.spc, table.db, table.relfilenumber);
    let records = walgen::records_for_table(all_records, table);
    let effective = table.current.gen;
    let Some((effective_manifest, _)) = table.manifests.get(&effective) else {
        return Err(format!(
            "no valid CURRENT manifest-{effective}.pgrcm for locator {locator}"
        ));
    };
    let stamped = table
        .manifests
        .values()
        .any(|(m, _)| m.header.reserved & MANIFEST_RESERVED_WALGEN != 0);
    let (records, ignored_aborted) = walgen::partition_aborted_ahead(&records, effective, oracle);
    let mut notes = Vec::new();
    if !ignored_aborted.is_empty() {
        notes.push(walgen::ignored_aborted_note(
            &table.dir_path,
            &locator,
            effective,
            &ignored_aborted,
            oracle,
        ));
    }
    if !stamped {
        if current.is_none() && records.is_empty() && ignored_aborted.is_empty() {
            return Ok((TablePlan::Legacy, 0, notes));
        }
        return Err(format!(
            "legacy unstamped directory for locator {locator} has WALGEN or WAL generation records; refusing automatic repair"
        ));
    }
    if effective_manifest.header.reserved & MANIFEST_RESERVED_WALGEN == 0 {
        return Err(format!(
            "effective manifest-{effective}.pgrcm for locator {locator} does not carry MANIFEST_RESERVED_WALGEN"
        ));
    }

    // If WAL covers this locator at all, it must cover the newest publish:
    // ahead means files are missing; behind means WAL is incomplete.
    if let Some(latest_rec) = records.iter().copied().max_by_key(|r| r.stamp.gen) {
        let latest = latest_rec.stamp.gen;
        if latest > effective {
            let verdict = oracle.verdict(latest_rec.stamp.publisher_fxid);
            return Err(format!(
                "missing_generation: WAL generation record gen {latest} for locator {locator} is ahead of live effective generation {effective}; its published files are missing (publisher fxid {} status {})",
                latest_rec.stamp.publisher_fxid,
                verdict.describe()
            ));
        }
        if latest < effective {
            return Err(format!(
                "WAL generation records for locator {locator} end at gen {latest}, behind live effective generation {effective}"
            ));
        }
    }

    let expected_gen = effective_manifest.header.gen;
    if expected_gen != effective {
        return Err(format!(
            "effective manifest-{effective}.pgrcm header gen is {expected_gen}"
        ));
    }
    let publisher = effective_manifest.header.publisher_fxid;
    if publisher == 0 {
        return Err(format!(
            "effective manifest-{effective}.pgrcm has publisher 0"
        ));
    }
    let base_gen = effective_manifest.header.prev_gen;
    if base_gen != 0 && base_gen >= effective {
        return Err(format!(
            "effective manifest-{effective}.pgrcm prev_gen {base_gen} is not below {effective}"
        ));
    }

    let mut base_publishers: BTreeSet<u64> = BTreeSet::new();
    for rec in records.iter().filter(|r| r.stamp.gen == effective) {
        let s = rec.stamp;
        if s.publisher_fxid != publisher {
            return Err(format!(
                "WAL generation record gen {effective} publisher {} disagrees with effective manifest publisher {publisher}",
                s.publisher_fxid
            ));
        }
        if s.base_gen != base_gen {
            return Err(format!(
                "WAL generation record gen {effective} base generation {} disagrees with manifest prev_gen {base_gen}",
                s.base_gen
            ));
        }
        if base_gen == 0 {
            if s.base_publisher_fxid != 0 {
                return Err(format!(
                    "WAL generation record gen {effective} has non-zero base publisher {} for base generation 0",
                    s.base_publisher_fxid
                ));
            }
        } else {
            if s.base_publisher_fxid == 0 {
                return Err(format!(
                    "WAL generation record gen {effective} has base publisher 0 for base generation {base_gen}"
                ));
            }
            base_publishers.insert(s.base_publisher_fxid);
        }
    }

    let ignored_count = ignored_aborted.len() as i64;
    let base_publisher = if base_gen == 0 {
        0
    } else {
        if let Some((base_m, _)) = table.manifests.get(&base_gen) {
            if base_m.header.gen != base_gen {
                return Err(format!(
                    "base manifest-{base_gen}.pgrcm header generation is {}",
                    base_m.header.gen
                ));
            }
            if base_m.header.publisher_fxid == 0 {
                return Err(format!("base manifest-{base_gen}.pgrcm has publisher 0"));
            }
            base_publishers.insert(base_m.header.publisher_fxid);
        }
        for rec in records.iter().filter(|r| r.stamp.gen == base_gen) {
            if rec.stamp.publisher_fxid == 0 {
                return Err(format!(
                    "WAL generation record gen {base_gen} has publisher 0"
                ));
            }
            base_publishers.insert(rec.stamp.publisher_fxid);
        }
        resolve_publisher(&base_publishers, "base generation publisher")?
    };

    let stamp = WalGen {
        gen: effective,
        publisher_fxid: publisher,
        base_gen,
        base_publisher_fxid: base_publisher,
    };
    if let Err(why) = WalGen::check_entries(&if base_gen == 0 {
        vec![(effective, publisher)]
    } else {
        vec![(base_gen, base_publisher), (effective, publisher)]
    }) {
        return Err(format!(
            "reconstructed stamp is structurally invalid: {why}"
        ));
    }
    let bytes = stamp.encode().into_bytes();
    if let Err(issues) = walgen::check_candidate_stamp(table, &records, &bytes, oracle) {
        return Err(format!(
            "reconstructed WALGEN for locator {locator} failed binding validation: {}",
            issues.join("; ")
        ));
    }
    if current == Some(bytes.as_slice()) {
        return Ok((TablePlan::AlreadyValid, ignored_count, notes));
    }
    let details = if base_gen == 0 {
        format!(
            "gen {effective} publisher {publisher} base 0 ({} WAL records)",
            records.len()
        )
    } else {
        format!(
            "gen {effective} publisher {publisher} base {base_gen} publisher {base_publisher} ({} WAL records)",
            records.len()
        )
    };
    Ok((
        TablePlan::Repair {
            dir: table.dir_path.clone(),
            bytes,
            details,
        },
        ignored_count,
        notes,
    ))
}

fn cleanup_tmp(tmp: &str, mut message: String) -> String {
    match fs::remove_file(tmp) {
        Ok(()) => message,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => message,
        Err(e) => {
            message.push_str(&format!(
                "; additionally could not remove stale temporary file \"{tmp}\": {}",
                io_text(&e)
            ));
            message
        }
    }
}

fn write_stamp(dir: &str, bytes: &[u8]) -> Result<(), String> {
    let tmp = format!("{dir}/{WALGEN_TMP_FILE_NAME}");
    let target = format!("{dir}/{WALGEN_FILE_NAME}");
    // create_new refuses to overwrite a pre-existing tmp leftover or follow
    // an unexpected symlink; planning already rejects stale tmp files.
    let mut f = OpenOptions::new()
        .write(true)
        .create_new(true)
        .open(&tmp)
        .map_err(|e| format!("could not create \"{tmp}\": {}", io_text(&e)))?;
    if let Err(e) = f.write_all(bytes).and_then(|()| f.sync_all()) {
        drop(f);
        let msg = format!("could not write/sync \"{tmp}\": {}", io_text(&e));
        return Err(cleanup_tmp(&tmp, msg));
    }
    drop(f);
    if let Err(e) = fs::rename(&tmp, &target) {
        let msg = format!(
            "could not rename \"{tmp}\" -> \"{target}\": {}",
            io_text(&e)
        );
        return Err(cleanup_tmp(&tmp, msg));
    }
    let df = fs::File::open(dir).map_err(|e| {
        format!(
            "replaced \"{target}\" but could not open table directory \"{dir}\" for fsync: {}",
            io_text(&e)
        )
    })?;
    df.sync_all().map_err(|e| {
        format!(
            "replaced \"{target}\" but could not fsync table directory \"{dir}\": {}",
            io_text(&e)
        )
    })
}

/// Plan all table repairs before writing any stamp. Refuses (returns `Err`
/// with all collected diagnostics) without changing files when validation or
/// proof fails for any table.
pub(crate) fn repair_walgen(
    datadir: &str,
    wal_dirs: &[String],
    cf: &ControlFileData,
) -> Result<RepairSummary, RepairError> {
    let scan = wal::scan_wal_dirs(wal_dirs).map_err(RepairError::Refused)?;
    let oracle = XactStatusOracle::with_wal(datadir, cf, &scan.xact, &scan.publisher_lsns);
    if !scan.malformed_generations.is_empty() {
        return Err(RepairError::Refused(format!(
            "provided WAL has malformed TABLE_DIR_GEN record(s): {}",
            scan.malformed_generations.join("; ")
        )));
    }
    if !scan.malformed_xacts.is_empty() {
        return Err(RepairError::Refused(format!(
            "provided WAL has malformed RM_XACT transaction record(s): {}",
            scan.malformed_xacts.join("; ")
        )));
    }
    let mut table_dirs: Vec<(String, u64)> = Vec::new();
    for sub in ["global", "base", "pg_tblspc"] {
        let path = format!("{datadir}/{sub}");
        if fs::metadata(&path).is_ok() {
            collect_table_dirs(&path, 0, &mut table_dirs).map_err(RepairError::Refused)?;
        }
    }
    table_dirs.sort();
    table_dirs.dedup();

    let mut summary = RepairSummary {
        skipped_zero_segments: scan.skipped_zero_segments.len() as i64,
        ..Default::default()
    };
    for segment in &scan.skipped_zero_segments {
        summary.notes.push(format!(
            "skipped all-zero WAL segment {segment}: future/uninitialized segment with no WAL records"
        ));
    }
    let mut plans: Vec<TablePlan> = Vec::new();
    let mut errors: Vec<String> = Vec::new();
    for (dir, relfilenumber) in table_dirs {
        let (table, current) = match load_table(&dir, relfilenumber) {
            Ok(v) => v,
            Err(errs) => {
                for e in errs {
                    errors.push(e);
                }
                continue;
            }
        };
        match plan_table(&table, current.as_deref(), &scan.generations, &oracle) {
            Ok((plan, ignored, notes)) => {
                summary.aborted_ignored += ignored;
                summary.notes.extend(notes);
                plans.push(plan);
            }
            Err(why) => errors.push(format!("table \"{dir}\": {why}")),
        }
    }
    if !errors.is_empty() {
        return Err(RepairError::Refused(errors.join("\n")));
    }

    for plan in plans {
        match plan {
            TablePlan::Legacy => summary.legacy_skipped += 1,
            TablePlan::AlreadyValid => summary.already_valid += 1,
            TablePlan::Repair {
                dir,
                bytes,
                details,
            } => {
                if let Err(e) = write_stamp(&dir, &bytes) {
                    return Err(RepairError::WriteFailed {
                        message: format!("could not repair WALGEN in \"{dir}\": {e}"),
                        repaired: summary.repaired,
                    });
                }
                summary.repaired += 1;
                summary.repaired_dirs.push(format!("{dir}: {details}"));
            }
        }
    }
    Ok(summary)
}
