//! Live manifest/generation binding for `pg_checksums --check`.
//!
//! When `--pgrc-archive`/`--wal-dir` are combined with a PGDATA that holds
//! pgrcolumnar table directories, the standalone archive/spool checks are
//! extended with a read-only binding to each table directory's `CURRENT`
//! commit pointer, `manifest-<gen>.pgrcm` generation chain, and `part-*.pgrc`
//! / sidecar files:
//!
//! - `CURRENT` must exist, decode, point at a valid manifest whose filename
//!   generation matches, and name the newest manifest present in the
//!   directory (missing/stale/corrupted commit pointers are errors).
//! - every manifest present must reference existing part files whose length,
//!   footer offset, rows, granule/band geometry, grain, schema fingerprint,
//!   and `(spc, db, relfilenumber)` agree with the part header/footer; DV
//!   sidecars must match the manifest's `(dv_gen, dv_len, dv_crc)`; every
//!   live `part-<n>.pgrc` must be referenced by a manifest present; bank
//!   stats/sections/stats-run/run-reverse files must tie to a manifest or
//!   its extension references.
//! - every archived/spooled columnar file is bound to a live table file and
//!   to the CURRENT (or a held) manifest record. Parts bind by identity/
//!   geometry plus publish-patch-aware content comparison (header/footer
//!   patches); other files bind by exact content and their filename/manifest
//!   reference. Unreferenced/extra columnar archive files are errors.
//! - with `--wal-dir`, each `FILE_REF` is additionally bound to a live file
//!   in the referenced table directory using the record's publish-time masks,
//!   and that live file must be referenced by the manifest chain.
//!
//! All reads are read-only; no file is created, modified, or removed.

use std::collections::BTreeMap;

use pgrc_format::bankstats::decode_meta;
use pgrc_format::dirlayout::{
    classify, part_file_name, run_file_name, sidecar_file_name, FileClass,
};
use pgrc_format::geom::GranuleGrain;
use pgrc_format::manifest::{self, CommitPointer, Manifest, PartRecord, PART_FLAG_ROWMAP};
use pgrc_format::part::{FooterFixed, PartHeader, PartTail, FOOTER_FIXED_LEN, PART_HEADER_LEN};
use pgrc_format::runrev::PAGE as RUNREV_PAGE;
use pgrc_format::sidecar::{SidecarFileHeader, SidecarKind};
use pgrc_format::sortrun;
use pgrc_format::spool::checked_masked_crc;
use pgrc_format::wire::crc32c;

use crate::columnar::{DirState, FileFingerprint};
use crate::wal::WalRef;

#[derive(Clone, Debug)]
pub(crate) struct TableBinding {
    pub(crate) dir_path: String,
    pub(crate) spc: u32,
    pub(crate) db: u32,
    pub(crate) relfilenumber: u64,
    pub(crate) current: CommitPointer,
    pub(crate) manifests: BTreeMap<u64, (Manifest, u32)>,
    pub(crate) files: BTreeMap<String, FileFingerprint>,
}

fn err_text(e: impl std::fmt::Display) -> String {
    e.to_string()
}

fn read_live(dir_path: &str, name: &str) -> Result<Vec<u8>, String> {
    std::fs::read(format!("{dir_path}/{name}"))
        .map_err(|e| format!("could not read live file \"{dir_path}/{name}\": {e}"))
}

fn decode_part_image(bytes: &[u8]) -> Result<(PartHeader, PartTail, FooterFixed), String> {
    if bytes.len() < PART_HEADER_LEN + FOOTER_FIXED_LEN + 16 {
        return Err(format!("part image too short ({} bytes)", bytes.len()));
    }
    let header = PartHeader::decode(&bytes[..PART_HEADER_LEN]).map_err(err_text)?;
    let tail = PartTail::decode_at_eof(bytes).map_err(err_text)?;
    let footer_off = usize::try_from(tail.footer_off)
        .map_err(|_| format!("footer offset {} does not fit memory", tail.footer_off))?;
    let footer_end = footer_off
        .checked_add(FOOTER_FIXED_LEN)
        .ok_or_else(|| "footer offset overflow".to_string())?;
    let footer_slice = bytes
        .get(footer_off..footer_end)
        .ok_or_else(|| format!("footer at {footer_off} is outside {} bytes", bytes.len()))?;
    let footer = FooterFixed::decode(footer_slice).map_err(err_text)?;
    Ok((header, tail, footer))
}

