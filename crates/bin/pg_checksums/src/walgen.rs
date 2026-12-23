//! Live `WALGEN` generation-stamp binding for `pg_checksums --check`.
//!
//! When `--wal-dir` is supplied together with a PGDATA that holds valid
//! pgrcolumnar table directories, each decoded `XLOG_SMGR_TABLE_DIR_GEN`
//! (`RM_SMGR_ID`, masked info `0x80`) record is bound to the live table
//! directory for its relation locator and to the directory's `WALGEN` stamp
//! and CURRENT/manifest generation chain:
//!
//! - `WALGEN` is decoded and structurally validated; each entry's
//!   `(generation, publisher)` must agree with the matching manifest present
//!   (or the manifest is an older reclaimed generation).
//! - a stamped directory (a manifest carries `MANIFEST_RESERVED_WALGEN`)
//!   must have `WALGEN`; a legacy unstamped directory with neither `WALGEN`
//!   nor WAL generation records stays legal (the pre-D3150 policy).
//! - the stamp's newest entry must equal the effective (CURRENT) generation;
//!   a stamp naming a generation above it is a `missing_generation` error and
//!   a stamp below it is stale; its base generation must equal the effective
//!   manifest's `prev_gen` and base publisher must match the held base
//!   manifest when present.
//! - WAL generation records for one locator must form a consistent base
//!   chain: after selecting the canonical chain from the newest WAL generation
//!   down via `(base_gen, base_publisher_fxid)` (anchored by the live
//!   effective manifest when newest is live), off-chain records from
//!   abandoned/aborted publishes are ignored; a base publisher disagreeing
//!   with the base record/manifest, or a referenced base generation missing
//!   inside the observed WAL range are errors (`missing_generation`), while a
//!   base older than the oldest provided WAL segment is allowed (old WAL
//!   segments may be recycled/reclaimed).
//! - the newest WAL generation must equal the live effective generation
//!   (WAL ahead means published files are missing; WAL behind means the
//!   supplied WAL does not cover the newest publish), agree with the
//!   effective manifest's publisher/`prev_gen` and `MANIFEST_RESERVED_WALGEN`
//!   bit, and the live `WALGEN` entries must equal the newest record's
//!   `WalGen` chain exactly.
//! - WAL generation records ahead of the effective generation whose
//!   `publisher_fxid` is provably aborted from offline `pg_xact`/shutdown
//!   `pg_control` evidence (see [`crate::xact`]) are ignored and counted;
//!   committed, prepared, in-progress, unknown, or ambiguous publishers still
//!   fail `missing_generation`. Malformed/conflicting records are rejected by
//!   the WAL scanner before this binding runs, and the live `WALGEN` stamp is
//!   still validated unchanged against CURRENT.
//!
//! Records for locators with no live pgrcolumnar table directory are ignored
//! (dropped tables can leave older records in retained WAL segments). All
//! reads are read-only.

use std::collections::BTreeMap;

use pgrc_format::manifest::MANIFEST_RESERVED_WALGEN;
use pgrc_format::wal::{WalGen, WALGEN_FILE_NAME};

use crate::binding::TableBinding;
use crate::wal::WalGenRecord;
use crate::xact::XactStatusOracle;

#[derive(Default)]
pub(crate) struct WalGenOutcome {
    /// Decoded WAL generation records validated against a live table chain.
    pub(crate) bound: i64,
    /// Ahead-of-effective WAL generation records ignored because their
    /// publisher transaction is provably aborted from offline evidence.
    pub(crate) aborted_ignored: i64,
    /// Missing-stamp / missing-generation diagnostics.
    pub(crate) missing: i64,
    /// All generation binding errors (including `missing` ones).
    pub(crate) bad: i64,
    pub(crate) errors: Vec<String>,
    pub(crate) notes: Vec<String>,
}

struct Issue {
    missing: bool,
    message: String,
}

fn err(msg: String) -> Issue {
    Issue {
        missing: false,
        message: msg,
    }
}

fn missing_err(msg: String) -> Issue {
    Issue {
        missing: true,
        message: msg,
    }
}

fn entries_of(stamp: &WalGen) -> Vec<(u64, u64)> {
    if stamp.base_gen == 0 {
        vec![(stamp.gen, stamp.publisher_fxid)]
    } else {
        vec![
            (stamp.base_gen, stamp.base_publisher_fxid),
            (stamp.gen, stamp.publisher_fxid),
        ]
    }
}

