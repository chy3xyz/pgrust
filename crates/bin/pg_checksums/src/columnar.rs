//! Read-only integrity validation for pgrust `pgrcolumnar` per-table
//! directories (`pgrc_<relfilenumber>` / `pgrc_t<procno>_<relfilenumber>`).
//!
//! `pg_checksums --check` scans these directories instead of only skipping
//! them. Every completed format file is validated through the format crate's
//! own read-side decoders and CRC checks; writer staging files, transient
//! commit-pointer copies, and unrecognized auxiliary files are recognized and
//! skipped (reported under `--verbose`). `--enable`/`--disable` never enter
//! this module and never touch columnar files.
//!
//! Validation performed (all read-only, no file writes):
//! - `CURRENT` commit pointer: `CommitPointer::decode` (magic, version,
//!   trailing CRC) plus length/CRC binding to its `manifest-<gen>.pgrcm`.
//! - `manifest-<gen>.pgrcm`: `Manifest::decode` (whole-file CRC, magic,
//!   format version, part-record ordering/geometry echoes, extension blocks,
//!   row-ID/runs invariants) plus filename/header generation agreement.
//! - `part-<n>.pgrc`: `PartHeader::decode` (header magic/version/CRC),
//!   `PartTail::decode_at_eof`, `FooterFixed::decode` (footer magic/version/
//!   CRC/geometry), header/footer/filename echoes, section-table CRC, each
//!   `SectionEntry` (known required kinds, bounds, non-overlap, per-section
//!   CRC), and `StreamDir` stream/extent tables including each extent CRC.
//! - `part-<n>-<kind>-<gen>.pgrcs` sidecars: `SidecarFileHeader::validate_file`
//!   (envelope header + trailing CRC over header+payload), filename/header
//!   kind agreement, plus payload validation for DVs (`DvReader::open` and
//!   every block), `rowmap` (`rowmap::summary`), and `stats`
//!   (`decode_stats_payload`).
//! - `sections-<gen>.pgrcx`: `SectionsFile::parse` (magic, version, section
//!   table CRC, bounds), every section CRC via `section(i)`, filename/header
//!   generation agreement, and manifest binding when that manifest is valid.
//! - `srun-<gen>-<seq>.pgrcr`: `SectionsFile` parsing under run magic/version,
//!   every section CRC, `RunFile::parse` structural validation against the
//!   file's own length/CRC (or the manifest's `EXT_STATS` `RunRef` when it
//!   names this run), plus facts/answers/partext decoding.
//! - `runrev-<id>.pgrcv`: page-0 sidecar header identity and every 4 KiB
//!   page CRC via `runrev::Page::check`.
//! - `rowid`: `decode_rowid_file` (length, magic, CRC, range).
//! - `segext`: `decode_segext` (header magic/count/CRC, shape; a shorter
//!   table's longer tail is ignored by the format).
//! - `bankstats-<gen>.pgrcbs`: `decode_meta` (header/meta CRC), generation
//!   echo, and every column payload CRC/shape through `ColPayloadRef::new`.
//! - `WALGEN`: generation-stamp text (`WalGen::decode_entries` and
//!   `WalGen::check_entries`); cross-checking against WAL records, live
//!   manifests and `MANIFEST_RESERVED_WALGEN` happens in `walgen.rs`.

use std::collections::BTreeMap;
use std::fmt::Display;

use pgrc_format::bankstats::{
    decode_meta, ColPayloadRef, BANKSTATS_MAGIC, BANKSTATS_PARTIDENT_LEN,
};
use pgrc_format::dirlayout::{classify, FileClass};
use pgrc_format::dml::DvReader;
use pgrc_format::manifest::{
    self, CommitPointer, Manifest, COMMIT_POINTER_LEN, CURRENT_MAGIC, MANIFEST_MAGIC,
};
use pgrc_format::part::{
    ExtentRecord, FooterFixed, PartHeader, PartTail, SectionEntry, SectionKind, StreamEntry,
    EXTENT_RECORD_LEN, FOOTER_FIXED_LEN, PART_HEADER_LEN, PART_MAGIC, PART_TAIL_LEN,
    SECTION_ENTRY_LEN, STREAM_ENTRY_LEN,
};
use pgrc_format::rowid::{
    decode_rowid_file, decode_segext, ROWID_FILE_LEN, ROWID_FILE_MAGIC, SEGEXT_MAGIC,
};
use pgrc_format::rowmap;
use pgrc_format::runrev::{Page, PAGE as RUNREV_PAGE};
use pgrc_format::sections::{manifest_crc, SectionsFile, SECTIONS_VERSION};
use pgrc_format::sidecar::{
    decode_stats_payload, SidecarFileHeader, SidecarKind, SIDECAR_FILE_HEADER_LEN, SIDECAR_MAGIC,
};
use pgrc_format::statsrun::{RunFile, RunRef, RUN_MAGIC, RUN_VERSION, SECTION_RUN_PARTS};
use pgrc_format::wal::{WalGen, WALGEN_FILE_NAME};
use pgrc_format::wire::{crc32c, Cur};