fn part_matches_record(
    manifest: &Manifest,
    record: &PartRecord,
    header: &PartHeader,
    tail: &PartTail,
    footer: &FooterFixed,
    file_len: u64,
    allow_unpatched_part_no: bool,
) -> Result<(), String> {
    if record.file_len != file_len {
        return Err(format!(
            "manifest file_len {} != part file length {file_len}",
            record.file_len
        ));
    }
    let part_no_ok = |p: u32| p == record.part_no || (allow_unpatched_part_no && p == 0);
    if !part_no_ok(header.part_no) || !part_no_ok(footer.part_no) {
        return Err(format!(
            "manifest part_no {} != header {} / footer {}",
            record.part_no, header.part_no, footer.part_no
        ));
    }
    if record.footer_off != tail.footer_off {
        return Err(format!(
            "manifest footer_off {} != part tail footer_off {}",
            record.footer_off, tail.footer_off
        ));
    }
    if header.spc != manifest.header.spc
        || header.db != manifest.header.db
        || header.relfilenumber != manifest.header.relfilenumber
    {
        return Err(format!(
            "part header locator {}/{}/{} != manifest {}/{}/{}",
            header.spc,
            header.db,
            header.relfilenumber,
            manifest.header.spc,
            manifest.header.db,
            manifest.header.relfilenumber
        ));
    }
    let fingerprint = manifest::part_fingerprint(manifest, record.part_no).map_err(err_text)?;
    if header.schema_fingerprint != fingerprint || footer.schema_fingerprint != fingerprint {
        return Err(format!(
            "part schema fingerprint {:016X}/{:016X} != manifest {:016X}",
            header.schema_fingerprint, footer.schema_fingerprint, fingerprint
        ));
    }
    if footer.rows != record.rows {
        return Err(format!(
            "manifest rows {} != footer rows {}",
            record.rows, footer.rows
        ));
    }
    if footer.granule_count != record.granule_count || footer.band_count != record.band_count {
        return Err(format!(
            "manifest granule/band {}/{} != footer {}/{}",
            record.granule_count, record.band_count, footer.granule_count, footer.band_count
        ));
    }
    let grain = if record.granule_rows == 0 {
        GranuleGrain::DEFAULT.rows()
    } else {
        record.granule_rows
    };
    if footer.granule_rows != grain {
        return Err(format!(
            "manifest granule_rows {} != footer {}",
            grain, footer.granule_rows
        ));
    }
    Ok(())
}

fn check_dv_reference(
    dir_path: &str,
    files: &BTreeMap<String, FileFingerprint>,
    record: &PartRecord,
) -> Result<(), String> {
    if record.dv_gen == 0 && record.dv_len == 0 && record.dv_crc == 0 {
        return Ok(());
    }
    let name = sidecar_file_name(record.part_no, SidecarKind::Dv, record.dv_gen);
    let Some(fp) = files.get(&name) else {
        return Err(format!(
            "manifest part {} names DV gen {} (len {}, crc {:08X}) but \"{name}\" is missing",
            record.part_no, record.dv_gen, record.dv_len, record.dv_crc
        ));
    };
    let bytes = read_live(dir_path, &name)?;
    if bytes.len() as u64 != fp.len {
        return Err(format!("live file \"{name}\" changed while scanning"));
    }
    let (header, payload) = SidecarFileHeader::validate_file(&bytes).map_err(err_text)?;
    if header.kind != SidecarKind::Dv.as_u16() {
        return Err(format!(
            "\"{name}\" has sidecar kind {}, expected DV",
            header.kind
        ));
    }
    if payload.len() as u64 != record.dv_len {
        return Err(format!(
            "DV \"{name}\" payload length {} != manifest dv_len {}",
            payload.len(),
            record.dv_len
        ));
    }
    let actual = crc32c(payload);
    if actual != record.dv_crc {
        return Err(format!(
            "DV \"{name}\" payload crc {actual:08X} != manifest dv_crc {:08X}",
            record.dv_crc
        ));
    }
    Ok(())
}