fn entries_text(entries: &[(u64, u64)]) -> String {
    entries
        .iter()
        .map(|(g, x)| format!("({g}, {x})"))
        .collect::<Vec<_>>()
        .join(",")
}

fn read_stamp(table: &TableBinding) -> Result<Option<Vec<u8>>, String> {
    if !table.files.contains_key(WALGEN_FILE_NAME) {
        return Ok(None);
    }
    let path = format!("{}/{WALGEN_FILE_NAME}", table.dir_path);
    let bytes = std::fs::read(&path)
        .map_err(|e| format!("could not read live WALGEN stamp \"{path}\": {e}"))?;
    if let Some(fp) = table.files.get(WALGEN_FILE_NAME) {
        if bytes.len() as u64 != fp.len {
            return Err(format!(
                "live WALGEN stamp \"{path}\" changed while scanning (expected {} bytes, read {})",
                fp.len,
                bytes.len()
            ));
        }
    }
    Ok(Some(bytes))
}

fn bind_table(
    table: &TableBinding,
    records: &[&WalGenRecord],
    oracle: &XactStatusOracle,
) -> (Vec<Issue>, Vec<String>, usize, usize) {
    bind_table_with_stamp(table, records, None, oracle)
}

/// Split records into active records and ahead-of-effective records whose
/// publisher is provably aborted from offline evidence. Only provably aborted
/// records at a generation above `effective` are returned as ignorable; every
/// other record stays active (committed/in-progress/unknown ahead records must
/// keep failing) and malformed/conflicting records were already rejected by
/// the WAL scanner.
pub(crate) fn partition_aborted_ahead<'a>(
    records: &[&'a WalGenRecord],
    effective: u64,
    oracle: &XactStatusOracle,
) -> (Vec<&'a WalGenRecord>, Vec<&'a WalGenRecord>) {
    let mut active = Vec::with_capacity(records.len());
    let mut ignored = Vec::new();
    for rec in records {
        if rec.stamp.gen > effective && oracle.verdict(rec.stamp.publisher_fxid).is_aborted() {
            ignored.push(*rec);
        } else {
            active.push(*rec);
        }
    }
    (active, ignored)
}

/// Build the verbose diagnostic explanation for ignored aborted ahead WAL
/// generation records.
pub(crate) fn ignored_aborted_note(
    table_dir: &str,
    locator: &str,
    effective: u64,
    ignored: &[&WalGenRecord],
    oracle: &XactStatusOracle,
) -> String {
    let list = ignored
        .iter()
        .map(|rec| {
            format!(
                "gen {} publisher fxid {} (LSN {}, timeline {}; status {})",
                rec.stamp.gen,
                rec.stamp.publisher_fxid,
                rec.lsn_text(),
                rec.timeline,
                oracle.verdict(rec.stamp.publisher_fxid).describe()
            )
        })
        .collect::<Vec<_>>()
        .join(", ");
    format!(
        "table \"{table_dir}\" (locator {locator}) ignored {} TABLE_DIR_GEN WAL record(s) from provably aborted publisher(s) ahead of effective generation {effective}: {list}",
        ignored.len()
    )
}

fn publisher_status_text(oracle: Option<&XactStatusOracle>, fxid: u64) -> String {
    match oracle {
        Some(oracle) => format!(
            "publisher fxid {fxid} status {}",
            oracle.verdict(fxid).describe()
        ),
        None => format!("publisher fxid {fxid} status unavailable"),
    }
}

/// Validate a candidate on-disk `WALGEN` image against the same binding rules
/// as [`bind_wal_generations`] without reading or writing the live file.
pub(crate) fn check_candidate_stamp(
    table: &TableBinding,
    records: &[&WalGenRecord],
    bytes: &[u8],
    oracle: &XactStatusOracle,
) -> Result<(), Vec<String>> {
    let (issues, _, _, _) = bind_table_with_stamp(table, records, Some(bytes), oracle);
    if issues.is_empty() {
        Ok(())
    } else {
        Err(issues.into_iter().map(|i| i.message).collect())
    }
}