/// Result of inspecting one file inside a pgrcolumnar table directory.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum FileCheck {
    /// A completed format file whose CRC/integrity chain validated.
    Verified(&'static str),
    /// A recognized staging file or unrecognized auxiliary file with no
    /// completed columnar CRC; intentionally skipped (no failure).
    Skipped(&'static str),
}

#[derive(Clone, Debug)]
pub(crate) struct ManifestMeta {
    pub(crate) manifest: Manifest,
    pub(crate) crc: u32,
}

#[derive(Clone, Copy, Debug)]
pub(crate) struct FileFingerprint {
    pub(crate) len: u64,
    pub(crate) crc: u32,
}

/// Per-directory validation state carried across files (manifests supply
/// sections/run bindings; sorted traversal visits manifests first).
pub(crate) struct DirState {
    pub(crate) manifests: BTreeMap<u64, ManifestMeta>,
    pub(crate) run_refs: BTreeMap<(u64, u32), RunRef>,
    pub(crate) current: Option<CommitPointer>,
    pub(crate) current_valid: bool,
    pub(crate) files: BTreeMap<String, FileFingerprint>,
}

impl DirState {
    pub(crate) fn new() -> DirState {
        DirState {
            manifests: BTreeMap::new(),
            run_refs: BTreeMap::new(),
            current: None,
            current_valid: false,
            files: BTreeMap::new(),
        }
    }

    pub(crate) fn record_file(&mut self, name: &str, bytes: &[u8]) {
        self.files.insert(
            name.to_string(),
            FileFingerprint {
                len: bytes.len() as u64,
                crc: crc32c(bytes),
            },
        );
    }
}

fn err_text(e: impl Display) -> String {
    e.to_string()
}

fn to_usize(v: u64, what: &str) -> Result<usize, String> {
    usize::try_from(v).map_err(|_| format!("{what} {v} does not fit addressable memory"))
}

/// Validate one file of a pgrcolumnar table directory. `bytes` is the exact
/// on-disk image; `dir_path` is used only for `CURRENT`'s binding read of
/// its manifest. Never writes or mutates anything.
pub(crate) fn validate_file(
    state: &mut DirState,
    dir_path: &str,
    name: &str,
    bytes: &[u8],
) -> Result<FileCheck, String> {
    if name == WALGEN_FILE_NAME {
        let entries = WalGen::decode_entries(bytes)
            .ok_or_else(|| "WALGEN generation stamp is corrupt or truncated".to_string())?;
        WalGen::check_entries(&entries)
            .map_err(|why| format!("WALGEN generation stamp is corrupt: {why}"))?;
        return Ok(FileCheck::Verified("generation stamp"));
    }
    let Some(class) = classify(name) else {
        return Ok(FileCheck::Skipped("unrecognized auxiliary file"));
    };
    match class {
        FileClass::Tmp { .. } => Ok(FileCheck::Skipped("writer scratch file")),
        FileClass::CurrentTmp => Ok(FileCheck::Skipped("staging commit pointer")),
        FileClass::RunTmp(_, _) => Ok(FileCheck::Skipped("staging stats run")),
        FileClass::BankStatsTmp(_) => Ok(FileCheck::Skipped("staging bank stats plane")),
        FileClass::Current => {
            let pointer = decode_current_pointer(bytes)?;
            state.current = Some(pointer);
            validate_current(dir_path, bytes)?;
            state.current_valid = true;
            Ok(FileCheck::Verified("commit pointer"))
        }
        FileClass::Manifest(gen) => {
            validate_manifest(Some(state), Some(gen), bytes)?;
            Ok(FileCheck::Verified("manifest"))
        }
        FileClass::Part(part_no) => {
            validate_part(bytes, Some(part_no))?;
            Ok(FileCheck::Verified("part"))
        }
        FileClass::Sections(gen) => {
            validate_sections(Some(state), Some(gen), bytes)?;
            Ok(FileCheck::Verified("sections"))
        }
        FileClass::Sidecar(part_no, kind, gen) => {
            validate_sidecar(bytes, Some((part_no, kind, gen)))?;
            Ok(FileCheck::Verified("sidecar"))
        }
        FileClass::BankStats(gen) => {
            validate_bankstats(bytes, Some(gen))?;
            Ok(FileCheck::Verified("bankstats"))
        }
        FileClass::Run(gen, seq) => {
            validate_stats_run(Some(state), Some((gen, seq)), bytes)?;
            Ok(FileCheck::Verified("stats run"))
        }
        FileClass::RunRev(run_id) => {
            validate_runrev(bytes, Some(run_id))?;
            Ok(FileCheck::Verified("run reverse"))
        }
        FileClass::Rowid => {
            decode_rowid_file(bytes).map_err(err_text)?;
            Ok(FileCheck::Verified("rowid"))
        }
        FileClass::SegExt => {
            decode_segext(bytes).map_err(err_text)?;
            Ok(FileCheck::Verified("segext"))
        }
    }
}

fn decode_current_pointer(bytes: &[u8]) -> Result<CommitPointer, String> {
    if bytes.len() != COMMIT_POINTER_LEN {
        return Err(format!(
            "CommitPointer length {} (expected {COMMIT_POINTER_LEN})",
            bytes.len()
        ));
    }
    let p = CommitPointer::decode(bytes).map_err(err_text)?;
    if p.magic != CURRENT_MAGIC {
        return Err("CommitPointer magic mismatch".to_string());
    }
    Ok(p)
}

fn validate_current(dir_path: &str, bytes: &[u8]) -> Result<CommitPointer, String> {
    let p = decode_current_pointer(bytes)?;
    let manifest_name = pgrc_format::dirlayout::manifest_file_name(p.gen);
    let manifest_path = format!("{dir_path}/{manifest_name}");
    let mbytes = std::fs::read(&manifest_path)
        .map_err(|e| format!("could not read bound manifest \"{manifest_path}\": {e}"))?;
    if mbytes.len() as u64 != p.manifest_len {
        return Err(format!(
            "CommitPointer names manifest length {} but \"{manifest_path}\" is {} bytes",
            p.manifest_len,
            mbytes.len()
        ));
    }
    if mbytes.len() < 4 {
        return Err(format!(
            "\"{manifest_path}\" is too short to hold a manifest crc"
        ));
    }
    let stored_crc = manifest_crc(&mbytes);
    if stored_crc != p.manifest_crc {
        return Err(format!(
            "CommitPointer names manifest crc {:08X} but \"{manifest_path}\" carries {stored_crc:08X}",
            p.manifest_crc
        ));
    }
    Ok(p)
}

fn validate_manifest(
    state: Option<&mut DirState>,
    expected_gen: Option<u64>,
    bytes: &[u8],
) -> Result<(), String> {
    let m = Manifest::decode(bytes).map_err(err_text)?;
    if let Some(gen) = expected_gen {
        if m.header.gen != gen {
            return Err(format!(
                "manifest filename names generation {gen} but header.gen is {}",
                m.header.gen
            ));
        }
    }
    let _ = manifest::segments(&m).map_err(err_text)?;
    let _ = manifest::tombs(&m.ext).map_err(err_text)?;
    let stats = manifest::stats_ref(&m).map_err(err_text)?;
    if let (Some(state), Some(gen)) = (state, expected_gen) {
        if let Some(r) = stats {
            state.run_refs.insert(r.key(), r);
        }
        let crc = manifest_crc(bytes);
        state
            .manifests
            .insert(gen, ManifestMeta { manifest: m, crc });
    }
    Ok(())
}

fn validate_part(bytes: &[u8], part_no: Option<u32>) -> Result<(), String> {
    if bytes.len() < PART_HEADER_LEN + FOOTER_FIXED_LEN + PART_TAIL_LEN {
        return Err(format!(
            "part file too short ({} bytes; header+footer+tail minimum {})",
            bytes.len(),
            PART_HEADER_LEN + FOOTER_FIXED_LEN + PART_TAIL_LEN
        ));
    }
    let header_slice = bytes
        .get(..PART_HEADER_LEN)
        .ok_or_else(|| "part header out of bounds".to_string())?;
    let header = PartHeader::decode(header_slice).map_err(err_text)?;
    if let Some(part_no) = part_no {
        if header.part_no != part_no {
            return Err(format!(
                "part header part_no {} does not match filename part-{part_no}.pgrc",
                header.part_no
            ));
        }
    }
    let tail = PartTail::decode_at_eof(bytes).map_err(err_text)?;
    let footer_off = to_usize(tail.footer_off, "footer offset")?;
    if footer_off < PART_HEADER_LEN {
        return Err(format!(
            "footer offset {footer_off} overlaps the part header"
        ));
    }
    let footer_end = footer_off
        .checked_add(FOOTER_FIXED_LEN)
        .ok_or_else(|| "footer offset overflow".to_string())?;
    if footer_end > bytes.len() {
        return Err(format!(
            "footer at {footer_off} (len {FOOTER_FIXED_LEN}) extends past file length {}",
            bytes.len()
        ));
    }
    let footer_slice = bytes
        .get(footer_off..footer_end)
        .ok_or_else(|| "footer out of bounds".to_string())?;
    let footer = FooterFixed::decode(footer_slice).map_err(err_text)?;
    if footer.part_no != header.part_no {
        return Err(format!(
            "header/footer part_no mismatch ({} vs {})",
            header.part_no, footer.part_no
        ));
    }
    if let Some(part_no) = part_no {
        if footer.part_no != part_no {
            return Err(format!(
                "footer part_no {} does not match filename part-{part_no}.pgrc",
                footer.part_no
            ));
        }
    }
    if footer.schema_fingerprint != header.schema_fingerprint {
        return Err("header/footer schema_fingerprint mismatch".to_string());
    }

    let st_off_u64 = footer.section_table_off;
    if st_off_u64 < PART_HEADER_LEN as u64 {
        return Err(format!(
            "section table offset {st_off_u64} overlaps the part header"
        ));
    }
    let st_len_u64 = (footer.section_count as u64)
        .checked_mul(SECTION_ENTRY_LEN as u64)
        .ok_or_else(|| "section table length overflow".to_string())?;
    let st_end_u64 = st_off_u64
        .checked_add(st_len_u64)
        .ok_or_else(|| "section table end overflow".to_string())?;
    if st_end_u64 > bytes.len() as u64 {
        return Err(format!(
            "section table range {st_off_u64}..{st_end_u64} past file length {}",
            bytes.len()
        ));
    }
    let st_off = to_usize(st_off_u64, "section table offset")?;
    let st_end = to_usize(st_end_u64, "section table end")?;
    let st_slice = bytes
        .get(st_off..st_end)
        .ok_or_else(|| "section table out of bounds".to_string())?;
    let computed_st_crc = crc32c(st_slice);
    if computed_st_crc != footer.section_table_crc {
        return Err(format!(
            "section table crc mismatch: stored {:08X} computed {:08X}",
            footer.section_table_crc, computed_st_crc
        ));
    }
    let mut cur = Cur::new(st_slice);
    let mut entries = Vec::new();
    for _ in 0..footer.section_count {
        let e = SectionEntry::decode(&mut cur).map_err(err_text)?;
        let _ = e.known_kind().map_err(err_text)?;
        entries.push(e);
    }

    let mut ranges: Vec<(u64, u64)> = Vec::with_capacity(entries.len() + 2);
    for (idx, e) in entries.iter().enumerate() {
        let end = e
            .off
            .checked_add(e.len)
            .ok_or_else(|| format!("section {idx} range overflow"))?;
        if e.off < PART_HEADER_LEN as u64 || end > bytes.len() as u64 {
            return Err(format!(
                "section {idx} (kind {}, attno {}, path_ord {}) range {}..{} outside file of {} bytes",
                e.kind,
                e.attno,
                e.path_ord,
                e.off,
                end,
                bytes.len()
            ));
        }
        let off = to_usize(e.off, "section offset")?;
        let end_usize = to_usize(end, "section end")?;
        let body = bytes
            .get(off..end_usize)
            .ok_or_else(|| format!("section {idx} out of bounds"))?;
        let computed = crc32c(body);
        if computed != e.crc {
            return Err(format!(
                "section {idx} (kind {}, attno {}, path_ord {}) crc mismatch at offset {off}: stored {:08X} computed {:08X}",
                e.kind, e.attno, e.path_ord, e.crc, computed
            ));
        }
        ranges.push((e.off, end));
    }
    ranges.push((st_off_u64, st_end_u64));
    ranges.push((footer_off as u64, footer_end as u64));
    let tail_off = bytes
        .len()
        .checked_sub(PART_TAIL_LEN)
        .ok_or_else(|| "part tail offset underflow".to_string())?;
    ranges.push((tail_off as u64, bytes.len() as u64));
    ranges.sort_unstable();
    for w in ranges.windows(2) {
        if w[1].0 < w[0].1 {
            return Err(format!(
                "overlapping part ranges {}..{} and {}..{}",
                w[0].0, w[0].1, w[1].0, w[1].1
            ));
        }
    }

    // StreamDir: validate stream entries and extent tables + each extent CRC.
    let stream_dir = entries
        .iter()
        .find(|e| e.kind == SectionKind::StreamDir.as_u16() && e.attno == 0 && e.path_ord == 0);
    match stream_dir {
        None => {
            if footer.stream_count != 0 {
                return Err(format!(
                    "footer stream_count {} without a StreamDir section",
                    footer.stream_count
                ));
            }
        }
        Some(e) => {
            let off = to_usize(e.off, "StreamDir offset")?;
            let end = to_usize(
                e.off
                    .checked_add(e.len)
                    .ok_or_else(|| "StreamDir end overflow".to_string())?,
                "StreamDir end",
            )?;
            let body = bytes
                .get(off..end)
                .ok_or_else(|| "StreamDir out of bounds".to_string())?;
            let entry_bytes = (footer.stream_count as usize)
                .checked_mul(STREAM_ENTRY_LEN)
                .ok_or_else(|| "StreamDir entry count overflow".to_string())?;
            if body.len() < entry_bytes {
                return Err(format!(
                    "StreamDir section of {} bytes is too short for {} stream entries ({} bytes)",
                    body.len(),
                    footer.stream_count,
                    entry_bytes
                ));
            }
            let mut c = Cur::new(body);
            let mut stream_entries = Vec::with_capacity(footer.stream_count as usize);
            for _ in 0..footer.stream_count {
                stream_entries.push(StreamEntry::decode(&mut c).map_err(err_text)?);
            }
            for (si, s) in stream_entries.iter().enumerate() {
                let eoff = to_usize(s.extent_table_off, "extent table offset")?;
                let count = s.extent_count as usize;
                let need = count
                    .checked_mul(EXTENT_RECORD_LEN)
                    .ok_or_else(|| "extent table length overflow".to_string())?;
                let eend = eoff
                    .checked_add(need)
                    .ok_or_else(|| "extent table end overflow".to_string())?;
                if eend > body.len() {
                    return Err(format!(
                        "stream {si} extent table {}..{} past StreamDir length {}",
                        eoff,
                        eend,
                        body.len()
                    ));
                }
                let etable = body
                    .get(eoff..eend)
                    .ok_or_else(|| "extent table out of bounds".to_string())?;
                let mut ec = Cur::new(etable);
                for ei in 0..count {
                    let rec = ExtentRecord::decode(&mut ec).map_err(err_text)?;
                    let foff = to_usize(rec.file_off, "extent file offset")?;
                    let flen = to_usize(rec.len, "extent length")?;
                    let fend = foff
                        .checked_add(flen)
                        .ok_or_else(|| format!("stream {si} extent {ei} file range overflow"))?;
                    if fend > bytes.len() {
                        return Err(format!(
                            "stream {si} extent {ei} range {foff}..{fend} past file length {}",
                            bytes.len()
                        ));
                    }
                    let slice = bytes
                        .get(foff..fend)
                        .ok_or_else(|| format!("stream {si} extent {ei} out of bounds"))?;
                    let computed = crc32c(slice);
                    if computed != rec.crc {
                        return Err(format!(
                            "stream {si} extent {ei} crc mismatch at offset {foff} len {flen}: stored {:08X} computed {:08X}",
                            rec.crc, computed
                        ));
                    }
                }
            }
        }
    }
    Ok(())
}

fn validate_sidecar(bytes: &[u8], expected: Option<(u32, SidecarKind, u64)>) -> Result<(), String> {
    let (h, payload) = SidecarFileHeader::validate_file(bytes).map_err(err_text)?;
    let kind = SidecarKind::from_u16(h.kind).map_err(err_text)?;
    if let Some((part_no, kind_expected, gen)) = expected {
        if h.kind != kind_expected.as_u16() {
            return Err(format!(
                "sidecar header kind {} does not match filename kind {} for part {part_no} gen {gen}",
                h.kind,
                kind_expected.as_u16()
            ));
        }
    }
    if h.pad != 0 {
        return Err(format!("sidecar header pad {} (expected 0)", h.pad));
    }
    match kind {
        SidecarKind::Dv => {
            let mut reader = DvReader::open(payload).map_err(err_text)?;
            while reader.next_block().map_err(err_text)?.is_some() {}
        }
        SidecarKind::Stats => {
            let _ = decode_stats_payload(payload).map_err(err_text)?;
        }
        SidecarKind::RowIdentMap => {
            let _ = rowmap::summary(payload).map_err(err_text)?;
        }
        SidecarKind::PredicateCache
        | SidecarKind::Memo
        | SidecarKind::Trgm
        | SidecarKind::Fp128
        | SidecarKind::RunReverse => {}
    }
    Ok(())
}

fn validate_sections(
    state: Option<&DirState>,
    expected_gen: Option<u64>,
    bytes: &[u8],
) -> Result<(), String> {
    let file = SectionsFile::parse(bytes.to_vec()).map_err(err_text)?;
    if let Some(gen) = expected_gen {
        if file.gen != gen {
            return Err(format!(
                "sections filename names generation {gen} but header.gen is {}",
                file.gen
            ));
        }
    }
    for i in 0..file.entries.len() {
        let _ = file.section(i).map_err(err_text)?;
    }
    if let (Some(state), Some(gen)) = (state, expected_gen) {
        if let Some(meta) = state.manifests.get(&gen) {
            if !file.names(&meta.manifest, meta.crc) {
                return Err(format!(
                    "sections-{gen}.pgrcx does not name manifest-{gen}.pgrcm (gen/fxid/manifest crc mismatch)"
                ));
            }
        }
    }
    Ok(())
}

fn validate_stats_run(
    state: Option<&DirState>,
    expected: Option<(u64, u32)>,
    bytes: &[u8],
) -> Result<(), String> {
    let sections =
        SectionsFile::parse_with(bytes.to_vec(), RUN_MAGIC, RUN_VERSION).map_err(err_text)?;
    for i in 0..sections.entries.len() {
        let _ = sections.section(i).map_err(err_text)?;
    }
    if let Some((gen, _)) = expected {
        if sections.gen != gen {
            return Err(format!(
                "stats run filename names generation {gen} but header.gen is {}",
                sections.gen
            ));
        }
    }
    let parts_idx = sections
        .find(SECTION_RUN_PARTS, 0)
        .ok_or_else(|| "stats run has no PARTS section".to_string())?;
    let parts = sections.section(parts_idx).map_err(err_text)?;
    if !parts.len().is_multiple_of(BANKSTATS_PARTIDENT_LEN) {
        return Err(format!(
            "stats run PARTS section length {} is not a multiple of {BANKSTATS_PARTIDENT_LEN}",
            parts.len()
        ));
    }
    let nparts = u32::try_from(parts.len() / BANKSTATS_PARTIDENT_LEN)
        .map_err(|_| "stats run part count overflows u32".to_string())?;
    let actual_crc = crc32c(bytes);
    let actual_len = bytes.len() as u64;
    if let (Some(state), Some((gen, seq))) = (state, expected) {
        if let Some(expected) = state.run_refs.get(&(gen, seq)) {
            if expected.len != actual_len {
                return Err(format!(
                    "stats run length {actual_len} does not match manifest RunRef length {}",
                    expected.len
                ));
            }
            if expected.crc != actual_crc {
                return Err(format!(
                    "stats run crc mismatch against manifest RunRef: file {actual_crc:08X} manifest {:08X}",
                    expected.crc
                ));
            }
            if expected.nparts != nparts {
                return Err(format!(
                    "stats run part count {nparts} does not match manifest RunRef nparts {}",
                    expected.nparts
                ));
            }
        }
    }
    let want = RunRef {
        gen: sections.gen,
        seq: expected.map_or(0, |(_, seq)| seq),
        nparts,
        len: actual_len,
        crc: actual_crc,
    };
    let run = RunFile::parse(bytes.to_vec(), &want).map_err(err_text)?;
    let _ = run.facts().map_err(err_text)?;
    let _ = run.answers().map_err(err_text)?;
    let _ = run.partext().map_err(err_text)?;
    Ok(())
}

fn validate_runrev(bytes: &[u8], expected_run_id: Option<u64>) -> Result<(), String> {
    if bytes.is_empty() || !bytes.len().is_multiple_of(RUNREV_PAGE) {
        return Err(format!(
            "run reverse length {} is not a positive multiple of {}",
            bytes.len(),
            RUNREV_PAGE
        ));
    }
    let p0 = bytes
        .get(..RUNREV_PAGE)
        .ok_or_else(|| "run reverse page 0 out of bounds".to_string())?;
    let header_end = SIDECAR_FILE_HEADER_LEN;
    let header_slice = p0
        .get(..header_end)
        .ok_or_else(|| "run reverse page 0 header out of bounds".to_string())?;
    let h = SidecarFileHeader::decode(header_slice).map_err(err_text)?;
    if h.kind != SidecarKind::RunReverse.as_u16() {
        return Err(format!(
            "run reverse page 0 header kind {} (expected RunReverse {})",
            h.kind,
            SidecarKind::RunReverse.as_u16()
        ));
    }
    if let Some(run_id) = expected_run_id {
        if h.key_fingerprint != run_id {
            return Err(format!(
                "run reverse header run id {} does not match filename runrev-{run_id}.pgrcv",
                h.key_fingerprint
            ));
        }
    }
    if h.part_uuid != [0u8; 16] {
        return Err("run reverse header part_uuid is not zero".to_string());
    }
    if h.payload_len != bytes.len() as u64 {
        return Err(format!(
            "run reverse header payload_len {} does not match file length {}",
            h.payload_len,
            bytes.len()
        ));
    }
    let pages = bytes.len() / RUNREV_PAGE;
    for no in 0..pages {
        let off = no * RUNREV_PAGE;
        let end = off + RUNREV_PAGE;
        let page = bytes
            .get(off..end)
            .ok_or_else(|| format!("run reverse page {no} out of bounds"))?;
        let boxed = page.to_vec().into_boxed_slice();
        Page::check(no as u64, boxed).map_err(err_text)?;
    }
    Ok(())
}

fn validate_bankstats(bytes: &[u8], expected_gen: Option<u64>) -> Result<(), String> {
    let (h, _parts, cols) = decode_meta(bytes).map_err(err_text)?;
    if let Some(gen) = expected_gen {
        if h.gen != gen {
            return Err(format!(
                "bankstats filename names generation {gen} but header.gen is {}",
                h.gen
            ));
        }
    }
    let meta_len = to_usize(h.meta_len, "bankstats meta_len")?;
    for (ci, entry) in cols.iter().enumerate() {
        let off = to_usize(entry.off, "bankstats column offset")?;
        let len = to_usize(entry.len, "bankstats column length")?;
        let end = off
            .checked_add(len)
            .ok_or_else(|| format!("bankstats column {ci} range overflow"))?;
        if off < meta_len || end > bytes.len() {
            return Err(format!(
                "bankstats column {ci} (attno {}) payload range {off}..{end} outside meta_len {meta_len} / file length {}",
                entry.attno,
                bytes.len()
            ));
        }
        let payload = bytes
            .get(off..end)
            .ok_or_else(|| format!("bankstats column {ci} payload out of bounds"))?;
        let _ = ColPayloadRef::new(entry, h.part_count, payload).map_err(err_text)?;
    }
    Ok(())
}

fn starts_with(bytes: &[u8], pat: &[u8]) -> bool {
    bytes.len() >= pat.len() && &bytes[..pat.len()] == pat
}

/// Validate an archived/spooled pgrcolumnar file image whose original table
/// file name is not known (`<segment>.<off>.pgrc`, spool LSN entries). The
/// kind is recognized from the format's own magic/header; anything that is
/// not a recognizable pgrcolumnar image is an error (archive/spool entries
/// must hold referenced columnar bytes). Read-only; never mutates.
pub(crate) fn validate_archived_content(bytes: &[u8]) -> Result<FileCheck, String> {
    if bytes.is_empty() {
        return Err("empty file (not a pgrcolumnar image)".to_string());
    }
    if starts_with(bytes, &crate::PGRC_V03_V1_MAGIC) {
        return Err(
            "pgrcolumnar v0.3 segment file (V1_MAGIC); v0.3 columnar data is not readable by this version and requires dump/restore with the v0.3 binary"
                .to_string(),
        );
    }
    if starts_with(bytes, &PART_MAGIC.to_le_bytes()) {
        validate_part(bytes, None)?;
        return Ok(FileCheck::Verified("part"));
    }
    if starts_with(bytes, &BANKSTATS_MAGIC.to_le_bytes()) {
        validate_bankstats(bytes, None)?;
        return Ok(FileCheck::Verified("bankstats"));
    }
    if starts_with(bytes, &RUN_MAGIC.to_le_bytes()) {
        validate_stats_run(None, None, bytes)?;
        return Ok(FileCheck::Verified("stats run"));
    }
    if starts_with(bytes, b"PRCS")
        && bytes
            .get(4..8)
            .is_some_and(|v| v == SECTIONS_VERSION.to_le_bytes())
    {
        validate_sections(None, None, bytes)?;
        return Ok(FileCheck::Verified("sections"));
    }
    if bytes.len() >= 20 && bytes[16..20] == CURRENT_MAGIC.to_le_bytes() {
        let _ = decode_current_pointer(bytes)?;
        return Ok(FileCheck::Verified("commit pointer"));
    }
    if starts_with(bytes, &SEGEXT_MAGIC.to_le_bytes()) {
        decode_segext(bytes).map_err(err_text)?;
        return Ok(FileCheck::Verified("segext"));
    }
    if bytes.len() == ROWID_FILE_LEN && bytes[8..12] == ROWID_FILE_MAGIC.to_le_bytes() {
        decode_rowid_file(bytes).map_err(err_text)?;
        return Ok(FileCheck::Verified("rowid"));
    }
    if bytes.len() >= 36 && bytes[32..36] == SIDECAR_MAGIC.to_le_bytes() {
        let header_slice = bytes
            .get(..SIDECAR_FILE_HEADER_LEN)
            .ok_or_else(|| format!("truncated sidecar header ({} bytes)", bytes.len()))?;
        let h = SidecarFileHeader::decode(header_slice).map_err(err_text)?;
        if h.kind == SidecarKind::RunReverse.as_u16() {
            validate_runrev(bytes, None)?;
            return Ok(FileCheck::Verified("run reverse"));
        }
        validate_sidecar(bytes, None)?;
        return Ok(FileCheck::Verified("sidecar"));
    }
    if bytes.len() >= 44 && bytes[40..44] == MANIFEST_MAGIC.to_le_bytes() {
        validate_manifest(None, None, bytes)?;
        return Ok(FileCheck::Verified("manifest"));
    }
    Err(format!(
        "unrecognized or truncated pgrcolumnar file content ({} bytes; no known part/manifest/sidecar/bankstats/sections/stats-run/runrev/rowid/segext/commit-pointer header)",
        bytes.len()
    ))
}

/// Validate a pending spool entry whose original table file name is known
/// from `pending-<spc>-<db>-<rel>-<file>`: use the name-driven validator when
/// it carries a completed format, and content sniffing for writer scratch
/// names (`tmp-*.pgrct`, staging names) that are referenced as complete files.
pub(crate) fn validate_named_archived_file(name: &str, bytes: &[u8]) -> Result<FileCheck, String> {
    match classify(name) {
        Some(FileClass::Tmp { .. })
        | Some(FileClass::CurrentTmp)
        | Some(FileClass::RunTmp(_, _))
        | Some(FileClass::BankStatsTmp(_)) => validate_archived_content(bytes),
        Some(FileClass::Current) => {
            let _ = decode_current_pointer(bytes)?;
            Ok(FileCheck::Verified("commit pointer"))
        }
        Some(_) => {
            let mut state = DirState::new();
            validate_file(&mut state, "", name, bytes)
        }
        None => validate_archived_content(bytes),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn stale_or_unknown_files_skip_without_failure() {
        let mut state = DirState::new();
        for (name, reason) in [
            ("tmp-1-2.pgrct", "writer scratch file"),
            ("CURRENT.tmp", "staging commit pointer"),
            ("srun-1-0.pgrcr.tmp", "staging stats run"),
            ("bankstats-1.pgrcbs.tmp", "staging bank stats plane"),
            ("notes.txt", "unrecognized auxiliary file"),
        ] {
            let r = validate_file(&mut state, "/nonexistent", name, b"garbage")
                .expect("skip must not fail");
            assert_eq!(r, FileCheck::Skipped(reason), "{name}");
        }
    }

    #[test]
    fn archived_content_rejects_unknown_and_empty_bytes() {
        for bytes in [
            b"".as_slice(),
            b"garbage".as_slice(),
            b"PGRC2FMT".as_slice(),
        ] {
            let r = validate_archived_content(bytes);
            assert!(r.is_err(), "{bytes:?}");
        }
        assert!(validate_named_archived_file("part-0.pgrc", b"garbage").is_err());
    }

    #[test]
    fn corrupt_completed_files_fail_with_context() {
        let mut state = DirState::new();
        for name in [
            "manifest-1.pgrcm",
            "part-0.pgrc",
            "CURRENT",
            "rowid",
            "segext",
            "sections-1.pgrcx",
            "part-0-stats-1.pgrcs",
            "part-0-rowmap-1.pgrcs",
            "bankstats-1.pgrcbs",
            "srun-1-0.pgrcr",
            "runrev-1.pgrcv",
        ] {
            let r = validate_file(&mut state, "/nonexistent", name, b"garbage");
            assert!(r.is_err(), "{name} must not validate as clean");
        }
    }
}