fn check_bankstats_file(
    dir_path: &str,
    manifests: &BTreeMap<u64, (Manifest, u32)>,
    gen: u64,
) -> Result<(), String> {
    let Some((manifest, _)) = manifests.get(&gen) else {
        return Err(format!(
            "bankstats-{gen}.pgrcbs has no matching manifest-{gen}.pgrcm"
        ));
    };
    let name = pgrc_format::bankstats::bankstats_file_name(gen);
    let bytes = read_live(dir_path, &name)?;
    let (header, parts, _cols) = decode_meta(&bytes).map_err(err_text)?;
    if header.gen != gen {
        return Err(format!(
            "bankstats-{gen}.pgrcbs header gen {} != filename generation {gen}",
            header.gen
        ));
    }
    if header.schema_fingerprint != manifest.header.schema_fingerprint {
        return Err(format!(
            "bankstats-{gen}.pgrcbs schema fingerprint {:016X} != manifest {:016X}",
            header.schema_fingerprint, manifest.header.schema_fingerprint
        ));
    }
    if parts.len() != manifest.parts.len() {
        return Err(format!(
            "bankstats-{gen}.pgrcbs lists {} parts but manifest-{gen}.pgrcm lists {}",
            parts.len(),
            manifest.parts.len()
        ));
    }
    for (ident, record) in parts.iter().zip(manifest.parts.iter()) {
        if ident.part_no != record.part_no
            || ident.granule_count != record.granule_count
            || ident.band_count != record.band_count
            || ident.rows != record.rows
            || ident.footer_off != record.footer_off
        {
            return Err(format!(
                "bankstats-{gen}.pgrcbs part ident {} (rows {}, footer {}) does not match manifest-{gen}.pgrcm part {} (rows {}, footer {})",
                ident.part_no,
                ident.rows,
                ident.footer_off,
                record.part_no,
                record.rows,
                record.footer_off
            ));
        }
    }
    Ok(())
}

fn manifest_references_run(manifests: &BTreeMap<u64, (Manifest, u32)>, gen: u64, seq: u32) -> bool {
    manifests.values().any(|(m, _)| {
        manifest::stats_ref(m)
            .ok()
            .flatten()
            .is_some_and(|r| r.gen == gen && r.seq == seq)
    }) || manifests.contains_key(&gen)
}

fn manifest_references_runrev(
    manifests: &BTreeMap<u64, (Manifest, u32)>,
    run_id: u64,
    bytes: &[u8],
) -> bool {
    manifests.values().any(|(m, _)| {
        sortrun::runs_in(&m.ext).is_ok_and(|runs| {
            runs.into_iter().any(|run| {
                run.run_id == run_id
                    && run.homes()
                    && run.rev_len == bytes.len() as u64
                    && bytes.len() >= RUNREV_PAGE
                    && run.rev_crc == crc32c(&bytes[..RUNREV_PAGE])
            })
        })
    })
}