/// WAL generation records for one live table directory's locator.
pub(crate) fn records_for_table<'a>(
    records: &'a [WalGenRecord],
    table: &TableBinding,
) -> Vec<&'a WalGenRecord> {
    records
        .iter()
        .filter(|r| {
            r.dir.spc == table.spc
                && r.dir.db == table.db
                && u64::from(r.dir.relnumber) == table.relfilenumber
        })
        .collect()
}

fn bind_table_with_stamp(
    table: &TableBinding,
    records: &[&WalGenRecord],
    stamp_override: Option<&[u8]>,
    oracle: &XactStatusOracle,
) -> (Vec<Issue>, Vec<String>, usize, usize) {
    let mut issues: Vec<Issue> = Vec::new();
    let mut notes: Vec<String> = Vec::new();
    let locator = format!("{}/{}/{}", table.spc, table.db, table.relfilenumber);
    let effective = table.current.gen;
    let Some((effective_manifest, _)) = table.manifests.get(&effective) else {
        issues.push(err(format!(
            "table \"{}\" has no CURRENT manifest-{effective}.pgrcm for WAL generation binding",
            table.dir_path
        )));
        return (issues, notes, 0, 0);
    };
    let stamped = table
        .manifests
        .values()
        .any(|(m, _)| m.header.reserved & MANIFEST_RESERVED_WALGEN != 0);
    let has_records = !records.is_empty();
    let (active_records, ignored_aborted) = partition_aborted_ahead(records, effective, oracle);
    let has_active_records = !active_records.is_empty();

    // Live WALGEN stamp: shape and manifest agreement. In repair/candidate
    // mode the supplied bytes stand in for the live stamp file.
    let mut stamp_entries: Option<Vec<(u64, u64)>> = None;
    let stamp_bytes = match stamp_override {
        Some(bytes) => Ok(Some(bytes.to_vec())),
        None => read_stamp(table),
    };
    match stamp_bytes {
        Err(why) => issues.push(err(format!("table \"{}\": {why}", table.dir_path))),
        Ok(None) => {
            if stamped {
                issues.push(missing_err(format!(
                    "missing_generation: table \"{}\" (locator {locator}) has no WALGEN stamp for its stamped effective generation {effective} (manifest-{effective}.pgrcm carries MANIFEST_RESERVED_WALGEN)",
                    table.dir_path
                )));
            } else if has_records {
                issues.push(missing_err(format!(
                    "missing_generation: table \"{}\" (locator {locator}) has TABLE_DIR_GEN WAL records but no WALGEN stamp file",
                    table.dir_path
                )));
            } else {
                notes.push(format!(
                    "table \"{}\" (locator {locator}) is legacy unstamped with no WALGEN stamp or WAL generation records; allowed",
                    table.dir_path
                ));
            }
        }
        Ok(Some(bytes)) => {
            let path = format!("{}/{WALGEN_FILE_NAME}", table.dir_path);
            match WalGen::decode_entries(&bytes) {
                None => issues.push(err(format!(
                    "table \"{}\": WALGEN stamp \"{path}\" is corrupt or truncated (cannot decode generation entries)",
                    table.dir_path
                ))),
                Some(entries) => match WalGen::check_entries(&entries) {
                    Err(why) => issues.push(err(format!(
                        "table \"{}\": WALGEN stamp \"{path}\" is corrupt: {why} (entries {})",
                        table.dir_path,
                        entries_text(&entries)
                    ))),
                    Ok(()) => {
                        for &(g, publisher) in &entries {
                            if let Some((m, _)) = table.manifests.get(&g) {
                                if m.header.gen != g
                                    || m.header.publisher_fxid != publisher
                                {
                                    issues.push(err(format!(
                                        "table \"{}\": WALGEN entry generation {g} publisher {publisher} disagrees with manifest-{g}.pgrcm publisher {} (generation {})",
                                        table.dir_path, m.header.publisher_fxid, m.header.gen
                                    )));
                                }
                            }
                        }
                        let newest_gen = entries.last().map_or(0, |&(g, _)| g);
                        if newest_gen > effective {
                            issues.push(missing_err(format!(
                                "missing_generation: table \"{}\" WALGEN stamp names generation {newest_gen} above effective generation {effective}; its published files are missing",
                                table.dir_path
                            )));
                        } else if newest_gen < effective {
                            if stamped || has_records {
                                issues.push(err(format!(
                                    "table \"{}\": WALGEN stamp is stale: newest entry generation {newest_gen} is below effective generation {effective}",
                                    table.dir_path
                                )));
                            }
                        } else {
                            let base_gen = if entries.len() == 2 {
                                entries[0].0
                            } else {
                                0
                            };
                            if effective_manifest.header.prev_gen != base_gen {
                                issues.push(err(format!(
                                    "table \"{}\": WALGEN base generation {base_gen} disagrees with manifest-{effective}.pgrcm prev_gen {}",
                                    table.dir_path, effective_manifest.header.prev_gen
                                )));
                            }
                            if entries.len() == 2 {
                                let (base_gen, base_publisher) = entries[0];
                                if let Some((base_m, _)) = table.manifests.get(&base_gen) {
                                    if base_m.header.publisher_fxid != base_publisher {
                                        issues.push(err(format!(
                                            "table \"{}\": WALGEN base generation {base_gen} publisher {base_publisher} disagrees with manifest-{base_gen}.pgrcm publisher {}",
                                            table.dir_path, base_m.header.publisher_fxid
                                        )));
                                    }
                                }
                            }
                        }
                        stamp_entries = Some(entries);
                    }
                },
            }
        }
    }

    // WAL generation chain for this locator. A failed/aborted publish can
    // leave a `TABLE_DIR_GEN` WAL record for a generation that a later
    // publisher retries with a different publisher fxid, so multiple
    // differing stamps can exist for one generation. Select the single
    // canonical chain from the newest WAL generation downward, following each
    // record's `(base_gen, base_publisher_fxid)` link (anchored by the live
    // effective manifest when the newest generation is live); off-chain
    // records are abandoned aborted-publish branches and are not bound.
    let mut by_gen_all: BTreeMap<u64, Vec<&WalGenRecord>> = BTreeMap::new();
    for rec in &active_records {
        by_gen_all.entry(rec.stamp.gen).or_default().push(*rec);
    }
    let mut by_gen: BTreeMap<u64, &WalGenRecord> = BTreeMap::new();
    if let Some((&newest_gen, candidates)) = by_gen_all.iter().next_back() {
        let anchor = if newest_gen == effective {
            candidates
                .iter()
                .copied()
                .find(|r| {
                    r.stamp.publisher_fxid == effective_manifest.header.publisher_fxid
                        && r.stamp.base_gen == effective_manifest.header.prev_gen
                })
                .unwrap_or(candidates[0])
        } else {
            candidates[0]
        };
        let mut current = anchor;
        loop {
            by_gen.insert(current.stamp.gen, current);
            if current.stamp.base_gen == 0 {
                break;
            }
            let Some(base_candidates) = by_gen_all.get(&current.stamp.base_gen) else {
                break;
            };
            let expected_publisher = current.stamp.base_publisher_fxid;
            current = base_candidates
                .iter()
                .copied()
                .find(|r| {
                    r.stamp.gen == current.stamp.base_gen
                        && r.stamp.publisher_fxid == expected_publisher
                })
                .unwrap_or(base_candidates[0]);
        }
    }
    let min_gen = by_gen_all.keys().next().copied();
    for (&gen, rec) in &by_gen {
        let s = rec.stamp;
        if s.base_gen != 0 {
            if let Some(base) = by_gen.get(&s.base_gen) {
                if base.stamp.publisher_fxid != s.base_publisher_fxid {
                    issues.push(err(format!(
                        "table \"{}\" WAL generation {gen} base generation {} publisher {} disagrees with WAL generation {} publisher {}",
                        table.dir_path,
                        s.base_gen,
                        s.base_publisher_fxid,
                        base.stamp.gen,
                        base.stamp.publisher_fxid
                    )));
                }
            } else if min_gen.is_some_and(|min| s.base_gen > min) {
                issues.push(missing_err(format!(
                    "missing_generation: table \"{}\" WAL generation {gen} (LSN {}, timeline {}) chains on base generation {} which is missing from the provided WAL generation chain (observed generations {}..={})",
                    table.dir_path,
                    rec.lsn_text(),
                    rec.timeline,
                    s.base_gen,
                    min_gen.unwrap_or(0),
                    by_gen.keys().next_back().copied().unwrap_or(0)
                )));
            } else if let Some((base_m, _)) = table.manifests.get(&s.base_gen) {
                if base_m.header.publisher_fxid != s.base_publisher_fxid {
                    issues.push(err(format!(
                        "table \"{}\" WAL generation {gen} base generation {} publisher {} disagrees with manifest-{}.pgrcm publisher {}",
                        table.dir_path,
                        s.base_gen,
                        s.base_publisher_fxid,
                        s.base_gen,
                        base_m.header.publisher_fxid
                    )));
                }
            }
        }
    }

    {
        if let Some((&latest_gen, &latest)) = by_gen.iter().next_back() {
            let latest_stamp = latest.stamp;
            if latest_gen > effective {
                issues.push(missing_err(format!(
                "missing_generation: table \"{}\" WAL generation record gen {latest_gen} (LSN {}, timeline {}) is ahead of live effective generation {effective}; its published files are missing ({})",
                table.dir_path,
                latest.lsn_text(),
                latest.timeline,
                publisher_status_text(Some(oracle), latest_stamp.publisher_fxid)
            )));
            } else if latest_gen < effective {
                issues.push(err(format!(
                "table \"{}\" latest WAL generation record gen {latest_gen} (LSN {}, timeline {}) is behind live effective generation {effective} (provided WAL does not cover the newest publish)",
                table.dir_path,
                latest.lsn_text(),
                latest.timeline
            )));
            } else {
                if effective_manifest.header.publisher_fxid != latest_stamp.publisher_fxid {
                    issues.push(err(format!(
                    "table \"{}\": WAL generation {latest_gen} publisher {} disagrees with manifest-{effective}.pgrcm publisher {}",
                    table.dir_path,
                    latest_stamp.publisher_fxid,
                    effective_manifest.header.publisher_fxid
                )));
                }
                if effective_manifest.header.prev_gen != latest_stamp.base_gen {
                    issues.push(err(format!(
                    "table \"{}\": WAL generation {latest_gen} base generation {} disagrees with manifest-{effective}.pgrcm prev_gen {}",
                    table.dir_path,
                    latest_stamp.base_gen,
                    effective_manifest.header.prev_gen
                )));
                }
                if latest_stamp.base_gen != 0 {
                    if let Some((base_m, _)) = table.manifests.get(&latest_stamp.base_gen) {
                        if base_m.header.publisher_fxid != latest_stamp.base_publisher_fxid {
                            issues.push(err(format!(
                            "table \"{}\": WAL generation {latest_gen} base generation {} publisher {} disagrees with manifest-{}.pgrcm publisher {}",
                            table.dir_path,
                            latest_stamp.base_gen,
                            latest_stamp.base_publisher_fxid,
                            latest_stamp.base_gen,
                            base_m.header.publisher_fxid
                        )));
                        }
                    }
                }
                if effective_manifest.header.reserved & MANIFEST_RESERVED_WALGEN == 0 {
                    issues.push(err(format!(
                    "table \"{}\": manifest-{effective}.pgrcm does not carry MANIFEST_RESERVED_WALGEN although WAL has TABLE_DIR_GEN generation {latest_gen}",
                    table.dir_path
                )));
                }
            }

            // Any held manifest for a WAL-record generation must agree with it.
            for (&gen, rec) in &by_gen {
                let Some((m, _)) = table.manifests.get(&gen) else {
                    continue;
                };
                if m.header.publisher_fxid != rec.stamp.publisher_fxid {
                    issues.push(err(format!(
                    "table \"{}\": manifest-{gen}.pgrcm publisher {} disagrees with WAL generation {} publisher {} (LSN {}, timeline {})",
                    table.dir_path,
                    m.header.publisher_fxid,
                    gen,
                    rec.stamp.publisher_fxid,
                    rec.lsn_text(),
                    rec.timeline
                )));
                }
                if m.header.prev_gen != rec.stamp.base_gen {
                    issues.push(err(format!(
                    "table \"{}\": manifest-{gen}.pgrcm prev_gen {} disagrees with WAL generation {} base generation {} (LSN {}, timeline {})",
                    table.dir_path,
                    m.header.prev_gen,
                    gen,
                    rec.stamp.base_gen,
                    rec.lsn_text(),
                    rec.timeline
                )));
                }
                if m.header.reserved & MANIFEST_RESERVED_WALGEN == 0 {
                    issues.push(err(format!(
                    "table \"{}\": manifest-{gen}.pgrcm does not carry MANIFEST_RESERVED_WALGEN although WAL has TABLE_DIR_GEN generation {gen} (LSN {}, timeline {})",
                    table.dir_path,
                    rec.lsn_text(),
                    rec.timeline
                )));
                }
            }

            // Live WALGEN stamp must equal the newest WAL record's chain stamp.
            if let Some(entries) = &stamp_entries {
                let expected = entries_of(&latest_stamp);
                if entries != &expected {
                    issues.push(err(format!(
                    "table \"{}\": WALGEN stamp entries [{}] do not match latest WAL generation record gen {} publisher {} base {} base publisher {} at LSN {} (timeline {}) for locator {locator}: expected [{}]",
                    table.dir_path,
                    entries_text(entries),
                    latest_stamp.gen,
                    latest_stamp.publisher_fxid,
                    latest_stamp.base_gen,
                    latest_stamp.base_publisher_fxid,
                    latest.lsn_text(),
                    latest.timeline,
                    entries_text(&expected)
                )));
                }
            }
        }
    }

    if !ignored_aborted.is_empty() {
        notes.push(ignored_aborted_note(
            &table.dir_path,
            &locator,
            effective,
            &ignored_aborted,
            oracle,
        ));
    }
    if issues.is_empty() && has_active_records {
        let min = by_gen.keys().next().copied().unwrap_or(0);
        let max = by_gen.keys().next_back().copied().unwrap_or(0);
        let ignored = active_records.len().saturating_sub(by_gen.len());
        let mut note = format!(
            "table \"{}\" (locator {locator}) WAL generations {min}..={max} bound to WALGEN stamp and CURRENT manifest-{effective}",
            table.dir_path
        );
        if ignored > 0 {
            note.push_str(&format!(
                " (ignored {ignored} off-chain TABLE_DIR_GEN record(s) from abandoned/aborted publishes)"
            ));
        }
        notes.push(note);
    } else if issues.is_empty() && has_records && !ignored_aborted.is_empty() {
        notes.push(format!(
            "table \"{}\" (locator {locator}) has no active WAL generation records after ignoring {} provably aborted ahead record(s)",
            table.dir_path,
            ignored_aborted.len()
        ));
    }
    (issues, notes, by_gen.len(), ignored_aborted.len())
}