/// Validate a table directory's `CURRENT`/manifest generation chain and bind
/// every manifest part/sidecar reference to the live files on disk.
pub(crate) fn validate_table_binding(
    state: &DirState,
    dir_path: &str,
    relfilenumber: u64,
) -> Result<TableBinding, Vec<String>> {
    let mut errors: Vec<String> = Vec::new();
    let Some(current) = state.current else {
        if state.files.contains_key("CURRENT") {
            errors.push("CURRENT commit pointer is invalid/corrupted".to_string());
        } else {
            errors.push("CURRENT commit pointer is missing".to_string());
        }
        return Err(errors);
    };
    if !state.current_valid {
        errors.push(format!(
            "CURRENT commit pointer names manifest-{}.pgrcm but that manifest is missing, mis-sized, or has a mismatched manifest crc",
            current.gen
        ));
    }

    let mut manifest_gens: Vec<u64> = Vec::new();
    for name in state.files.keys() {
        if let Some(FileClass::Manifest(gen)) = classify(name) {
            manifest_gens.push(gen);
        }
    }
    manifest_gens.sort_unstable();
    manifest_gens.dedup();
    let max_gen = manifest_gens.last().copied();
    if let Some(max) = max_gen {
        if current.gen < max {
            errors.push(format!(
                "CURRENT points to generation {} but newer manifest-{max}.pgrcm is present (stale commit pointer)",
                current.gen
            ));
        } else if current.gen > max {
            errors.push(format!(
                "CURRENT points to generation {} but the newest manifest present is generation {max} (missing manifest-{}.pgrcm)",
                current.gen, current.gen
            ));
        }
    } else {
        errors.push(format!(
            "CURRENT points to generation {} but no manifest-*.pgrcm file is present",
            current.gen
        ));
    }

    let Some(current_meta) = state.manifests.get(&current.gen).cloned() else {
        errors.push(format!(
            "CURRENT names manifest-{}.pgrcm but that manifest is missing or failed validation",
            current.gen
        ));
        return Err(errors);
    };
    let current_manifest = current_meta.manifest;
    if current_manifest.header.relfilenumber != relfilenumber {
        errors.push(format!(
            "manifest-{}.pgrcm relfilenumber {} does not match table directory pgrc_{relfilenumber}",
            current.gen, current_manifest.header.relfilenumber
        ));
    }

    let mut manifests: BTreeMap<u64, (Manifest, u32)> = BTreeMap::new();
    for (gen, meta) in &state.manifests {
        let m = meta.manifest.clone();
        if m.header.gen != *gen {
            errors.push(format!(
                "manifest-{gen}.pgrcm header generation {} does not match filename generation {gen}",
                m.header.gen
            ));
        }
        if m.header.relfilenumber != relfilenumber {
            errors.push(format!(
                "manifest-{gen}.pgrcm relfilenumber {} does not match table directory pgrc_{relfilenumber}",
                m.header.relfilenumber
            ));
        }
        for record in &m.parts {
            let part_name = part_file_name(record.part_no);
            let Some(fp) = state.files.get(&part_name) else {
                errors.push(format!(
                    "manifest-{gen}.pgrcm references missing part file \"{part_name}\" (part_no {})",
                    record.part_no
                ));
                continue;
            };
            if fp.len != record.file_len {
                errors.push(format!(
                    "manifest-{gen}.pgrcm names part \"{part_name}\" length {} but the live file is {} bytes",
                    record.file_len, fp.len
                ));
            }
            match read_live(dir_path, &part_name) {
                Ok(bytes) => match decode_part_image(&bytes) {
                    Ok((header, tail, footer)) => {
                        if let Err(why) = part_matches_record(
                            &m,
                            record,
                            &header,
                            &tail,
                            &footer,
                            bytes.len() as u64,
                            false,
                        ) {
                            errors.push(format!(
                                "manifest-{gen}.pgrcm part \"{part_name}\" does not match live part file: {why}"
                            ));
                        }
                    }
                    Err(why) => errors.push(format!(
                        "manifest-{gen}.pgrcm references part \"{part_name}\" which cannot be decoded: {why}"
                    )),
                },
                Err(why) => errors.push(why),
            }
            if let Err(why) = check_dv_reference(dir_path, &state.files, record) {
                errors.push(format!("manifest-{gen}.pgrcm: {why}"));
            }
        }
        if *gen == current.gen {
            match manifest::stats_ref(&m) {
                Ok(Some(r)) => {
                    let run_name = run_file_name(r.gen, r.seq);
                    match state.files.get(&run_name) {
                        Some(fp) => {
                            if fp.len != r.len || fp.crc != r.crc {
                                errors.push(format!(
                                    "CURRENT manifest-{gen}.pgrcm EXT_STATS RunRef names \"{run_name}\" len {} crc {:08X} but the live file is len {} crc {:08X}",
                                    r.len, r.crc, fp.len, fp.crc
                                ));
                            }
                        }
                        None => errors.push(format!(
                            "CURRENT manifest-{gen}.pgrcm EXT_STATS RunRef references missing stats run \"{run_name}\""
                        )),
                    }
                }
                Ok(None) => {}
                Err(why) => errors.push(format!(
                    "CURRENT manifest-{gen}.pgrcm EXT_STATS reference invalid: {why}"
                )),
            }
        }
        manifests.insert(*gen, (m, meta.crc));
    }

    // Every live part file must be named by at least one manifest present.
    for name in state.files.keys() {
        if let Some(FileClass::Part(part_no)) = classify(name) {
            let referenced = state
                .manifests
                .values()
                .any(|meta| meta.manifest.parts.iter().any(|p| p.part_no == part_no));
            if !referenced {
                errors.push(format!(
                    "live part file \"{name}\" is not referenced by CURRENT manifest-{}.pgrcm or any manifest present",
                    current.gen
                ));
            }
        }
        if let Some(FileClass::BankStats(gen)) = classify(name) {
            if let Err(why) = check_bankstats_file(dir_path, &manifests, gen) {
                errors.push(why);
            }
        }
        if let Some(FileClass::Sections(gen)) = classify(name) {
            if !manifests.contains_key(&gen) {
                errors.push(format!(
                    "live sections-{gen}.pgrcx has no matching manifest-{gen}.pgrcm"
                ));
            }
        }
        if let Some(FileClass::Run(gen, seq)) = classify(name) {
            if !manifest_references_run(&manifests, gen, seq) {
                errors.push(format!(
                    "live stats run \"{name}\" is not referenced by any manifest EXT_STATS root"
                ));
            }
        }
        if let Some(FileClass::RunRev(run_id)) = classify(name) {
            match read_live(dir_path, name) {
                Ok(bytes) => {
                    if !manifest_references_runrev(&manifests, run_id, &bytes) {
                        errors.push(format!(
                            "live run reverse \"{name}\" is not referenced by any manifest EXT_RUNS record"
                        ));
                    }
                }
                Err(why) => errors.push(why),
            }
        }
    }

    if !errors.is_empty() {
        return Err(errors);
    }

    Ok(TableBinding {
        dir_path: dir_path.to_string(),
        spc: current_manifest.header.spc,
        db: current_manifest.header.db,
        relfilenumber: current_manifest.header.relfilenumber,
        current,
        manifests,
        files: state.files.clone(),
    })
}

fn current_manifest(table: &TableBinding) -> Result<&Manifest, String> {
    table
        .manifests
        .get(&table.current.gen)
        .map(|(m, _)| m)
        .ok_or_else(|| {
            format!(
                "table \"{}\" has no valid CURRENT manifest-{}.pgrcm",
                table.dir_path, table.current.gen
            )
        })
}

fn current_part(manifest: &Manifest, part_no: u32) -> Result<&PartRecord, String> {
    manifest
        .parts
        .binary_search_by_key(&part_no, |p| p.part_no)
        .ok()
        .map(|i| &manifest.parts[i])
        .ok_or_else(|| {
            format!(
                "part {part_no} is not referenced by CURRENT manifest-{}",
                manifest.header.gen
            )
        })
}

fn live_file_binding(table: &TableBinding, name: &str, bytes: &[u8]) -> Result<String, String> {
    let Some(class) = classify(name) else {
        return Err(format!(
            "live file \"{name}\" is not a recognized columnar file"
        ));
    };
    let manifest = current_manifest(table)?;
    let desc = match class {
        FileClass::Part(part_no) => {
            let _ = current_part(manifest, part_no)?;
            format!(
                "table \"{}\" CURRENT manifest-{} -> {name}",
                table.dir_path, manifest.header.gen
            )
        }
        FileClass::Sidecar(part_no, kind, gen) => {
            let record = current_part(manifest, part_no)?;
            match kind {
                SidecarKind::Dv => {
                    let (header, payload) =
                        SidecarFileHeader::validate_file(bytes).map_err(err_text)?;
                    if header.kind != SidecarKind::Dv.as_u16() {
                        return Err(format!(
                            "\"{name}\" has sidecar kind {}, expected DV",
                            header.kind
                        ));
                    }
                    if record.dv_gen != gen
                        || record.dv_len != payload.len() as u64
                        || record.dv_crc != crc32c(payload)
                    {
                        return Err(format!(
                            "DV sidecar \"{name}\" does not match CURRENT manifest-{} part {} (dv_gen {}, dv_len {}, dv_crc {:08X})",
                            manifest.header.gen, part_no, record.dv_gen, record.dv_len, record.dv_crc
                        ));
                    }
                }
                SidecarKind::RowIdentMap => {
                    if record.flags & PART_FLAG_ROWMAP == 0 || !manifest::granules_form(record) {
                        return Err(format!(
                            "RowIdentMap sidecar \"{name}\" exists for part {part_no} but CURRENT manifest-{} does not flag a granules-form row map",
                            manifest.header.gen
                        ));
                    }
                }
                SidecarKind::PredicateCache
                | SidecarKind::Memo
                | SidecarKind::Trgm
                | SidecarKind::Stats
                | SidecarKind::Fp128
                | SidecarKind::RunReverse => {}
            }
            format!(
                "table \"{}\" CURRENT manifest-{} -> {name}",
                table.dir_path, manifest.header.gen
            )
        }
        FileClass::BankStats(gen) => {
            if !table.manifests.contains_key(&gen) {
                return Err(format!(
                    "\"{name}\" generation {gen} has no matching manifest-{gen}.pgrcm in table \"{}\"",
                    table.dir_path
                ));
            }
            format!("table \"{}\" manifest-{gen} -> {name}", table.dir_path)
        }
        FileClass::Sections(gen) => {
            if !table.manifests.contains_key(&gen) {
                return Err(format!(
                    "\"{name}\" generation {gen} has no matching manifest-{gen}.pgrcm in table \"{}\"",
                    table.dir_path
                ));
            }
            format!("table \"{}\" manifest-{gen} -> {name}", table.dir_path)
        }
        FileClass::Manifest(gen) => {
            if !table.manifests.contains_key(&gen) {
                return Err(format!(
                    "\"{name}\" is not a valid manifest generation in table \"{}\"",
                    table.dir_path
                ));
            }
            format!("table \"{}\" manifest-{gen} -> {name}", table.dir_path)
        }
        FileClass::Current => {
            let pointer = CommitPointer::decode(bytes).map_err(err_text)?;
            if pointer != table.current {
                return Err(format!(
                    "\"{name}\" in table \"{}\" does not match the validated commit pointer",
                    table.dir_path
                ));
            }
            format!(
                "table \"{}\" CURRENT (generation {})",
                table.dir_path, table.current.gen
            )
        }
        FileClass::Run(gen, seq) => {
            if !manifest_references_run(&table.manifests, gen, seq) {
                return Err(format!(
                    "stats run \"{name}\" is not referenced by a manifest EXT_STATS root in table \"{}\"",
                    table.dir_path
                ));
            }
            format!("table \"{}\" stats run -> {name}", table.dir_path)
        }
        FileClass::RunRev(run_id) => {
            if !manifest_references_runrev(&table.manifests, run_id, bytes) {
                return Err(format!(
                    "run reverse \"{name}\" is not referenced by a manifest EXT_RUNS record in table \"{}\"",
                    table.dir_path
                ));
            }
            format!("table \"{}\" run reverse -> {name}", table.dir_path)
        }
        FileClass::Rowid | FileClass::SegExt => format!(
            "table \"{}\" CURRENT manifest-{} -> {name}",
            table.dir_path, manifest.header.gen
        ),
        FileClass::Tmp { .. }
        | FileClass::CurrentTmp
        | FileClass::RunTmp(_, _)
        | FileClass::BankStatsTmp(_) => {
            return Err(format!(
                "live file \"{name}\" is a staging file, not a referenced manifest file"
            ));
        }
    };
    Ok(desc)
}