/// Bind decoded `XLOG_SMGR_TABLE_DIR_GEN` records to live table directories'
/// `WALGEN` stamps and CURRENT/manifest generation chains. Read-only.
pub(crate) fn bind_wal_generations(
    tables: &[TableBinding],
    records: &[WalGenRecord],
    oracle: &XactStatusOracle,
) -> WalGenOutcome {
    let mut outcome = WalGenOutcome::default();
    let mut by_locator: BTreeMap<(u32, u32, u64), Vec<&WalGenRecord>> = BTreeMap::new();
    for rec in records {
        // DirLoc carries a 32-bit relnumber; table locators are compared on
        // the same value as FILE_REF binding.
        by_locator
            .entry((rec.dir.spc, rec.dir.db, u64::from(rec.dir.relnumber)))
            .or_default()
            .push(rec);
    }

    for table in tables {
        let key = (table.spc, table.db, table.relfilenumber);
        let recs = by_locator.get(&key).map(Vec::as_slice).unwrap_or(&[]);
        if recs.is_empty()
            && !table.files.contains_key(WALGEN_FILE_NAME)
            && !table
                .manifests
                .values()
                .any(|(m, _)| m.header.reserved & MANIFEST_RESERVED_WALGEN != 0)
        {
            // Legacy unstamped directory with no stamp and no WAL records:
            // nothing to bind and no error (W149 legacy policy).
            outcome.notes.push(format!(
                "table \"{}\" (locator {}/{}/{}) is legacy unstamped with no WALGEN stamp or WAL generation records; allowed",
                table.dir_path, table.spc, table.db, table.relfilenumber
            ));
            continue;
        }
        let (issues, notes, bound, aborted_ignored) = bind_table(table, recs, oracle);
        outcome.notes.extend(notes);
        outcome.aborted_ignored += aborted_ignored as i64;
        if issues.is_empty() {
            outcome.bound += bound as i64;
        } else {
            for issue in issues {
                if issue.missing {
                    outcome.missing += 1;
                }
                outcome.bad += 1;
                outcome.errors.push(issue.message);
            }
        }
    }
    outcome
}