fn find_exact_live<'a>(
    tables: &'a [TableBinding],
    bytes: &[u8],
) -> Vec<(&'a TableBinding, String)> {
    let crc = crc32c(bytes);
    let mut out = Vec::new();
    for table in tables {
        for (name, fp) in &table.files {
            if fp.len == bytes.len() as u64 && fp.crc == crc {
                if let Ok(live) = read_live(&table.dir_path, name) {
                    if live == bytes {
                        out.push((table, name.clone()));
                    }
                }
            }
        }
    }
    out
}

fn part_patch_consistent(archived: &[u8], live: &[u8]) -> Result<(), String> {
    if archived.len() != live.len() {
        return Err(format!(
            "archived part length {} != live part length {}",
            archived.len(),
            live.len()
        ));
    }
    let (ah, atail, af) = decode_part_image(archived)?;
    let (lh, ltail, lf) = decode_part_image(live)?;
    if atail.footer_off != ltail.footer_off {
        return Err("archived part footer offset differs from live part".to_string());
    }
    if ah.magic != lh.magic
        || ah.format_version != lh.format_version
        || ah.header_len != lh.header_len
        || ah.flags != lh.flags
        || ah.schema_fingerprint != lh.schema_fingerprint
        || ah.spc != lh.spc
        || ah.db != lh.db
        || ah.relfilenumber != lh.relfilenumber
        || ah.reserved != lh.reserved
    {
        return Err(
            "archived part header differs from live part outside publish-patch fields".to_string(),
        );
    }
    if ah.part_no != 0 && ah.part_no != lh.part_no {
        return Err(format!(
            "archived part header part_no {} differs from live part {}",
            ah.part_no, lh.part_no
        ));
    }
    if af.magic != lf.magic
        || af.format_version != lf.format_version
        || af.rows != lf.rows
        || af.granule_count != lf.granule_count
        || af.band_count != lf.band_count
        || af.section_count != lf.section_count
        || af.flags != lf.flags
        || af.section_table_off != lf.section_table_off
        || af.section_table_crc != lf.section_table_crc
        || af.schema_fingerprint != lf.schema_fingerprint
        || af.stream_count != lf.stream_count
        || af.granule_rows != lf.granule_rows
        || af.reserved != lf.reserved
    {
        return Err(
            "archived part footer differs from live part outside publish-patch fields".to_string(),
        );
    }
    if af.part_no != 0 && af.part_no != lf.part_no {
        return Err(format!(
            "archived part footer part_no {} differs from live part {}",
            af.part_no, lf.part_no
        ));
    }
    let footer_off = usize::try_from(atail.footer_off)
        .map_err(|_| "footer offset does not fit memory".to_string())?;
    let footer_end = footer_off
        .checked_add(FOOTER_FIXED_LEN)
        .ok_or_else(|| "footer offset overflow".to_string())?;
    if archived[PART_HEADER_LEN..footer_off] != live[PART_HEADER_LEN..footer_off]
        || archived[footer_end..] != live[footer_end..]
    {
        return Err(
            "archived part content differs from live part outside the publish-time header/footer patches"
                .to_string(),
        );
    }
    Ok(())
}

fn bind_part(tables: &[TableBinding], bytes: &[u8]) -> Result<String, String> {
    let (header, tail, footer) = decode_part_image(bytes)?;
    let tables_at_loc: Vec<&TableBinding> = tables
        .iter()
        .filter(|t| {
            t.spc == header.spc && t.db == header.db && t.relfilenumber == header.relfilenumber
        })
        .collect();
    if tables_at_loc.is_empty() {
        return Err(format!(
            "archived part belongs to {}/{}/{} which has no live pgrcolumnar table directory in PGDATA",
            header.spc, header.db, header.relfilenumber
        ));
    }
    let mut matches: Vec<(&TableBinding, u32, String)> = Vec::new();
    let mut rejected: Vec<String> = Vec::new();
    for table in tables_at_loc {
        let Ok(manifest) = current_manifest(table) else {
            continue;
        };
        for record in &manifest.parts {
            if header.part_no != 0 && record.part_no != header.part_no {
                continue;
            }
            if let Err(why) = part_matches_record(
                manifest,
                record,
                &header,
                &tail,
                &footer,
                bytes.len() as u64,
                true,
            ) {
                rejected.push(format!("part {}: {why}", record.part_no));
                continue;
            }
            let live_name = part_file_name(record.part_no);
            let Some(fp) = table.files.get(&live_name) else {
                rejected.push(format!(
                    "part {}: live file \"{live_name}\" is missing",
                    record.part_no
                ));
                continue;
            };
            if fp.len != bytes.len() as u64 {
                rejected.push(format!(
                    "part {}: live file length {} != {}",
                    record.part_no,
                    fp.len,
                    bytes.len()
                ));
                continue;
            }
            let live = match read_live(&table.dir_path, &live_name) {
                Ok(b) => b,
                Err(why) => {
                    rejected.push(format!("part {}: {why}", record.part_no));
                    continue;
                }
            };
            let same = live == bytes;
            if !same {
                if let Err(why) = part_patch_consistent(bytes, &live) {
                    rejected.push(format!("part {}: {why}", record.part_no));
                    continue;
                }
            }
            matches.push((table, record.part_no, live_name));
        }
    }
    match matches.len() {
        0 => {
            let detail = if rejected.is_empty() {
                "no CURRENT manifest part record matches its length/geometry/schema/part_no"
                    .to_string()
            } else {
                rejected.join("; ")
            };
            Err(format!(
                "archived part does not bind to any CURRENT manifest part record in PGDATA: {detail}"
            ))
        }
        1 => {
            let (table, part_no, live_name) = &matches[0];
            Ok(format!(
                "table \"{}\" CURRENT manifest-{} -> {live_name} (part {part_no})",
                table.dir_path, table.current.gen
            ))
        }
        n => Err(format!(
            "archived part is ambiguous: it matches {n} CURRENT manifest part records ({})",
            matches
                .iter()
                .map(|(t, p, name)| format!("{}:{name}(part {p})", t.dir_path))
                .collect::<Vec<_>>()
                .join(", ")
        )),
    }
}

/// Bind one validated archived/spooled file image to a live table file and
/// its CURRENT/held manifest generation chain. Returns a verbose description
/// or a clear error (unreferenced/extra/mismatched archive content).
pub(crate) fn bind_archived_to_tables(
    tables: &[TableBinding],
    kind: &'static str,
    bytes: &[u8],
) -> Result<String, String> {
    if tables.is_empty() {
        return Err("PGDATA has no valid live pgrcolumnar table manifest binding".to_string());
    }
    if kind == "part" {
        return bind_part(tables, bytes);
    }
    let candidates = find_exact_live(tables, bytes);
    if candidates.is_empty() {
        return Err(format!(
            "archived {kind} content ({} bytes, crc32c {:08X}) does not match any live file in a PGDATA pgrcolumnar table directory",
            bytes.len(),
            crc32c(bytes)
        ));
    }
    let mut last_err = None;
    for (table, name) in candidates {
        let live = read_live(&table.dir_path, &name)?;
        match live_file_binding(table, &name, &live) {
            Ok(desc) => return Ok(desc),
            Err(why) => last_err = Some(why),
        }
    }
    Err(last_err
        .unwrap_or_else(|| "archived file is not referenced by the manifest chain".to_string()))
}

/// Bind one verified WAL `FILE_REF` (its referenced file bytes) to a live
/// file in the table directory named by `reference.dir` using the record's
/// publish-time masks, and require that live file to be referenced by the
/// CURRENT/held manifest chain.
pub(crate) fn bind_wal_reference_to_tables(
    tables: &[TableBinding],
    reference: &WalRef,
    bytes: &[u8],
) -> Result<String, String> {
    if checked_masked_crc(bytes, &reference.masks) != Some(reference.crc) {
        return Err(
            "referenced file bytes do not match the record's length/masked crc".to_string(),
        );
    }
    let Some(table) = tables.iter().find(|t| {
        t.spc == reference.dir.spc
            && t.db == reference.dir.db
            && t.relfilenumber == u64::from(reference.dir.relnumber)
    }) else {
        return Err(format!(
            "no live pgrcolumnar table directory with a valid CURRENT manifest binding for {}/{}/{} in PGDATA",
            reference.dir.spc, reference.dir.db, reference.dir.relnumber
        ));
    };
    let mut last_err: Option<String> = None;
    for (name, fp) in &table.files {
        if fp.len != reference.len {
            continue;
        }
        let live = read_live(&table.dir_path, name)?;
        if checked_masked_crc(&live, &reference.masks) != Some(reference.crc) {
            continue;
        }
        match live_file_binding(table, name, &live) {
            Ok(desc) => return Ok(desc),
            Err(why) => last_err = Some(why),
        }
    }
    Err(match last_err {
        Some(why) => format!(
            "referenced bytes match a live file in table \"{}\" but it is not bound to the CURRENT manifest chain: {why}",
            table.dir_path
        ),
        None => format!(
            "referenced bytes (len {}, masked crc {:08X}) do not match any live file in table \"{}\" (archive part not referenced/expected by the live manifest chain)",
            reference.len, reference.crc, table.dir_path
        ),
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use pgrc_format::geom::{band_count, granule_count};
    use pgrc_format::part::{SectionEntry, SectionKind, FOOTER_MAGIC};
    use pgrc_format::wire::crc32c;
    use pgrc_format::FORMAT_VERSION;

    fn minimal_part(part_no: u32, relfilenumber: u64, body: &[u8]) -> Vec<u8> {
        let schema_fingerprint = 0x1122_3344_5566_7788u64;
        let header = PartHeader::new(part_no, schema_fingerprint, 1663, 5, relfilenumber);
        let mut out = Vec::new();
        header.encode_into(&mut out);
        let section_off = out.len() as u64;
        out.extend_from_slice(body);
        let entry = SectionEntry {
            off: section_off,
            len: body.len() as u64,
            kind: SectionKind::Stats.as_u16(),
            flags: 0,
            attno: 1,
            path_ord: 0,
            crc: crc32c(body),
        };
        while out.len() % 8 != 0 {
            out.push(0);
        }
        let section_table_off = out.len() as u64;
        let mut table = Vec::new();
        entry.encode_into(&mut table);
        let section_table_crc = crc32c(&table);
        out.extend_from_slice(&table);
        let footer_off = out.len() as u64;
        let rows = 1u64;
        let footer = FooterFixed {
            magic: FOOTER_MAGIC,
            format_version: FORMAT_VERSION,
            rows,
            granule_count: granule_count(rows),
            band_count: band_count(rows),
            section_count: 1,
            flags: 0,
            section_table_off,
            section_table_crc,
            part_no,
            schema_fingerprint,
            stream_count: 0,
            granule_rows: GranuleGrain::DEFAULT.rows(),
            reserved: [0u8; 28],
            footer_crc: 0,
        };
        footer.encode_into(&mut out);
        PartTail::new(footer_off).encode_into(&mut out);
        out
    }

    #[test]
    fn patch_consistent_accepts_pre_publish_part_no_and_rejects_other_changes() {
        let live = minimal_part(1, 16393, b"columnar-test-payload");
        let pre_publish = minimal_part(0, 16393, b"columnar-test-payload");
        assert!(part_patch_consistent(&pre_publish, &live).is_ok());
        assert!(part_patch_consistent(&live, &live).is_ok());
        let mut changed = pre_publish.clone();
        changed[70] ^= 0x01;
        assert!(part_patch_consistent(&changed, &live).is_err());
        let other_rel = minimal_part(0, 16394, b"columnar-test-payload");
        assert!(part_patch_consistent(&other_rel, &live).is_err());
        let other_part = minimal_part(1, 16393, b"Xolumnar-test-payload");
        assert!(part_patch_consistent(&other_part, &live).is_err());
    }
}
