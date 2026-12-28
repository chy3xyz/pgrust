//! pg_checksums CLI tests against synthetic clusters (`global/pg_control`,
//! relation files under `base/`, `global/` and `pg_tblspc/`) and page
//! checksums computed with the PostgreSQL 18 algorithm. Expected messages,
//! summary formatting, and exit codes follow the PostgreSQL 18.6 C reference
//! (`crates/postgres-18.6-reference/src/bin/pg_checksums/pg_checksums.c`).

use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::atomic::{AtomicUsize, Ordering};

use controldata_utils::{
    crc_of_image, ControlFileData, CATALOG_VERSION_NO, DB_IN_ARCHIVE_RECOVERY, DB_IN_PRODUCTION,
    DB_SHUTDOWNED, DB_SHUTDOWNED_IN_RECOVERY, OFFSETOF_CRC, PG_CONTROL_FILE_SIZE,
    PG_CONTROL_VERSION, SIZEOF_CONTROL_FILE_DATA,
};
use pgrc_format::bankstats::{build_image, ColInput, PartIdent};
use pgrc_format::facts::{FactsHeader, FactsImage};
use pgrc_format::geom::{band_count, granule_count, GranuleGrain};
use pgrc_format::manifest::{
    ext_records, stats_ref, with_stats_ref, CommitPointer, Manifest, ManifestHeader, PartRecord,
    COMMIT_POINTER_LEN, MANIFEST_MAGIC, MANIFEST_RESERVED_WALGEN, PART_FLAG_ROWMAP,
    PART_ROWMAP_FORM_SHIFT, PART_ROWMAP_GRANULES,
};
use pgrc_format::part::{
    FooterFixed, PartHeader, PartTail, SectionEntry, SectionKind, FOOTER_MAGIC,
};
use pgrc_format::rowid::{encode_rowid_file, encode_segext, ROWID_FIRST};
use pgrc_format::rowmap;
use pgrc_format::sections::{
    assemble, manifest_crc, SECTIONS_HEADER_LEN, SECTIONS_MAGIC, SECTIONS_VERSION,
    SECTION_ENTRY_LEN,
};
use pgrc_format::sidecar::{encode_stats_payload, SidecarFileHeader, SidecarKind, SIDECAR_MAGIC};
use pgrc_format::spool::{archive_name, masked_crc, parse_pending_name, pending_name, spool_name};
use pgrc_format::statsrun::{encode_run, RunImage, RunRef};
use pgrc_format::wal::{
    DirLoc, FileRefRec, SmallMasks, WalGen, WALGEN_FILE_NAME, XLOG_PGRC_FILE_REF,
    XLOG_PGRC_ROWID_RESERVE,
};
use pgrc_format::wire::crc32c;
use pgrc_format::FORMAT_VERSION;
use types_core::BLCKSZ;

const RELSEG_SIZE: u32 = 131072;
const TABLESPACE_VERSION_DIRECTORY: &str = "PG_18_202506291";

static NEXT_ID: AtomicUsize = AtomicUsize::new(0);

struct TempDir {
    path: PathBuf,
}

impl TempDir {
    fn new(label: &str) -> Self {
        let id = NEXT_ID.fetch_add(1, Ordering::Relaxed);
        let path = std::env::temp_dir().join(format!(
            "pg_checksums_{label}_{}_{}",
            std::process::id(),
            id
        ));
        let _ = std::fs::remove_dir_all(&path);
        std::fs::create_dir_all(path.join("global")).expect("create global");
        std::fs::create_dir_all(path.join("base")).expect("create base");
        std::fs::create_dir_all(path.join("pg_tblspc")).expect("create pg_tblspc");
        std::fs::create_dir_all(path.join("pg_wal")).expect("create pg_wal");
        TempDir { path }
    }

    fn path(&self) -> &Path {
        &self.path
    }

    fn path_str(&self) -> &str {
        self.path.to_str().expect("utf-8 temp path")
    }
}

impl Drop for TempDir {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.path);
    }
}

fn bin() -> &'static str {
    env!("CARGO_BIN_EXE_pg_checksums")
}

// Postgres page checksum (same C implementation as src/main.rs); integration
// tests keep an independent copy so valid/corrupt fixtures are built by the
// algorithm under test rather than by invoking the binary itself.
fn pg_checksum_page_ref(page: &[u8], blkno: u32) -> u16 {
    const N_SUMS: usize = 32;
    const FNV_PRIME: u32 = 16777619;
    const CHECKSUM_BASE_OFFSETS: [u32; N_SUMS] = [
        0x5B1F36E9, 0xB8525960, 0x02AB50AA, 0x1DE66D2A, 0x79FF467A, 0x9BB9F8A3, 0x217E7CD2,
        0x83E13D2C, 0xF8D4474F, 0xE39EB970, 0x42C6AE16, 0x993216FA, 0x7B093B5D, 0x98DAFF3C,
        0xF718902A, 0x0B1C9CDB, 0xE58F764B, 0x187636BC, 0x5D7B3BB1, 0xE73DE7DE, 0x92BEC979,
        0xCCA6C0B2, 0x304A0979, 0x85AA43D4, 0x783125BB, 0x6CA8EAA2, 0xE407EAC6, 0x4B5CFC3E,
        0x9FBF8C76, 0x15CA20BE, 0xF2CA9FD3, 0x959BD756,
    ];
    #[inline(always)]
    fn comp(sum: &mut u32, value: u32) {
        let tmp = *sum ^ value;
        *sum = tmp.wrapping_mul(FNV_PRIME) ^ (tmp >> 17);
    }
    assert_eq!(page.len(), BLCKSZ);
    let mut sums = CHECKSUM_BASE_OFFSETS;
    let rows = BLCKSZ / (4 * N_SUMS);
    for row in 0..rows {
        for (lane, sum) in sums.iter_mut().enumerate() {
            let off = (row * N_SUMS + lane) * 4;
            let v = if off == 8 {
                u32::from_ne_bytes([0, 0, page[10], page[11]])
            } else {
                u32::from_ne_bytes(page[off..off + 4].try_into().unwrap())
            };
            comp(sum, v);
        }
    }
    for _ in 0..2 {
        for sum in sums.iter_mut() {
            comp(sum, 0);
        }
    }
    let mut checksum: u32 = sums.into_iter().fold(0, |a, s| a ^ s);
    checksum ^= blkno;
    (checksum % 65535 + 1) as u16
}

fn sample_control_file(checksum_version: u32) -> ControlFileData {
    let mut cf = ControlFileData::ZEROED;
    cf.system_identifier = 0x1122_3344_5566_7788;
    cf.pg_control_version = PG_CONTROL_VERSION;
    cf.catalog_version_no = CATALOG_VERSION_NO;
    cf.state = DB_SHUTDOWNED;
    cf.blcksz = BLCKSZ as u32;
    cf.relseg_size = RELSEG_SIZE;
    cf.xlog_blcksz = BLCKSZ as u32;
    cf.xlog_seg_size = 16 * 1024 * 1024;
    cf.maxAlign = 8;
    cf.data_checksum_version = checksum_version;
    cf
}

fn write_control_file_data(dir: &Path, cf: &ControlFileData) {
    let mut image = cf.to_disk_bytes().to_vec();
    assert_eq!(image.len(), SIZEOF_CONTROL_FILE_DATA);
    let crc = crc_of_image(&image);
    image[OFFSETOF_CRC..OFFSETOF_CRC + 4].copy_from_slice(&crc.to_ne_bytes());
    let mut file = vec![0u8; PG_CONTROL_FILE_SIZE.max(image.len())];
    file[..image.len()].copy_from_slice(&image);
    std::fs::write(dir.join("global/pg_control"), file).expect("write pg_control");
}

fn write_control(dir: &Path, checksum_version: u32) {
    write_control_file_data(dir, &sample_control_file(checksum_version));
}

fn read_control(dir: &Path) -> (ControlFileData, bool) {
    let bytes = std::fs::read(dir.join("global/pg_control")).expect("read pg_control");
    let cf = ControlFileData::from_disk_bytes(&bytes);
    let crc_ok = crc_of_image(&bytes) == cf.crc;
    (cf, crc_ok)
}

fn make_page(blkno: u32, seed: u8) -> [u8; BLCKSZ] {
    let mut page = [0u8; BLCKSZ];
    page[12..14].copy_from_slice(&24u16.to_ne_bytes()); // pd_lower
    page[14..16].copy_from_slice(&(BLCKSZ as u16).to_ne_bytes()); // pd_upper != 0
    page[16..18].copy_from_slice(&(BLCKSZ as u16).to_ne_bytes()); // pd_special
    page[18..20].copy_from_slice(&0x2004u16.to_ne_bytes()); // pd_pagesize_version
    for (i, b) in page[24..512].iter_mut().enumerate() {
        *b = seed.wrapping_add(i as u8);
    }
    let csum = pg_checksum_page_ref(&page, blkno);
    page[8..10].copy_from_slice(&csum.to_ne_bytes());
    page
}

fn write_file(path: &Path, bytes: &[u8]) {
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent).expect("create parent");
    }
    std::fs::write(path, bytes).expect("write fixture file");
}

/// Minimal valid pgrcolumnar part: one Stats section carrying `body`, a
/// section table whose CRC is recorded in the footer, and header/footer/tail
/// magic+CRC fields matching the format crate.
fn minimal_pgrc_part(part_no: u32, relfilenumber: u64) -> (Vec<u8>, u64) {
    minimal_pgrc_part_with_body(part_no, relfilenumber, b"columnar-test-payload")
}

fn minimal_pgrc_part_with_body(part_no: u32, relfilenumber: u64, body: &[u8]) -> (Vec<u8>, u64) {
    let schema_fingerprint = 0x1122_3344_5566_7788u64;
    let header = PartHeader::new(part_no, schema_fingerprint, 1663, 5, relfilenumber);
    let mut out = Vec::new();
    header.encode_into(&mut out);
    assert_eq!(out.len(), pgrc_format::part::PART_HEADER_LEN);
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
    (out, footer_off)
}

fn sidecar_image(kind: SidecarKind, payload: &[u8], key_fingerprint: u64) -> Vec<u8> {
    let header = SidecarFileHeader {
        part_uuid: [0u8; 16],
        key_fingerprint,
        payload_len: payload.len() as u64,
        magic: SIDECAR_MAGIC,
        kind: kind.as_u16(),
        flags: 0,
        version: FORMAT_VERSION,
        pad: 0,
    };
    let mut out = Vec::new();
    header.encode_into(&mut out);
    out.extend_from_slice(payload);
    let crc = crc32c(&out);
    out.extend_from_slice(&crc.to_le_bytes());
    out
}

/// Write a complete valid minimal pgrcolumnar table directory and return
/// `(files_scanned, files_skipped)` that `pg_checksums --check` should report.
fn write_minimal_pgrc_dir(dir: &Path, relfilenumber: u64, with_run: bool) -> (i64, i64) {
    let schema_fingerprint = 0x1122_3344_5566_7788u64;
    let (part_bytes, footer_off) = minimal_pgrc_part(0, relfilenumber);
    let part_len = part_bytes.len() as u64;
    let rows = 1u64;
    let ident = PartIdent {
        part_no: 0,
        granule_count: granule_count(rows),
        band_count: band_count(rows),
        rows,
        footer_off,
    };

    let mut ext = Vec::new();
    if with_run {
        let facts = FactsImage {
            header: FactsHeader {
                gen: 1,
                publisher_fxid: 7,
                schema_fingerprint,
                rows,
                bytes: 64,
                granules: 1,
                parts: 1,
            },
            cols: Vec::new(),
        };
        let run_image = encode_run(&RunImage {
            gen: 1,
            publisher_fxid: 7,
            schema_fingerprint,
            parts: &[ident],
            facts: &facts,
            answers: &[],
            root: None,
            partext: &[],
        })
        .expect("encode stats run");
        let run_ref = RunRef::of(1, 0, 1, &run_image);
        write_file(&dir.join("srun-1-0.pgrcr"), &run_image);
        ext = with_stats_ref(&ext, Some(&run_ref)).expect("stats ref ext");
    }

    let header = ManifestHeader {
        gen: 1,
        prev_gen: 0,
        publisher_fxid: 7,
        relfilenumber,
        schema_fingerprint,
        magic: MANIFEST_MAGIC,
        format_version: FORMAT_VERSION,
        spc: 1663,
        db: 5,
        part_count: 1,
        next_part_no: 1,
        flags: 0,
        reserved: 0,
    };
    let part_record = PartRecord {
        rows,
        file_len: part_len,
        footer_off,
        dv_gen: 0,
        dv_len: 0,
        part_no: 0,
        flags: PART_FLAG_ROWMAP | (PART_ROWMAP_GRANULES << PART_ROWMAP_FORM_SHIFT),
        granule_count: granule_count(rows),
        band_count: band_count(rows),
        dv_crc: 0,
        granule_rows: 0,
    };
    let manifest = Manifest::new(header, vec![part_record]).with_ext(ext);
    let manifest_bytes = manifest.encode();
    assert!(ext_records(&manifest.ext).is_ok());
    assert!(stats_ref(&manifest).expect("stats_ref").is_some() == with_run);
    let mcrc = manifest_crc(&manifest_bytes);

    let current = CommitPointer::new(1, manifest_bytes.len() as u64, mcrc).encode();
    assert_eq!(current.len(), COMMIT_POINTER_LEN);

    let sections = assemble(&manifest, mcrc, &[]).expect("assemble sections");
    assert_eq!(
        &sections[..4],
        &SECTIONS_MAGIC.to_le_bytes(),
        "sections magic"
    );
    assert_eq!(
        &sections[4..8],
        &SECTIONS_VERSION.to_le_bytes(),
        "sections version"
    );
    let _ = (SECTIONS_HEADER_LEN, SECTION_ENTRY_LEN);

    let stats_payload = encode_stats_payload(&[]);
    let stats_sidecar = sidecar_image(SidecarKind::Stats, &stats_payload, 0);
    let rowmap_payload =
        rowmap::encode(&[ROWID_FIRST], rowmap::Opts::default()).expect("encode rowmap payload");
    let rowmap_sidecar = sidecar_image(SidecarKind::RowIdentMap, &rowmap_payload, 0);

    let bankstats = build_image(
        1,
        schema_fingerprint,
        &[ident],
        &[ColInput {
            attno: 1,
            stats_bodies: vec![b"stats-body"],
            digests: vec![None],
        }],
    )
    .expect("bankstats image");

    let files: Vec<(&str, Vec<u8>)> = vec![
        ("CURRENT", current.to_vec()),
        ("manifest-1.pgrcm", manifest_bytes),
        ("part-0.pgrc", part_bytes),
        ("sections-1.pgrcx", sections),
        ("bankstats-1.pgrcbs", bankstats),
        ("part-0-stats-1.pgrcs", stats_sidecar),
        ("part-0-rowmap-1.pgrcs", rowmap_sidecar),
        ("rowid", encode_rowid_file(ROWID_FIRST + 1).to_vec()),
        ("segext", encode_segext(&[]).expect("encode segext")),
    ];
    let mut scanned = files.len() as i64;
    for (name, bytes) in files {
        write_file(&dir.join(name), &bytes);
    }
    if with_run {
        scanned += 1;
    }
    (scanned, 0)
}

fn runrev_image(run_id: u64) -> Vec<u8> {
    let page_len = pgrc_format::runrev::PAGE;
    let mut page = vec![0u8; page_len];
    let header = SidecarFileHeader {
        part_uuid: [0u8; 16],
        key_fingerprint: run_id,
        payload_len: page_len as u64,
        magic: SIDECAR_MAGIC,
        kind: SidecarKind::RunReverse.as_u16(),
        flags: 0,
        version: FORMAT_VERSION,
        pad: 0,
    };
    let mut hb = Vec::new();
    header.encode_into(&mut hb);
    assert_eq!(hb.len(), pgrc_format::sidecar::SIDECAR_FILE_HEADER_LEN);
    page[..hb.len()].copy_from_slice(&hb);
    let mut crc_input = Vec::with_capacity(page_len - 4 + 8);
    crc_input.extend_from_slice(&page[..page_len - 4]);
    crc_input.extend_from_slice(&0u64.to_le_bytes());
    let crc = crc32c(&crc_input);
    page[page_len - 4..].copy_from_slice(&crc.to_le_bytes());
    page
}

fn copy_file_bytes(src: &Path) -> Vec<u8> {
    std::fs::read(src).expect("read fixture source file")
}

/// Copy every completed file of a minimal pgrcolumnar table directory into
/// `archive_dir` under valid `<24-hex-segment>.<8-hex-offset>.pgrc` archive
/// names, returning the archive file names written.
fn populate_archive_from_dir(source_dir: &Path, archive_dir: &Path, seg: &str) -> Vec<String> {
    let mut names: Vec<String> = std::fs::read_dir(source_dir)
        .expect("read source dir")
        .map(|e| e.expect("entry").file_name().to_string_lossy().into_owned())
        .collect();
    names.sort();
    let mut out = Vec::new();
    for (i, name) in names.iter().enumerate() {
        let archive_name = format!("{seg}.{:08X}.pgrc", 0x1000 + i * 0x100);
        let bytes = copy_file_bytes(&source_dir.join(name));
        write_file(&archive_dir.join(&archive_name), &bytes);
        out.push(archive_name);
    }
    out
}

// ---------------------------------------------------------------------------
// Minimal synthetic PG18 WAL segment builder for `--wal-dir` tests (same page
// layout/CRC framing as pg_waldump/tests/common, size 1 MB).
// ---------------------------------------------------------------------------

const T_WAL_SEG_SIZE: usize = 1024 * 1024;
const T_WAL_SEG_SIZE_U64: u64 = T_WAL_SEG_SIZE as u64;
const T_WAL_PAGE_SIZE: usize = 8192;
const T_REC_HDR: usize = 24;
const T_LONG_HDR: usize = 40;
const T_SHORT_HDR: usize = 24;
const T_SYS_ID: u64 = 0x1122_3344_5566_7788;
const T_XLOG_PAGE_MAGIC: u16 = 0xD118;
const T_XLP_FIRST_IS_CONTRECORD: u16 = 0x0001;
const T_XLP_LONG_HEADER: u16 = 0x0002;

struct TestWalSeg {
    base: u64,
    tli: u32,
    buf: Vec<u8>,
    insert: u64,
    prev: u64,
}

impl TestWalSeg {
    fn new(tli: u32, segno: u64) -> Self {
        let base = segno * T_WAL_SEG_SIZE_U64;
        let mut seg = TestWalSeg {
            base,
            tli,
            buf: vec![0u8; T_WAL_SEG_SIZE],
            insert: base,
            prev: 0,
        };
        seg.page_init(base, 0);
        seg.insert = base + T_LONG_HDR as u64;
        seg
    }

    fn off(&self, lsn: u64) -> usize {
        (lsn - self.base) as usize
    }

    fn header_size_at(lsn: u64) -> u64 {
        if lsn.is_multiple_of(T_WAL_SEG_SIZE_U64) {
            T_LONG_HDR as u64
        } else {
            T_SHORT_HDR as u64
        }
    }

    fn page_init(&mut self, pageaddr: u64, rem_len: u32) {
        let long = pageaddr.is_multiple_of(T_WAL_SEG_SIZE_U64);
        let mut info: u16 = 0;
        if long {
            info |= T_XLP_LONG_HEADER;
        }
        if rem_len > 0 {
            info |= T_XLP_FIRST_IS_CONTRECORD;
        }
        let o = self.off(pageaddr);
        self.buf[o..o + 2].copy_from_slice(&T_XLOG_PAGE_MAGIC.to_ne_bytes());
        self.buf[o + 2..o + 4].copy_from_slice(&info.to_ne_bytes());
        self.buf[o + 4..o + 8].copy_from_slice(&self.tli.to_ne_bytes());
        self.buf[o + 8..o + 16].copy_from_slice(&pageaddr.to_ne_bytes());
        self.buf[o + 16..o + 20].copy_from_slice(&rem_len.to_ne_bytes());
        if long {
            self.buf[o + 24..o + 32].copy_from_slice(&T_SYS_ID.to_ne_bytes());
            self.buf[o + 32..o + 36].copy_from_slice(&(T_WAL_SEG_SIZE as u32).to_ne_bytes());
            self.buf[o + 36..o + 40].copy_from_slice(&(T_WAL_PAGE_SIZE as u32).to_ne_bytes());
        }
    }

    fn append(&mut self, rmid: u8, info: u8, xid: u32, body: &[u8]) -> u64 {
        if self.insert.is_multiple_of(T_WAL_PAGE_SIZE as u64) {
            self.page_init(self.insert, 0);
            self.insert += Self::header_size_at(self.insert);
        }
        let start = self.insert;
        let tot_len = (T_REC_HDR + body.len()) as u32;
        let mut rec = Vec::with_capacity(tot_len as usize);
        rec.extend_from_slice(&tot_len.to_ne_bytes());
        rec.extend_from_slice(&xid.to_ne_bytes());
        rec.extend_from_slice(&self.prev.to_ne_bytes());
        rec.push(info);
        rec.push(rmid);
        rec.extend_from_slice(&[0u8, 0u8]);
        rec.extend_from_slice(&[0u8; 4]);
        rec.extend_from_slice(body);
        let mut crc = crc32c::CRC32C_INIT;
        crc = crc32c::pg_comp_crc32c(crc, &rec[T_REC_HDR..]);
        crc = crc32c::pg_comp_crc32c(crc, &rec[..20]);
        let crc = crc32c::fin_crc32c(crc);
        rec[20..24].copy_from_slice(&crc.to_ne_bytes());

        let mut pos = start;
        let mut written = 0usize;
        while written < rec.len() {
            if pos.is_multiple_of(T_WAL_PAGE_SIZE as u64) {
                self.page_init(pos, (rec.len() - written) as u32);
                pos += Self::header_size_at(pos);
            }
            let page_off = (pos % T_WAL_PAGE_SIZE as u64) as usize;
            let page_free = T_WAL_PAGE_SIZE - page_off;
            let take = page_free.min(rec.len() - written);
            let o = self.off(pos);
            self.buf[o..o + take].copy_from_slice(&rec[written..written + take]);
            pos += take as u64;
            written += take;
        }
        self.prev = start;
        self.insert = ((pos as usize + 7) & !7) as u64;
        start
    }

    fn bytes(&self) -> &[u8] {
        &self.buf
    }
}

fn wal_main_data_body(data: &[u8]) -> Vec<u8> {
    let mut b = Vec::new();
    if data.len() <= 255 {
        b.push(255);
        b.push(data.len() as u8);
    } else {
        b.push(254);
        b.extend_from_slice(&(data.len() as u32).to_ne_bytes());
    }
    b.extend_from_slice(data);
    b
}

fn test_seg_file_name(tli: u32, segno: u64) -> String {
    let per = 0x1_0000_0000u64 / T_WAL_SEG_SIZE_U64;
    format!("{tli:08X}{:08X}{:08X}", segno / per, segno % per)
}

const REF_DIR: DirLoc = DirLoc {
    spc: 1663,
    db: 5,
    relnumber: 16393,
};

fn test_ref_masks(len: usize) -> SmallMasks {
    assert!(len > 68);
    [(0, 64), ((len - 4) as u64, 4)]
}

/// Append a `pgrc` FILE_REF record for `file_bytes` to `seg` and return
/// `(record_lsn, encoded_file_ref_payload_crc)`.
fn append_ref_record(
    seg: &mut TestWalSeg,
    dir: DirLoc,
    name: &str,
    file_bytes: &[u8],
) -> (u64, u32) {
    let masks = test_ref_masks(file_bytes.len());
    let crc = masked_crc(file_bytes, &masks);
    let mut payload = Vec::new();
    FileRefRec {
        dir,
        name,
        len: file_bytes.len() as u64,
        crc,
        masks,
    }
    .encode(&mut payload)
    .expect("encode FILE_REF");
    let lsn = seg.append(
        150,
        XLOG_PGRC_FILE_REF | 0x01,
        7,
        &wal_main_data_body(&payload),
    );
    (lsn, crc)
}

fn write_wal_segment(wal_dir: &Path, tli: u32, segno: u64, seg: &TestWalSeg) -> String {
    let name = test_seg_file_name(tli, segno);
    write_file(&wal_dir.join(&name), seg.bytes());
    name
}

fn run(args: &[&str]) -> (String, String, i32) {
    run_with(args, None)
}

fn run_with(args: &[&str], pgdata: Option<&str>) -> (String, String, i32) {
    let mut cmd = Command::new(bin());
    cmd.args(args)
        .env_remove("PGDATA")
        .env("LC_ALL", "C")
        .env("TZ", "UTC");
    if let Some(d) = pgdata {
        cmd.env("PGDATA", d);
    }
    let out = cmd.output().expect("run pg_checksums");
    (
        String::from_utf8_lossy(&out.stdout).into_owned(),
        String::from_utf8_lossy(&out.stderr).into_owned(),
        out.status.code().expect("exit code"),
    )
}

fn snapshot_tree(root: &Path) -> Vec<(PathBuf, Vec<u8>)> {
    fn walk(base: &Path, dir: &Path, out: &mut Vec<(PathBuf, Vec<u8>)>) {
        let mut entries: Vec<_> = std::fs::read_dir(dir)
            .expect("read fixture dir")
            .map(|e| e.expect("entry").path())
            .collect();
        entries.sort();
        for p in entries {
            let meta = std::fs::symlink_metadata(&p).expect("lstat");
            if meta.is_dir() {
                walk(base, &p, out);
            } else if meta.is_file() {
                let rel = p.strip_prefix(base).expect("relative").to_path_buf();
                out.push((rel, std::fs::read(&p).expect("read file")));
            }
        }
    }
    let mut out = Vec::new();
    walk(root, root, &mut out);
    out
}

fn simple_valid_cluster(label: &str) -> TempDir {
    let dir = TempDir::new(label);
    write_control(dir.path(), 1);
    write_file(&dir.path().join("base/5/12345"), &make_page(0, 1));
    dir
}

#[test]
fn help_and_version_follow_c_early_options() {
    let help_expected = r#"pg_checksums enables, disables, or verifies data checksums in a PostgreSQL database cluster.

Usage:
  pg_checksums [OPTION]... [DATADIR]

Options:
 [-D, --pgdata=]DATADIR    data directory
  -c, --check              check data checksums (default)
  -d, --disable            disable data checksums
  -e, --enable             enable data checksums
  -f, --filenode=FILENODE  check only relation with specified filenode
      --pgrc-archive=DIR   check archived pgrcolumnar parts under DIR (repeatable)
      --pgrc-spool=DIR     check pgrcolumnar spool entries under DIR (repeatable)
      --wal-dir=DIR        bind pgrcolumnar archive/spool files to FILE_REF
                           WAL records under DIR (repeatable)
      --repair-walgen      rebuild missing/corrupt/stale WALGEN stamps only
                           when provably matching manifests/WAL (offline;
                           requires --wal-dir and a shut-down cluster)
  -N, --no-sync            do not wait for changes to be written safely to disk
  -P, --progress           show progress information
  -v, --verbose            output verbose messages
  -V, --version            output version information, then exit
  -?, --help               show this help, then exit

If no data directory (DATADIR) is specified, the environment variable PGDATA
is used. --check also validates PGDATA/pg_pgrc_spool when that directory exists;
--pgrc-archive/--pgrc-spool are read-only and only valid with --check;
--wal-dir is read-only with --check and is also accepted with --repair-walgen.

Report bugs to <pgsql-bugs@lists.postgresql.org>.
PostgreSQL home page: <https://www.postgresql.org/>
"#;
    for flag in ["--help", "-?"] {
        let (stdout, stderr, code) = run(&[flag, "ignored"]);
        assert_eq!(code, 0);
        assert_eq!(stderr, "");
        assert_eq!(stdout, help_expected, "{flag}");
    }
    for flag in ["--version", "-V"] {
        let (stdout, stderr, code) = run(&[flag, "ignored"]);
        assert_eq!(code, 0);
        assert_eq!(stderr, "");
        assert_eq!(stdout, "pg_checksums (PostgreSQL) 18.6 (pgrust)\n");
    }
    // Only argv[1] gets the early help/version treatment, like C.
    let (_, stderr, code) = run(&["-c", "--help"]);
    assert_eq!(code, 1);
    assert!(stderr.starts_with("pg_checksums: unrecognized option '--help'\n"));
    assert!(
        stderr.ends_with("pg_checksums: hint: Try \"pg_checksums --help\" for more information.\n")
    );
}

#[test]
fn missing_and_extra_arguments_fail_like_c() {
    let (stdout, stderr, code) = run(&[]);
    assert_eq!(code, 1);
    assert_eq!(stdout, "");
    assert_eq!(
        stderr,
        "pg_checksums: error: no data directory specified\n\
         pg_checksums: hint: Try \"pg_checksums --help\" for more information.\n"
    );

    for args in [
        vec!["/a", "/b"],
        vec!["-D", "/a", "/b"],
        vec!["--pgdata=/a", "/b"],
        vec!["/a", "--", "/b"],
    ] {
        let (stdout, stderr, code) = run(&args);
        assert_eq!(code, 1, "{args:?}");
        assert_eq!(stdout, "", "{args:?}");
        assert!(stderr.starts_with(
            "pg_checksums: error: too many command-line arguments (first is \"/b\")\n"
        ));
        assert!(stderr
            .ends_with("pg_checksums: hint: Try \"pg_checksums --help\" for more information.\n"));
    }
}

#[test]
fn bad_options_and_sync_method_errors() {
    for args in [vec!["-x"], vec!["--bogus"], vec!["foo", "--bogus"]] {
        let (stdout, stderr, code) = run(&args);
        assert_eq!(code, 1, "{args:?}");
        assert_eq!(stdout, "", "{args:?}");
        assert!(
            stderr.contains("invalid option -- 'x'")
                || stderr.contains("unrecognized option '--bogus'"),
            "{args:?}: {stderr}"
        );
        assert!(stderr
            .ends_with("pg_checksums: hint: Try \"pg_checksums --help\" for more information.\n"));
    }
    let (_, stderr, code) = run(&["-D"]);
    assert_eq!(code, 1);
    assert!(stderr.starts_with("pg_checksums: option requires an argument -- 'D'\n"));
    let (_, stderr, code) = run(&["--pgdata"]);
    assert_eq!(code, 1);
    assert!(stderr.starts_with("pg_checksums: option '--pgdata' requires an argument\n"));
    let (_, stderr, code) = run(&["--sync-method"]);
    assert_eq!(code, 1);
    assert!(stderr.starts_with("pg_checksums: option '--sync-method' requires an argument\n"));

    let (stdout, stderr, code) = run(&["--sync-method=bogus", "-D", "x"]);
    assert_eq!(code, 1);
    assert_eq!(stdout, "");
    assert_eq!(
        stderr,
        "pg_checksums: error: unrecognized sync method: bogus\n"
    );

    let (stdout, stderr, code) = run(&["--sync-method", "syncfs", "-D", "x"]);
    assert_eq!(code, 1);
    assert_eq!(stdout, "");
    assert_eq!(
        stderr,
        "pg_checksums: error: this build does not support sync method \"syncfs\"\n"
    );

    let (_, stderr, code) = run(&["--enable=1", "-D", "x"]);
    assert_eq!(code, 1);
    assert!(stderr.starts_with("pg_checksums: option '--enable' doesn't allow an argument\n"));
}

#[test]
fn filenode_option_validation_matches_c() {
    for (val, expected) in [
        (
            "foo",
            "pg_checksums: error: invalid value \"foo\" for option -f/--filenode\n",
        ),
        (
            "12x",
            "pg_checksums: error: invalid value \"12x\" for option -f/--filenode\n",
        ),
        (
            "-1",
            "pg_checksums: error: -f/--filenode must be in range 0..2147483647\n",
        ),
        (
            "2147483648",
            "pg_checksums: error: -f/--filenode must be in range 0..2147483647\n",
        ),
    ] {
        let (stdout, stderr, code) = run(&["-f", val, "-D", "x"]);
        assert_eq!(code, 1, "{val}");
        assert_eq!(stdout, "", "{val}");
        assert_eq!(stderr, expected, "{val}");
    }

    let dir = TempDir::new("filenode-mode");
    write_control(dir.path(), 0);
    for mode in ["--enable", "--disable"] {
        let (stdout, stderr, code) = run(&[mode, "--filenode=1234", "-D", dir.path_str()]);
        assert_eq!(code, 1, "{mode}");
        assert_eq!(stdout, "");
        assert_eq!(
            stderr,
            "pg_checksums: error: option -f/--filenode can only be used with --check\n\
             pg_checksums: hint: Try \"pg_checksums --help\" for more information.\n",
            "{mode}"
        );
    }
}

#[test]
fn control_file_errors_match_c() {
    let missing = TempDir::new("missing-control");
    std::fs::remove_file(missing.path().join("global/pg_control")).ok();
    let (stdout, stderr, code) = run(&[missing.path_str()]);
    assert_eq!(code, 1);
    assert_eq!(stdout, "");
    assert_eq!(
        stderr,
        format!(
            "pg_checksums: error: could not open file \"{}/global/pg_control\" for reading: No such file or directory\n",
            missing.path_str()
        )
    );

    let trunc = TempDir::new("trunc-control");
    write_file(&trunc.path().join("global/pg_control"), &[0u8; 100]);
    let (_, stderr, code) = run(&[trunc.path_str()]);
    assert_eq!(code, 1);
    assert_eq!(
        stderr,
        format!(
            "pg_checksums: error: could not read file \"{}/global/pg_control\": read 100 of 296\n",
            trunc.path_str()
        )
    );

    let crc = TempDir::new("crc-control");
    write_control(crc.path(), 1);
    let path = crc.path().join("global/pg_control");
    let mut bytes = std::fs::read(&path).expect("read control");
    bytes[0] ^= 0xFF;
    std::fs::write(&path, bytes).expect("write corrupt control");
    let (stdout, stderr, code) = run(&[crc.path_str()]);
    assert_eq!(code, 1);
    assert_eq!(stdout, "");
    assert_eq!(
        stderr,
        "pg_checksums: error: pg_control CRC value is incorrect\n"
    );

    let oldver = TempDir::new("old-control");
    let mut cf = sample_control_file(1);
    cf.pg_control_version = PG_CONTROL_VERSION - 1;
    write_control_file_data(oldver.path(), &cf);
    let (_, stderr, code) = run(&[oldver.path_str()]);
    assert_eq!(code, 1);
    assert_eq!(
        stderr,
        "pg_checksums: error: cluster is not compatible with this version of pg_checksums\n"
    );

    let blk = TempDir::new("blk-control");
    let mut cf = sample_control_file(1);
    cf.blcksz = 4096;
    write_control_file_data(blk.path(), &cf);
    let (_, stderr, code) = run(&[blk.path_str()]);
    assert_eq!(code, 1);
    assert_eq!(
        stderr,
        "pg_checksums: error: database cluster is not compatible\n\
         pg_checksums: detail: The database cluster was initialized with block size 4096, but pg_checksums was compiled with block size 8192.\n"
    );

    let running = TempDir::new("running-control");
    let mut cf = sample_control_file(1);
    cf.state = DB_IN_PRODUCTION;
    write_control_file_data(running.path(), &cf);
    let (_, stderr, code) = run(&[running.path_str()]);
    assert_eq!(code, 1);
    assert_eq!(stderr, "pg_checksums: error: cluster must be shut down\n");

    let disabled = TempDir::new("disabled-control");
    write_control(disabled.path(), 0);
    let (_, stderr, code) = run(&["--check", disabled.path_str()]);
    assert_eq!(code, 1);
    assert_eq!(
        stderr,
        "pg_checksums: error: data checksums are not enabled in cluster\n"
    );
    let (_, stderr, code) = run(&["--disable", disabled.path_str()]);
    assert_eq!(code, 1);
    assert_eq!(
        stderr,
        "pg_checksums: error: data checksums are already disabled in cluster\n"
    );
    let (stdout, stderr, code) = run(&["--enable", "--no-sync", disabled.path_str()]);
    assert_eq!(code, 0, "{stderr}");
    assert_eq!(stderr, "pg_checksums: updating control file\n");
    assert_eq!(stdout, "Checksum operation completed\nFiles scanned:   0\nBlocks scanned:  0\nFiles written:  0\nBlocks written: 0\nChecksums enabled in cluster\n");
    assert_eq!(read_control(disabled.path()).0.data_checksum_version, 1);

    let enabled = TempDir::new("enabled-control");
    write_control(enabled.path(), 1);
    let (_, stderr, code) = run(&["--enable", enabled.path_str()]);
    assert_eq!(code, 1);
    assert_eq!(
        stderr,
        "pg_checksums: error: data checksums are already enabled in cluster\n"
    );

    let recovery = TempDir::new("recovery-control");
    let mut cf = sample_control_file(1);
    cf.state = DB_SHUTDOWNED_IN_RECOVERY;
    write_control_file_data(recovery.path(), &cf);
    let (stdout, stderr, code) = run(&[recovery.path_str()]);
    assert_eq!(code, 0, "{stderr}");
    assert_eq!(stderr, "");
    assert!(stdout.contains("Checksum operation completed\n"));
}

#[test]
fn check_accepts_archive_recovery_state_read_only_but_mutating_modes_refuse() {
    let dir = TempDir::new("archive-recovery-control");
    let mut cf = sample_control_file(1);
    cf.state = DB_IN_ARCHIVE_RECOVERY;
    write_control_file_data(dir.path(), &cf);
    write_file(&dir.path().join("base/5/12345"), &make_page(0, 1));
    let before = snapshot_tree(dir.path());
    let warning = "pg_checksums: warning: cluster is in archive recovery state; running read-only --check on an offline (stopped/crashed) standby copy (all checks remain enabled, but interrupted recovery may leave torn pages)\n";
    let quoted = dir.path_str();
    for args in [vec!["--check", quoted], vec![quoted]] {
        let (stdout, stderr, code) = run(&args);
        assert_eq!(code, 0, "{stderr}");
        assert_eq!(stderr, warning);
        assert!(
            stdout.contains("Checksum operation completed\n"),
            "{stdout}"
        );
        assert!(stdout.contains("Bad checksums:  0\n"), "{stdout}");
    }
    assert_eq!(
        before,
        snapshot_tree(dir.path()),
        "archive-recovery check must be read-only"
    );

    let wal_dir = dir.path().join("pg_wal");
    let wal_dir_str = wal_dir.to_str().expect("wal dir");
    for (label, args) in [
        ("enable", vec!["--enable", "--no-sync", quoted]),
        ("disable", vec!["--disable", quoted]),
        (
            "repair-walgen",
            vec!["--repair-walgen", "--wal-dir", wal_dir_str, quoted],
        ),
    ] {
        let (_, stderr, code) = run(&args);
        assert_eq!(code, 1, "{label}: {stderr}");
        assert_eq!(
            stderr, "pg_checksums: error: cluster must be shut down\n",
            "{label}"
        );
        assert_eq!(
            before,
            snapshot_tree(dir.path()),
            "{label}: refused mode must not write"
        );
    }

    let mut running_cf = sample_control_file(1);
    running_cf.state = DB_IN_PRODUCTION;
    write_control_file_data(dir.path(), &running_cf);
    let (_, stderr, code) = run(&["--check", quoted]);
    assert_eq!(code, 1);
    assert_eq!(stderr, "pg_checksums: error: cluster must be shut down\n");
}

#[test]
fn check_valid_cluster_and_option_forms() {
    let dir = TempDir::new("valid");
    write_control(dir.path(), 1);
    write_file(
        &dir.path().join("base/5/12345"),
        &[make_page(0, 1), make_page(1, 2)].concat(),
    );
    // Segment suffix mixes segmentno * RELSEG_SIZE into the block number.
    write_file(
        &dir.path().join("global/12345.1"),
        &make_page(RELSEG_SIZE, 3),
    );
    // A new (uninitialized) page is skipped.
    write_file(&dir.path().join("base/5/12346"), &vec![0u8; BLCKSZ]);
    // Fork names parse filenode before '_' and segment after '.'.
    write_file(
        &dir.path().join("base/5/12347_fsm.1"),
        &make_page(RELSEG_SIZE, 4),
    );

    let expected = "Checksum operation completed\n\
                    Files scanned:   4\n\
                    Blocks scanned:  5\n\
                    Bad checksums:  0\n\
                    Data checksum version: 1\n";
    let path = dir.path_str();
    for args in [
        vec![path],
        vec!["-c", path],
        vec!["--check", path],
        vec!["-D", path],
        vec![&format!("-D{path}")],
        vec!["--pgdata", path],
        vec![&format!("--pgdata={path}")],
        vec!["--", path],
        vec!["--check", "--no-sync", "--sync-method=fsync", path],
        vec!["-cvN", path],
    ] {
        let args_ref: Vec<&str> = args.iter().map(|s| s.as_ref()).collect();
        let (stdout, stderr, code) = run(&args_ref);
        assert_eq!(code, 0, "{args:?}: {stderr}");
        assert_eq!(stdout, expected, "{args:?}");
        if args[0] == "-cvN" {
            // -cvN also enables verbose output.
            assert!(stderr.contains("pg_checksums: checksums verified in file "));
        } else {
            assert_eq!(stderr, "", "{args:?}");
        }
    }
    let (stdout, stderr, code) = run_with(&[], Some(path));
    assert_eq!(code, 0, "{stderr}");
    assert_eq!(stdout, expected);
    assert_eq!(stderr, "");
}

#[test]
fn check_skips_excluded_and_temp_files_and_counts_empty_files() {
    let dir = TempDir::new("skip");
    write_control(dir.path(), 1);
    write_file(&dir.path().join("base/5/12345"), &make_page(0, 9));
    // Junk in these paths must be ignored (excluded/temp/macOS files).
    for name in [
        "global/pg_filenode.map",
        "global/pg_internal.init",
        "global/pg_internal.init.123",
        "global/pg_internal.init.123.1",
        "global/PG_VERSION",
        "global/pgsql_tmp_123",
        "global/.DS_Store",
        "pg_tblspc/.DS_Store",
        "base/5/pgsql_tmp/1.1",
        "base/pgsql_tmp_9",
    ] {
        write_file(&dir.path().join(name), b"foo");
    }
    // Authorized (empty) relation file names are scanned but have no blocks.
    for name in [
        "global/99999",
        "global/99999.123",
        "global/99999_fsm",
        "global/99999_init",
        "global/99999_vm",
        "global/99999_init.123",
        "global/99999_fsm.123",
        "global/99999_vm.123",
    ] {
        write_file(&dir.path().join(name), b"");
    }
    let (stdout, stderr, code) = run(&["--check", dir.path_str()]);
    assert_eq!(code, 0, "{stderr}");
    assert_eq!(stderr, "");
    assert_eq!(
        stdout,
        "Checksum operation completed\n\
         Files scanned:   9\n\
         Blocks scanned:  1\n\
         Bad checksums:  0\n\
         Data checksum version: 1\n"
    );
}

#[test]
fn check_validates_and_enable_preserves_pgrcolumnar_table_directories() {
    let dir = TempDir::new("pgrc-check");
    write_control(dir.path(), 1);
    write_file(&dir.path().join("base/5/12345"), &make_page(0, 1));
    // A complete minimal pgrcolumnar table directory: manifest + CURRENT,
    // part, sections, bankstats, stats/rowmap sidecars, stats run, rowid,
    // segext. Every completed file must validate; none may be read as heap.
    let (n1, _) = write_minimal_pgrc_dir(&dir.path().join("base/5/pgrc_16393"), 16393, true);
    let (n2, _) = write_minimal_pgrc_dir(&dir.path().join("base/5/pgrc_t7_16394"), 16394, true);
    let expected_scanned = n1 + n2;

    let before = snapshot_tree(dir.path());
    let (stdout, stderr, code) = run(&["--check", dir.path_str()]);
    assert_eq!(code, 0, "{stderr}");
    assert_eq!(stderr, "");
    assert_eq!(
        stdout,
        format!(
            "Checksum operation completed\n\
             Files scanned:   1\n\
             Blocks scanned:  1\n\
             Columnar files scanned: {expected_scanned}\n\
             Columnar files skipped: 0\n\
             Bad checksums:  0\n\
             Bad columnar files: 0\n\
             Data checksum version: 1\n"
        )
    );
    assert_eq!(before, snapshot_tree(dir.path()));

    // --enable must skip pgrcolumnar files too: it rewrites only the heap
    // relation page and leaves the columnar directory byte-identical.
    let enable = TempDir::new("pgrc-enable");
    write_control(enable.path(), 0);
    let mut page = make_page(0, 17);
    page[8..10].copy_from_slice(&0u16.to_ne_bytes());
    write_file(&enable.path().join("base/5/12345"), &page);
    let (n, _) = write_minimal_pgrc_dir(&enable.path().join("base/5/pgrc_16393"), 16393, true);
    let pgrc_before: Vec<_> = snapshot_tree(enable.path())
        .into_iter()
        .filter(|(rel, _)| rel.to_string_lossy().starts_with("base/5/pgrc_"))
        .collect();
    assert!(!pgrc_before.is_empty());
    let (stdout, stderr, code) = run(&["--enable", "--no-sync", "--verbose", enable.path_str()]);
    assert_eq!(code, 0, "{stderr}");
    let rel = enable.path().join("base/5/12345");
    assert_eq!(
        stdout,
        "Checksum operation completed\n\
         Files scanned:   1\n\
         Blocks scanned:  1\n\
         Files written:  1\n\
         Blocks written: 1\n\
         Data checksum version: 1\n\
         Checksums enabled in cluster\n"
    );
    assert_eq!(
        stderr,
        format!(
            "pg_checksums: checksums enabled in file \"{}\"\n\
             pg_checksums: updating control file\n",
            rel.display()
        )
    );
    let pgrc_after: Vec<_> = snapshot_tree(enable.path())
        .into_iter()
        .filter(|(rel, _)| rel.to_string_lossy().starts_with("base/5/pgrc_"))
        .collect();
    assert_eq!(pgrc_before, pgrc_after);
    assert_eq!(read_control(enable.path()).0.data_checksum_version, 1);
    let (stdout, stderr, code) = run(&["--check", enable.path_str()]);
    assert_eq!(code, 0, "{stderr}");
    assert_eq!(stderr, "");
    assert_eq!(
        stdout,
        format!(
            "Checksum operation completed\n\
             Files scanned:   1\n\
             Blocks scanned:  1\n\
             Columnar files scanned: {n}\n\
             Columnar files skipped: 0\n\
             Bad checksums:  0\n\
             Bad columnar files: 0\n\
             Data checksum version: 1\n"
        )
    );
}

#[test]
fn check_skips_recognized_staging_and_unrecognized_auxiliary_columnar_files() {
    let dir = TempDir::new("pgrc-skip");
    write_control(dir.path(), 1);
    write_file(&dir.path().join("base/5/12345"), &make_page(0, 1));
    let (n, _) = write_minimal_pgrc_dir(&dir.path().join("base/5/pgrc_16393"), 16393, true);
    let skipped = [
        ("base/5/pgrc_16393/CURRENT.tmp", b"partial".as_slice()),
        ("base/5/pgrc_16393/tmp-7-1.pgrct", b"scratch".as_slice()),
        (
            "base/5/pgrc_16393/srun-2-0.pgrcr.tmp",
            b"partial".as_slice(),
        ),
        (
            "base/5/pgrc_16393/bankstats-2.pgrcbs.tmp",
            b"partial".as_slice(),
        ),
        ("base/5/pgrc_16393/notes.txt", b"aux".as_slice()),
    ];
    for (name, bytes) in skipped {
        write_file(&dir.path().join(name), bytes);
    }
    let nskipped = skipped.len() as i64;
    let (stdout, stderr, code) = run(&["--check", "--verbose", dir.path_str()]);
    assert_eq!(code, 0, "{stderr}");
    assert!(
        stdout.contains(&format!("Columnar files scanned: {n}\n")),
        "{stdout}"
    );
    assert!(
        stdout.contains(&format!("Columnar files skipped: {nskipped}\n")),
        "{stdout}"
    );
    assert!(stdout.contains("Bad columnar files: 0\n"), "{stdout}");
    assert!(stderr.contains("columnar file \""), "{stderr}");
    assert!(stderr.contains("skipped (writer scratch file)"), "{stderr}");
    assert!(
        stderr.contains("skipped (staging commit pointer)"),
        "{stderr}"
    );
    assert!(
        stderr.contains("skipped (unrecognized auxiliary file)"),
        "{stderr}"
    );
    assert!(stderr.contains("verified (manifest)"), "{stderr}");
    assert!(stderr.contains("verified (part)"), "{stderr}");
}

#[test]
fn corrupt_columnar_part_and_manifest_fail_with_clear_paths() {
    let dir = TempDir::new("pgrc-corrupt-part");
    write_control(dir.path(), 1);
    write_file(&dir.path().join("base/5/12345"), &make_page(0, 1));
    let (n, _) = write_minimal_pgrc_dir(&dir.path().join("base/5/pgrc_16393"), 16393, true);
    let part_path = dir.path().join("base/5/pgrc_16393/part-0.pgrc");
    let mut part = std::fs::read(&part_path).expect("read part");
    // Byte 64 is the first byte of section 0's body (past the 64-B header).
    part[64] ^= 0x40;
    std::fs::write(&part_path, &part).expect("write corrupt part");
    let before = snapshot_tree(dir.path());
    let (stdout, stderr, code) = run(&["--check", dir.path_str()]);
    assert_eq!(code, 1);
    assert!(
        stdout.contains(&format!("Columnar files scanned: {n}\n")),
        "{stdout}"
    );
    assert!(stdout.contains("Bad columnar files: 1\n"), "{stdout}");
    assert!(
        stderr.contains(&format!(
            "pg_checksums: error: columnar file \"{}\" failed integrity check:",
            part_path.display()
        )),
        "{stderr}"
    );
    assert!(stderr.contains("crc mismatch"), "{stderr}");
    assert_eq!(
        before,
        snapshot_tree(dir.path()),
        "--check must not modify files"
    );

    let dir = TempDir::new("pgrc-corrupt-manifest");
    write_control(dir.path(), 1);
    write_file(&dir.path().join("base/5/12345"), &make_page(0, 1));
    let (n, _) = write_minimal_pgrc_dir(&dir.path().join("base/5/pgrc_16393"), 16393, true);
    let manifest_path = dir.path().join("base/5/pgrc_16393/manifest-1.pgrcm");
    let mut manifest = std::fs::read(&manifest_path).expect("read manifest");
    let mid = manifest.len() - 8;
    manifest[mid] ^= 0x20;
    std::fs::write(&manifest_path, &manifest).expect("write corrupt manifest");
    let before = snapshot_tree(dir.path());
    let (stdout, stderr, code) = run(&["--check", dir.path_str()]);
    assert_eq!(code, 1);
    assert!(
        stdout.contains(&format!("Columnar files scanned: {n}\n")),
        "{stdout}"
    );
    assert!(stdout.contains("Bad columnar files: 1\n"), "{stdout}");
    assert!(
        stderr.contains(&format!(
            "pg_checksums: error: columnar file \"{}\" failed integrity check:",
            manifest_path.display()
        )),
        "{stderr}"
    );
    assert!(stderr.contains("Manifest"), "{stderr}");
    assert_eq!(
        before,
        snapshot_tree(dir.path()),
        "--check must not modify files"
    );
}

#[test]
fn v03_columnar_segment_magic_is_detected_and_refused() {
    const V1_MAGIC: [u8; 8] = 0x6362_7374_6f72_6531u64.to_le_bytes();
    let dir = TempDir::new("pgrc-v03");
    write_control(dir.path(), 1);
    write_file(&dir.path().join("base/5/12345"), &make_page(0, 1));
    let mut v03 = V1_MAGIC.to_vec();
    v03.resize(BLCKSZ, 0);
    let seg_path = dir.path().join("base/5/23456");
    write_file(&seg_path, &v03);
    let before = snapshot_tree(dir.path());
    let (stdout, stderr, code) = run(&["--check", dir.path_str()]);
    assert_eq!(code, 1);
    assert_eq!(
        stdout,
        "Checksum operation completed\n\
         Files scanned:   2\n\
         Blocks scanned:  1\n\
         Columnar files scanned: 1\n\
         Columnar files skipped: 0\n\
         Bad checksums:  0\n\
         Bad columnar files: 1\n\
         Data checksum version: 1\n"
    );
    assert_eq!(
        stderr,
        format!(
            "pg_checksums: error: file \"{}\" is a pgrcolumnar v0.3 segment file (V1_MAGIC); v0.3 columnar data is not readable by this version and requires dump/restore with the v0.3 binary\n",
            seg_path.display()
        )
    );
    assert_eq!(
        before,
        snapshot_tree(dir.path()),
        "--check must not modify files"
    );

    // --enable must refuse too, without updating the control file.
    let enable = TempDir::new("pgrc-v03-enable");
    write_control(enable.path(), 0);
    let seg = enable.path().join("base/5/23456");
    write_file(&seg, &v03);
    let (stdout, stderr, code) = run(&["--enable", "--no-sync", enable.path_str()]);
    assert_eq!(code, 1);
    assert_eq!(stdout, "");
    assert!(
        stderr.contains("is a pgrcolumnar v0.3 segment file (V1_MAGIC)"),
        "{stderr}"
    );
    assert_eq!(std::fs::read(&seg).expect("read v03 segment"), v03);
    assert_eq!(read_control(enable.path()).0.data_checksum_version, 0);
}

#[cfg(unix)]
#[test]
fn check_validates_pgrcolumnar_dirs_in_tablespaces() {
    let dir = TempDir::new("tablespace-pgrc");
    write_control(dir.path(), 1);
    write_file(&dir.path().join("base/5/12345"), &make_page(0, 1));
    write_file(
        &dir.path()
            .join("tsdata")
            .join(TABLESPACE_VERSION_DIRECTORY)
            .join("5/67890"),
        &make_page(0, 5),
    );
    let ts_dir = dir
        .path()
        .join("tsdata")
        .join(TABLESPACE_VERSION_DIRECTORY)
        .join("5");
    let (n1, _) = write_minimal_pgrc_dir(&ts_dir.join("pgrc_67891"), 67891, true);
    let (n2, _) = write_minimal_pgrc_dir(&ts_dir.join("pgrc_t3_67892"), 67892, true);
    let expected_scanned = n1 + n2;
    std::os::unix::fs::symlink(
        dir.path().join("tsdata"),
        dir.path().join("pg_tblspc/16385"),
    )
    .expect("symlink tablespace");
    let (stdout, stderr, code) = run(&["--check", dir.path_str()]);
    assert_eq!(code, 0, "{stderr}");
    assert_eq!(stderr, "");
    assert_eq!(
        stdout,
        format!(
            "Checksum operation completed\n\
             Files scanned:   2\n\
             Blocks scanned:  2\n\
             Columnar files scanned: {expected_scanned}\n\
             Columnar files skipped: 0\n\
             Bad checksums:  0\n\
             Bad columnar files: 0\n\
             Data checksum version: 1\n"
        )
    );
}

#[cfg(unix)]
#[test]
fn check_scans_tablespace_version_directory_only() {
    let dir = TempDir::new("tablespace");
    write_control(dir.path(), 1);
    write_file(&dir.path().join("base/5/12345"), &make_page(0, 1));
    // Tablespace target has the valid version directory plus a foreign one.
    write_file(
        &dir.path()
            .join("tsdata")
            .join(TABLESPACE_VERSION_DIRECTORY)
            .join("5/67890"),
        &make_page(0, 5),
    );
    write_file(&dir.path().join("tsdata/PG_99_999999991/foo"), b"123");
    std::os::unix::fs::symlink(
        dir.path().join("tsdata"),
        dir.path().join("pg_tblspc/16385"),
    )
    .expect("symlink tablespace");
    let (stdout, stderr, code) = run(&["--check", dir.path_str()]);
    assert_eq!(code, 0, "{stderr}");
    assert_eq!(stderr, "");
    assert_eq!(
        stdout,
        "Checksum operation completed\n\
         Files scanned:   2\n\
         Blocks scanned:  2\n\
         Bad checksums:  0\n\
         Data checksum version: 1\n"
    );
}

#[test]
fn corrupt_page_reports_exact_failure_and_check_is_read_only() {
    let dir = TempDir::new("corrupt");
    write_control(dir.path(), 1);
    let mut corrupt_page = make_page(1, 7);
    let stored = u16::from_ne_bytes([corrupt_page[8], corrupt_page[9]]);
    corrupt_page[100] ^= 0xFF;
    let calculated = pg_checksum_page_ref(&corrupt_page, 1);
    write_file(
        &dir.path().join("base/5/12345"),
        &[make_page(0, 6), corrupt_page].concat(),
    );

    let before = snapshot_tree(dir.path());
    let (stdout, stderr, code) = run(&["--check", dir.path_str()]);
    assert_eq!(code, 1);
    assert_eq!(
        stdout,
        "Checksum operation completed\n\
         Files scanned:   1\n\
         Blocks scanned:  2\n\
         Bad checksums:  1\n\
         Data checksum version: 1\n"
    );
    let file_path = dir.path().join("base/5/12345");
    assert_eq!(
        stderr,
        format!(
            "pg_checksums: error: checksum verification failed in file \"{}\", block 1: calculated checksum {calculated:X} but block contains {stored:X}\n",
            file_path.display()
        )
    );
    let after = snapshot_tree(dir.path());
    assert_eq!(before, after, "--check must not modify or create files");
}

#[test]
fn filenode_filter_limits_relation_check() {
    let dir = TempDir::new("filenode");
    write_control(dir.path(), 1);
    write_file(&dir.path().join("base/5/12345"), &make_page(0, 1));
    let mut bad = make_page(0, 2);
    bad[100] ^= 0x55;
    write_file(&dir.path().join("base/5/22222"), &bad);

    let (stdout, stderr, code) = run(&["--check", dir.path_str()]);
    assert_eq!(code, 1);
    assert_eq!(stderr.lines().count(), 1);
    assert!(stderr.contains("in file \"") && stderr.contains("base/5/22222\""));
    assert!(stdout.contains("Bad checksums:  1\n"));

    let expected_ok = "Checksum operation completed\n\
                       Files scanned:   1\n\
                       Blocks scanned:  1\n\
                       Bad checksums:  0\n\
                       Data checksum version: 1\n";
    for args in [
        vec!["--check", "--filenode=12345", dir.path_str()],
        vec!["--check", "-f", "12345", dir.path_str()],
        vec!["--check", "-f12345", dir.path_str()],
    ] {
        let (stdout, stderr, code) = run(&args);
        assert_eq!(code, 0, "{args:?}: {stderr}");
        assert_eq!(stderr, "", "{args:?}");
        assert_eq!(stdout, expected_ok, "{args:?}");
    }

    let (stdout, stderr, code) = run(&["--check", "-f", "22222", dir.path_str()]);
    assert_eq!(code, 1, "{stderr}");
    assert!(stderr.contains("checksum verification failed"));
    assert!(stdout.contains("Bad checksums:  1\n"));

    let (stdout, stderr, code) = run(&["--check", "--filenode", "99999", dir.path_str()]);
    assert_eq!(code, 0, "{stderr}");
    assert_eq!(stderr, "");
    assert_eq!(
        stdout,
        "Checksum operation completed\n\
         Files scanned:   0\n\
         Blocks scanned:  0\n\
         Bad checksums:  0\n\
         Data checksum version: 1\n"
    );
}

#[test]
fn filenode_filter_limits_columnar_directory_validation() {
    let dir = TempDir::new("filenode-pgrc");
    write_control(dir.path(), 1);
    write_file(&dir.path().join("base/5/12345"), &make_page(0, 1));
    let (n, _) = write_minimal_pgrc_dir(&dir.path().join("base/5/pgrc_12345"), 12345, true);
    // Corrupt the other table's part: selecting 12345 must not validate it.
    let _ = write_minimal_pgrc_dir(&dir.path().join("base/5/pgrc_23456"), 23456, true);
    let other = dir.path().join("base/5/pgrc_23456/part-0.pgrc");
    let mut bytes = std::fs::read(&other).expect("read other part");
    bytes[64] ^= 0x10;
    std::fs::write(&other, &bytes).expect("corrupt other part");
    let (stdout, stderr, code) = run(&["--check", "--filenode=12345", dir.path_str()]);
    assert_eq!(code, 0, "{stderr}");
    assert_eq!(stderr, "");
    assert_eq!(
        stdout,
        format!(
            "Checksum operation completed\n\
             Files scanned:   1\n\
             Blocks scanned:  1\n\
             Columnar files scanned: {n}\n\
             Columnar files skipped: 0\n\
             Bad checksums:  0\n\
             Bad columnar files: 0\n\
             Data checksum version: 1\n"
        )
    );
}

#[test]
fn short_files_and_invalid_segment_names_are_fatal() {
    let short = TempDir::new("short");
    write_control(short.path(), 1);
    write_file(&short.path().join("base/5/12345"), b"foo");
    let (stdout, stderr, code) = run(&["--check", short.path_str()]);
    assert_eq!(code, 1);
    assert_eq!(stdout, "");
    assert_eq!(
        stderr,
        format!(
            "pg_checksums: error: could not read block 0 in file \"{}/base/5/12345\": read 3 of 8192\n",
            short.path_str()
        )
    );

    let odd = TempDir::new("odd");
    write_control(odd.path(), 1);
    write_file(
        &odd.path().join("base/5/12345"),
        &[make_page(0, 1).as_slice(), b"abc"].concat(),
    );
    let (_, stderr, code) = run(&["--check", odd.path_str()]);
    assert_eq!(code, 1);
    assert_eq!(
        stderr,
        format!(
            "pg_checksums: error: could not read block 1 in file \"{}/base/5/12345\": read 3 of 8192\n",
            odd.path_str()
        )
    );

    for bad_name in ["global/99990.0", "global/99991.foo"] {
        let dir = TempDir::new("badseg");
        write_control(dir.path(), 1);
        write_file(&dir.path().join(bad_name), b"foo");
        let (stdout, stderr, code) = run(&["--check", dir.path_str()]);
        assert_eq!(code, 1, "{bad_name}");
        assert_eq!(stdout, "", "{bad_name}");
        assert_eq!(
            stderr,
            format!(
                "pg_checksums: error: invalid segment number 0 in file name \"{}/{bad_name}\"\n",
                dir.path_str()
            ),
            "{bad_name}"
        );
    }
}

#[test]
fn missing_cluster_directories_are_reported() {
    let dir = TempDir::new("missing-base");
    write_control(dir.path(), 1);
    std::fs::remove_dir_all(dir.path().join("base")).expect("remove base");
    let (_, stderr, code) = run(&["--check", dir.path_str()]);
    assert_eq!(code, 1);
    assert_eq!(
        stderr,
        format!(
            "pg_checksums: error: could not open directory \"{}/base\": No such file or directory\n",
            dir.path_str()
        )
    );

    let dir = TempDir::new("missing-tblspc");
    write_control(dir.path(), 1);
    std::fs::remove_dir_all(dir.path().join("pg_tblspc")).expect("remove pg_tblspc");
    let (_, stderr, code) = run(&["--check", dir.path_str()]);
    assert_eq!(code, 1);
    assert_eq!(
        stderr,
        format!(
            "pg_checksums: error: could not open directory \"{}/pg_tblspc\": No such file or directory\n",
            dir.path_str()
        )
    );
}

#[test]
fn verbose_and_progress_output() {
    let dir = TempDir::new("verbose");
    write_control(dir.path(), 1);
    let rel = dir.path().join("base/5/12345");
    write_file(&rel, &make_page(0, 1));
    let (stdout, stderr, code) = run(&["--check", "--verbose", dir.path_str()]);
    assert_eq!(code, 0, "{stderr}");
    assert!(stdout.starts_with("Checksum operation completed\n"));
    assert_eq!(
        stderr,
        format!(
            "pg_checksums: checksums verified in file \"{}\"\n",
            rel.display()
        )
    );

    let (stdout, stderr, code) = run(&["--check", "--progress", dir.path_str()]);
    assert_eq!(code, 0, "{stderr}");
    assert!(stdout.starts_with("Checksum operation completed\n"));
    assert!(stderr.contains("0/0 MB (100%) computed\n"), "{stderr:?}");
    assert!(stderr.ends_with(" computed\n"), "{stderr:?}");
}

#[test]
fn enable_rewrites_checksums_and_updates_control_file() {
    let dir = TempDir::new("enable");
    write_control(dir.path(), 0);
    // Page 0 has an initialized header with wrong checksum (zero), page 1 is
    // already valid, page 2 is new (pd_upper == 0) and must stay untouched.
    let mut page0 = make_page(0, 11);
    page0[8..10].copy_from_slice(&0u16.to_ne_bytes());
    let valid1 = make_page(1, 12);
    let new_page = [0u8; BLCKSZ];
    write_file(
        &dir.path().join("base/5/12345"),
        &[page0.as_slice(), valid1.as_slice(), new_page.as_slice()].concat(),
    );

    let (stdout, stderr, code) = run(&["--enable", "--no-sync", "--verbose", dir.path_str()]);
    assert_eq!(code, 0, "{stderr}");
    assert_eq!(
        stdout,
        "Checksum operation completed\n\
         Files scanned:   1\n\
         Blocks scanned:  3\n\
         Files written:  1\n\
         Blocks written: 1\n\
         Data checksum version: 1\n\
         Checksums enabled in cluster\n"
    );
    assert_eq!(
        stderr,
        format!(
            "pg_checksums: checksums enabled in file \"{}\"\n\
             pg_checksums: updating control file\n",
            dir.path().join("base/5/12345").display()
        )
    );

    let (cf, crc_ok) = read_control(dir.path());
    assert!(crc_ok);
    assert_eq!(cf.data_checksum_version, 1);
    assert_eq!(cf.pg_control_version, PG_CONTROL_VERSION);
    assert_eq!(cf.blcksz, BLCKSZ as u32);

    let bytes = std::fs::read(dir.path().join("base/5/12345")).expect("read rewritten file");
    assert_eq!(bytes.len(), 3 * BLCKSZ);
    let rewritten0 = &bytes[..BLCKSZ];
    assert_eq!(
        u16::from_ne_bytes([rewritten0[8], rewritten0[9]]),
        pg_checksum_page_ref(rewritten0, 0)
    );
    let untouched1 = &bytes[BLCKSZ..2 * BLCKSZ];
    assert_eq!(untouched1, &valid1[..]);
    assert_eq!(&bytes[2 * BLCKSZ..], &new_page[..]);

    // Check now passes, and enabling again fails without modifying anything.
    let (stdout, stderr, code) = run(&["--check", dir.path_str()]);
    assert_eq!(code, 0, "{stderr}");
    assert_eq!(stderr, "");
    assert_eq!(
        stdout,
        "Checksum operation completed\n\
         Files scanned:   1\n\
         Blocks scanned:  3\n\
         Bad checksums:  0\n\
         Data checksum version: 1\n"
    );
    let before = snapshot_tree(dir.path());
    let (_, stderr, code) = run(&["--enable", "--no-sync", dir.path_str()]);
    assert_eq!(code, 1);
    assert_eq!(
        stderr,
        "pg_checksums: error: data checksums are already enabled in cluster\n"
    );
    assert_eq!(before, snapshot_tree(dir.path()));
}

#[test]
fn enable_default_sync_runs_and_logs() {
    let dir = TempDir::new("enable-sync");
    write_control(dir.path(), 0);
    let mut page = make_page(0, 21);
    page[8..10].copy_from_slice(&0u16.to_ne_bytes());
    write_file(&dir.path().join("base/5/12345"), &page);
    let (stdout, stderr, code) = run(&["--enable", dir.path_str()]);
    assert_eq!(code, 0, "{stderr}");
    assert_eq!(
        stderr,
        "pg_checksums: syncing data directory\n\
         pg_checksums: updating control file\n"
    );
    assert!(stdout.ends_with("Checksums enabled in cluster\n"));
    assert_eq!(read_control(dir.path()).0.data_checksum_version, 1);
}

#[test]
fn disabled_mode_updates_only_control_and_keeps_pages() {
    let dir = TempDir::new("disable");
    write_control(dir.path(), 1);
    let page = make_page(0, 31);
    let rel = dir.path().join("base/5/12345");
    write_file(&rel, &page);

    let (stdout, stderr, code) = run(&["--disable", "--no-sync", "--verbose", dir.path_str()]);
    assert_eq!(code, 0, "{stderr}");
    assert_eq!(
        stdout,
        "Data checksum version: 0\n\
         Checksums disabled in cluster\n"
    );
    assert_eq!(stderr, "pg_checksums: updating control file\n");
    assert_eq!(std::fs::read(&rel).expect("read relation"), page);
    let (cf, crc_ok) = read_control(dir.path());
    assert!(crc_ok);
    assert_eq!(cf.data_checksum_version, 0);

    let before = snapshot_tree(dir.path());
    let (_, stderr, code) = run(&["--disable", "--no-sync", dir.path_str()]);
    assert_eq!(code, 1);
    assert_eq!(
        stderr,
        "pg_checksums: error: data checksums are already disabled in cluster\n"
    );
    assert_eq!(before, snapshot_tree(dir.path()));

    let (_, stderr, code) = run(&["--check", dir.path_str()]);
    assert_eq!(code, 1);
    assert_eq!(
        stderr,
        "pg_checksums: error: data checksums are not enabled in cluster\n"
    );
}

#[test]
fn enable_failure_on_short_file_leaves_control_unchanged() {
    let dir = TempDir::new("enable-short");
    write_control(dir.path(), 0);
    write_file(&dir.path().join("base/5/12345"), b"foo");
    let (stdout, stderr, code) = run(&["--enable", "--no-sync", dir.path_str()]);
    assert_eq!(code, 1);
    assert_eq!(stdout, "");
    assert_eq!(
        stderr,
        format!(
            "pg_checksums: error: could not read block 0 in file \"{}/base/5/12345\": read 3 of 8192\n",
            dir.path_str()
        )
    );
    let (cf, crc_ok) = read_control(dir.path());
    assert!(crc_ok);
    assert_eq!(cf.data_checksum_version, 0);
}

/// Cross-check stdout/stderr/exit codes against an official pg_checksums when
/// PG_CHECKSUMS_OFFICIAL points at one (manual validation helper; no-op in CI
/// when the variable is unset).
#[test]
fn matches_official_pg_checksums_when_configured() {
    let Ok(official) = std::env::var("PG_CHECKSUMS_OFFICIAL") else {
        return;
    };
    if !Path::new(&official).is_file() {
        return;
    }
    let run_official = |args: &[&str]| -> (String, String, i32) {
        let out = Command::new(&official)
            .args(args)
            .env_remove("PGDATA")
            .env("LC_ALL", "C")
            .output()
            .expect("run official pg_checksums");
        (
            String::from_utf8_lossy(&out.stdout).into_owned(),
            String::from_utf8_lossy(&out.stderr).into_owned(),
            out.status.code().expect("exit code"),
        )
    };

    // Read-only check of a valid cluster on the exact same fixture.
    let valid = simple_valid_cluster("official-valid");
    let args = ["--check", valid.path_str()];
    let ours = run(&args);
    let theirs = run_official(&args);
    assert_eq!(ours, theirs, "valid --check differs from official");

    // Corrupt page diagnostics (same fixture path so stderr paths match).
    let corrupt = TempDir::new("official-corrupt");
    write_control(corrupt.path(), 1);
    let mut page = make_page(0, 41);
    page[100] ^= 0x77;
    write_file(&corrupt.path().join("base/5/12345"), &page);
    let args = ["--check", corrupt.path_str()];
    let ours = run(&args);
    let theirs = run_official(&args);
    assert_eq!(ours, theirs, "corrupt --check differs from official");

    // Mutating modes: compare output/exit + resulting control/pages on separate
    // but identical fixtures.
    let make_disabled = |label: &str| -> TempDir {
        let d = TempDir::new(label);
        write_control(d.path(), 0);
        let mut p = make_page(0, 42);
        p[8..10].copy_from_slice(&0u16.to_ne_bytes());
        write_file(&d.path().join("base/5/12345"), &p);
        d
    };
    let ours_dir = make_disabled("official-enable-ours");
    let theirs_dir = make_disabled("official-enable-theirs");
    let a = ["--enable", "--no-sync", "--verbose", ours_dir.path_str()];
    let b = ["--enable", "--no-sync", "--verbose", theirs_dir.path_str()];
    let ours = run(&a);
    let theirs = run_official(&b);
    assert_eq!(ours.2, theirs.2, "enable exit differs");
    assert_eq!(ours.0, theirs.0, "enable stdout differs");
    // Verbose stderr includes the differing fixture path; normalize it.
    assert_eq!(
        ours.1.replace(ours_dir.path_str(), "<D>"),
        theirs.1.replace(theirs_dir.path_str(), "<D>"),
        "enable stderr differs"
    );
    assert_eq!(
        read_control(ours_dir.path()).0.data_checksum_version,
        read_control(theirs_dir.path()).0.data_checksum_version
    );
    assert_eq!(
        std::fs::read(ours_dir.path().join("base/5/12345")).expect("ours page"),
        std::fs::read(theirs_dir.path().join("base/5/12345")).expect("theirs page"),
        "enable rewritten pages differ"
    );

    let ours_dir = make_disabled("official-disable-ours");
    write_control(ours_dir.path(), 1);
    let theirs_dir = make_disabled("official-disable-theirs");
    write_control(theirs_dir.path(), 1);
    let a = ["--disable", "--no-sync", "--verbose", ours_dir.path_str()];
    let b = ["--disable", "--no-sync", "--verbose", theirs_dir.path_str()];
    let ours = run(&a);
    let theirs = run_official(&b);
    assert_eq!(ours.2, theirs.2, "disable exit differs");
    assert_eq!(ours.0, theirs.0, "disable stdout differs");
    assert_eq!(ours.1, theirs.1, "disable stderr differs");
    assert_eq!(
        read_control(ours_dir.path()).0.data_checksum_version,
        read_control(theirs_dir.path()).0.data_checksum_version
    );
}

#[test]
fn pgrc_archive_and_spool_options_validate() {
    for (flag, opt) in [
        ("--pgrc-archive", "--pgrc-archive"),
        ("--pgrc-spool", "--pgrc-spool"),
        ("--wal-dir", "--wal-dir"),
    ] {
        let (stdout, stderr, code) = run(&[flag]);
        assert_eq!(code, 1, "{flag}");
        assert_eq!(stdout, "", "{flag}");
        assert!(
            stderr.starts_with(&format!(
                "pg_checksums: option '{opt}' requires an argument\n"
            )),
            "{flag}: {stderr}"
        );
    }
    for mode in ["--enable", "--disable"] {
        for opt in [
            "--pgrc-archive=/tmp/archive",
            "--pgrc-spool=/tmp/spool",
            "--wal-dir=/tmp/wal",
        ] {
            let (stdout, stderr, code) = run(&[mode, opt, "-D", "x"]);
            assert_eq!(code, 1, "{mode} {opt}");
            assert_eq!(stdout, "", "{mode} {opt}");
            let name = opt.split('=').next().unwrap_or(opt);
            let with = if name == "--wal-dir" {
                "--check or --repair-walgen"
            } else {
                "--check"
            };
            assert_eq!(
                stderr,
                format!(
                    "pg_checksums: error: option {name} can only be used with {with}\n\
                     pg_checksums: hint: Try \"pg_checksums --help\" for more information.\n"
                ),
                "{mode} {opt}"
            );
        }
    }
    // --repair-walgen requires --wal-dir; archive/spool remain --check-only.
    let (stdout, stderr, code) = run(&["--repair-walgen", "-D", "x"]);
    assert_eq!(code, 1);
    assert_eq!(stdout, "");
    assert!(
        stderr.contains("option --repair-walgen requires at least one --wal-dir=DIR"),
        "{stderr}"
    );
    for opt in ["--pgrc-archive=/tmp/archive", "--pgrc-spool=/tmp/spool"] {
        let (stdout, stderr, code) =
            run(&["--repair-walgen", opt, "--wal-dir=/tmp/wal", "-D", "x"]);
        assert_eq!(code, 1, "{opt}");
        assert_eq!(stdout, "", "{opt}");
        let name = opt.split('=').next().unwrap_or(opt);
        assert_eq!(
            stderr,
            format!(
                "pg_checksums: error: option {name} can only be used with --check\n\
                 pg_checksums: hint: Try \"pg_checksums --help\" for more information.\n"
            ),
            "{opt}"
        );
    }
    let dir = simple_valid_cluster("pgrc-archive-missing");
    for opt in [
        format!("{}/no-such-archive", dir.path_str()),
        format!("{}/no-such-spool", dir.path_str()),
        format!("{}/no-such-wal", dir.path_str()),
    ] {
        let flag = if opt.contains("archive") {
            "--pgrc-archive"
        } else if opt.contains("spool") {
            "--pgrc-spool"
        } else {
            "--wal-dir"
        };
        let (stdout, stderr, code) = run(&["--check", flag, &opt, dir.path_str()]);
        assert_eq!(code, 1, "{opt}");
        assert_eq!(stdout, "", "{opt}");
        assert!(
            stderr.starts_with(&format!(
                "pg_checksums: error: could not open directory \"{opt}\": No such file or directory\n"
            )),
            "{opt}: {stderr}"
        );
    }
    // An existing but empty WAL directory is rejected explicitly.
    let empty_wal = dir.path().join("empty_wal");
    std::fs::create_dir_all(&empty_wal).expect("create empty wal dir");
    let empty_wal_str = empty_wal.to_str().expect("empty wal path");
    let (stdout, stderr, code) = run(&["--check", "--wal-dir", empty_wal_str, dir.path_str()]);
    assert_eq!(code, 1);
    assert_eq!(stdout, "");
    assert_eq!(
        stderr,
        format!(
            "pg_checksums: error: could not find any WAL segment file in directory \"{empty_wal_str}\"\n"
        )
    );
}

#[test]
fn check_validates_archived_parts_and_skips_non_columnar_files() {
    let dir = simple_valid_cluster("pgrc-archive-clean");
    let (n, _) = write_minimal_pgrc_dir(&dir.path().join("base/5/pgrc_16393"), 16393, true);
    let archive = dir.path().join("wal_archive");
    let seg = "000000010000000000000001";
    let mut archive_names =
        populate_archive_from_dir(&dir.path().join("base/5/pgrc_16393"), &archive, seg);
    // Non-columnar files in the archive directory must be ignored (no false failures).
    write_file(
        &archive.join("000000010000000000000001"),
        b"WAL segment bytes",
    );
    write_file(
        &archive.join("00000002.history"),
        b"1\t0/0\tno recovery target\n",
    );
    write_file(
        &archive.join("000000010000000000000001.00000028.backup"),
        b"backup",
    );
    write_file(&archive.join("notes.txt"), b"not columnar");
    write_file(&archive.join(".DS_Store"), b"mac");
    // A nested archive subdirectory is scanned too.
    let nested = archive.join("sub");
    std::fs::create_dir_all(&nested).expect("nested archive dir");
    write_file(
        &nested.join(format!("{seg}.0000A000.pgrc")),
        &copy_file_bytes(&dir.path().join("base/5/pgrc_16393/part-0.pgrc")),
    );
    archive_names.push(format!("sub/{seg}.0000A000.pgrc"));
    let expected_archive = archive_names.len() as i64;
    let before = snapshot_tree(dir.path());
    let (stdout, stderr, code) = run(&[
        "--check",
        "--verbose",
        "--pgrc-archive",
        archive.to_str().expect("archive path"),
        dir.path_str(),
    ]);
    assert_eq!(code, 0, "{stderr}");
    assert_eq!(
        stdout,
        format!(
            "Checksum operation completed\n\
             Files scanned:   1\n\
             Blocks scanned:  1\n\
             Columnar files scanned: {n}\n\
             Columnar files skipped: 0\n\
             Columnar archive files scanned: {expected_archive}\n\
             Columnar archive files skipped: 0\n\
             Columnar table manifest bindings: 1\n\
             Columnar archive manifest bindings: {expected_archive}\n\
             Bad checksums:  0\n\
             Bad columnar files: 0\n\
             Bad columnar archive files: 0\n\
             Bad columnar manifest bindings: 0\n\
             Data checksum version: 1\n"
        )
    );
    for kind in [
        "commit pointer",
        "manifest",
        "part",
        "sections",
        "sidecar",
        "bankstats",
        "stats run",
        "rowid",
        "segext",
    ] {
        assert!(
            stderr.contains(&format!("verified ({kind})")),
            "missing {kind}: {stderr}"
        );
    }
    assert!(!stderr.contains("notes.txt"), "{stderr}");
    assert!(!stderr.contains("history"), "{stderr}");
    assert_eq!(
        before,
        snapshot_tree(dir.path()),
        "--check must not modify archive files"
    );

    // Without a PGDATA columnar table directory, archive validation stays
    // standalone: run reverse content is still recognized/validated, and
    // non-columnar files are ignored.
    let other = simple_valid_cluster("pgrc-archive-noncolumnar");
    let only_wal = other.path().join("wal_archive");
    write_file(
        &only_wal.join("000000010000000000000001"),
        b"WAL segment bytes",
    );
    write_file(&only_wal.join("notes.txt"), b"not columnar");
    write_file(
        &only_wal.join(format!("{seg}.{:08X}.pgrc", 0x9000)),
        &runrev_image(42),
    );
    let (stdout, stderr, code) = run(&[
        "--check",
        "--verbose",
        "--pgrc-archive",
        only_wal.to_str().expect("archive path"),
        other.path_str(),
    ]);
    assert_eq!(code, 0, "{stderr}");
    assert!(stderr.contains("verified (run reverse)"), "{stderr}");
    assert!(
        stdout.contains("Columnar archive files scanned: 1\n"),
        "{stdout}"
    );
    assert!(
        stdout.contains("Bad columnar archive files: 0\n"),
        "{stdout}"
    );
    assert!(
        !stdout.contains("manifest bindings"),
        "standalone archive check without PGDATA columnar dirs must not report binding: {stdout}"
    );
}

#[test]
fn corrupt_or_truncated_archived_parts_fail_with_clear_paths() {
    let dir = simple_valid_cluster("pgrc-archive-corrupt");
    let (n, _) = write_minimal_pgrc_dir(&dir.path().join("base/5/pgrc_16393"), 16393, true);
    let source = dir.path().join("base/5/pgrc_16393");
    let archive = dir.path().join("wal_archive");
    let seg = "000000010000000000000001";
    let good_part_name = format!("{seg}.00001000.pgrc");
    let mut part = copy_file_bytes(&source.join("part-0.pgrc"));
    let mid = part.len() / 2;
    part[mid] ^= 0x40;
    write_file(&archive.join(&good_part_name), &part);
    let part_path = archive.join(&good_part_name);
    let before = snapshot_tree(dir.path());
    let (stdout, stderr, code) = run(&[
        "--check",
        "--pgrc-archive",
        archive.to_str().expect("archive path"),
        dir.path_str(),
    ]);
    assert_eq!(code, 1);
    assert_eq!(
        stdout,
        format!(
            "Checksum operation completed\n\
             Files scanned:   1\n\
             Blocks scanned:  1\n\
             Columnar files scanned: {n}\n\
             Columnar files skipped: 0\n\
             Columnar archive files scanned: 1\n\
             Columnar archive files skipped: 0\n\
             Columnar table manifest bindings: 1\n\
             Columnar archive manifest bindings: 0\n\
             Bad checksums:  0\n\
             Bad columnar files: 0\n\
             Bad columnar archive files: 1\n\
             Bad columnar manifest bindings: 0\n\
             Data checksum version: 1\n"
        )
    );
    assert!(
        stderr.contains(&format!(
            "pg_checksums: error: columnar archive file \"{}\" failed integrity check:",
            part_path.display()
        )),
        "{stderr}"
    );
    assert!(stderr.contains("crc mismatch"), "{stderr}");
    assert_eq!(
        before,
        snapshot_tree(dir.path()),
        "--check must not modify files"
    );

    // Truncated archive part.
    let trunc_dir = simple_valid_cluster("pgrc-archive-trunc");
    let (_, _) = write_minimal_pgrc_dir(&trunc_dir.path().join("base/5/pgrc_16393"), 16393, true);
    let trunc_archive = trunc_dir.path().join("wal_archive");
    let mut truncated = copy_file_bytes(&trunc_dir.path().join("base/5/pgrc_16393/part-0.pgrc"));
    truncated.truncate(80);
    let trunc_name = format!("{seg}.00002000.pgrc");
    write_file(&trunc_archive.join(&trunc_name), &truncated);
    let trunc_path = trunc_archive.join(&trunc_name);
    let (stdout, stderr, code) = run(&[
        "--check",
        "--pgrc-archive",
        trunc_archive.to_str().expect("archive path"),
        trunc_dir.path_str(),
    ]);
    assert_eq!(code, 1);
    assert!(
        stdout.contains("Bad columnar archive files: 1\n"),
        "{stdout}"
    );
    assert!(
        stderr.contains(&format!(
            "columnar archive file \"{}\" failed integrity check:",
            trunc_path.display()
        )),
        "{stderr}"
    );
    assert!(stderr.contains("part file too short"), "{stderr}");

    // Garbage under a valid archive name and a corrupt runrev page.
    let bad_dir = simple_valid_cluster("pgrc-archive-garbage");
    let (_, _) = write_minimal_pgrc_dir(&bad_dir.path().join("base/5/pgrc_16393"), 16393, true);
    let bad_archive = bad_dir.path().join("wal_archive");
    let garbage_name = format!("{seg}.00003000.pgrc");
    write_file(
        &bad_archive.join(&garbage_name),
        b"garbage not a pgrc image",
    );
    let mut bad_runrev = runrev_image(7);
    bad_runrev[100] ^= 0x01;
    let runrev_name = format!("{seg}.00004000.pgrc");
    write_file(&bad_archive.join(&runrev_name), &bad_runrev);
    let (stdout, stderr, code) = run(&[
        "--check",
        "--pgrc-archive",
        bad_archive.to_str().expect("archive path"),
        bad_dir.path_str(),
    ]);
    assert_eq!(code, 1);
    assert!(
        stdout.contains("Bad columnar archive files: 2\n"),
        "{stdout}"
    );
    assert!(
        stderr.contains("unrecognized or truncated pgrcolumnar file content"),
        "{stderr}"
    );
    assert!(stderr.contains("run reverse"), "{stderr}");
    assert!(stderr.contains("crc mismatch"), "{stderr}");
}

#[test]
fn check_validates_spool_entries_including_default_pgdata_spool() {
    let dir = simple_valid_cluster("pgrc-spool-clean");
    let (n, _) = write_minimal_pgrc_dir(&dir.path().join("base/5/pgrc_16393"), 16393, true);
    let source = dir.path().join("base/5/pgrc_16393");
    let spool = dir.path().join("pg_pgrc_spool");
    let part_bytes = copy_file_bytes(&source.join("part-0.pgrc"));
    let stats_bytes = copy_file_bytes(&source.join("part-0-stats-1.pgrcs"));
    let manifest_bytes = copy_file_bytes(&source.join("manifest-1.pgrcm"));
    // Final LSN entries: content sniffed (part/sidecar/manifest).
    write_file(&spool.join("0000000000000001"), &part_bytes);
    write_file(&spool.join("0000000000000002"), &stats_bytes);
    write_file(&spool.join("0000000000000003"), &manifest_bytes);
    // Pending links: name-driven validation for completed names; scratch names sniffed.
    write_file(&spool.join("pending-1663-5-16393-part-0.pgrc"), &part_bytes);
    write_file(
        &spool.join("pending-1663-5-16393-tmp-7-0.pgrct"),
        &part_bytes,
    );
    // In-progress receive and unknown auxiliary entries are skipped.
    write_file(&spool.join("0000000000000004.recv"), b"partial stream");
    write_file(&spool.join("README"), b"aux");
    let before = snapshot_tree(dir.path());
    // Default auto-scan of PGDATA/pg_pgrc_spool without --pgrc-spool.
    let (stdout, stderr, code) = run(&["--check", "--verbose", dir.path_str()]);
    assert_eq!(code, 0, "{stderr}");
    assert_eq!(
        stdout,
        format!(
            "Checksum operation completed\n\
             Files scanned:   1\n\
             Blocks scanned:  1\n\
             Columnar files scanned: {n}\n\
             Columnar files skipped: 0\n\
             Columnar archive files scanned: 5\n\
             Columnar archive files skipped: 2\n\
             Bad checksums:  0\n\
             Bad columnar files: 0\n\
             Bad columnar archive files: 0\n\
             Data checksum version: 1\n"
        )
    );
    assert!(stderr.contains("columnar spool file \""), "{stderr}");
    assert!(stderr.contains("verified (part)"), "{stderr}");
    assert!(stderr.contains("verified (sidecar)"), "{stderr}");
    assert!(stderr.contains("verified (manifest)"), "{stderr}");
    assert!(
        stderr.contains("skipped (in-progress receive file)"),
        "{stderr}"
    );
    assert!(
        stderr.contains("skipped (unrecognized auxiliary file)"),
        "{stderr}"
    );
    assert_eq!(
        before,
        snapshot_tree(dir.path()),
        "--check must not modify spool files"
    );

    // Explicit --pgrc-spool pointing at the same default dir is not scanned twice.
    let spool_arg = spool.to_str().expect("spool path");
    let (stdout, stderr, code) = run(&["--check", "--pgrc-spool", spool_arg, dir.path_str()]);
    assert_eq!(code, 0, "{stderr}");
    assert!(
        stdout.contains("Columnar archive files scanned: 5\n"),
        "{stdout}"
    );
    assert!(
        stdout.contains("Columnar archive files skipped: 2\n"),
        "{stdout}"
    );

    // Corrupt spool entry fails with its path and is read-only.
    let bad_dir = simple_valid_cluster("pgrc-spool-corrupt");
    let (_, _) = write_minimal_pgrc_dir(&bad_dir.path().join("base/5/pgrc_16393"), 16393, true);
    let bad_spool = bad_dir.path().join("pg_pgrc_spool");
    let bad_bytes = copy_file_bytes(&bad_dir.path().join("base/5/pgrc_16393/part-0.pgrc"));
    let mut bad_part = bad_bytes;
    let mid = bad_part.len() / 2;
    bad_part[mid] ^= 0x20;
    let entry = bad_spool.join("0000000000000009");
    write_file(&entry, &bad_part);
    let before = snapshot_tree(bad_dir.path());
    let (stdout, stderr, code) = run(&["--check", bad_dir.path_str()]);
    assert_eq!(code, 1);
    assert!(
        stdout.contains("Bad columnar archive files: 1\n"),
        "{stdout}"
    );
    assert!(
        stderr.contains(&format!(
            "pg_checksums: error: columnar spool file \"{}\" failed integrity check:",
            entry.display()
        )),
        "{stderr}"
    );
    assert!(stderr.contains("crc mismatch"), "{stderr}");
    assert_eq!(
        before,
        snapshot_tree(bad_dir.path()),
        "--check must not modify files"
    );
}

#[test]
fn enable_and_disable_never_mutate_archived_parts_or_spool_entries() {
    let dir = TempDir::new("pgrc-archive-enable");
    write_control(dir.path(), 0);
    let mut page = make_page(0, 31);
    page[8..10].copy_from_slice(&0u16.to_ne_bytes());
    write_file(&dir.path().join("base/5/12345"), &page);
    let (_, _) = write_minimal_pgrc_dir(&dir.path().join("base/5/pgrc_16393"), 16393, true);
    let source = dir.path().join("base/5/pgrc_16393");
    let part_bytes = copy_file_bytes(&source.join("part-0.pgrc"));
    write_file(
        &dir.path()
            .join("wal_archive/000000010000000000000001.00001000.pgrc"),
        &part_bytes,
    );
    write_file(
        &dir.path().join("pg_pgrc_spool/0000000000000001"),
        &part_bytes,
    );
    let snap = |d: &TempDir| -> Vec<(PathBuf, Vec<u8>)> {
        snapshot_tree(d.path())
            .into_iter()
            .filter(|(rel, _)| {
                let s = rel.to_string_lossy();
                s.starts_with("wal_archive/") || s.starts_with("pg_pgrc_spool/")
            })
            .collect()
    };
    let before = snap(&dir);
    assert_eq!(before.len(), 2);
    let (stdout, stderr, code) = run(&["--enable", "--no-sync", dir.path_str()]);
    assert_eq!(code, 0, "{stderr}");
    assert!(
        stdout.contains("Checksums enabled in cluster\n"),
        "{stdout}"
    );
    assert!(!stderr.contains("pgrc_"), "{stderr}");
    assert_eq!(
        before,
        snap(&dir),
        "--enable must not touch archived/spooled parts"
    );
    let (stdout, stderr, code) = run(&["--disable", "--no-sync", dir.path_str()]);
    assert_eq!(code, 0, "{stderr}");
    assert!(
        stdout.contains("Checksums disabled in cluster\n"),
        "{stdout}"
    );
    assert!(!stderr.contains("pgrc_"), "{stderr}");
    assert_eq!(
        before,
        snap(&dir),
        "--disable must not touch archived/spooled parts"
    );
}

// ---------------------------------------------------------------------------
// WAL-assisted archive/spool binding tests (`--wal-dir`).
// ---------------------------------------------------------------------------

struct WalRefFixture {
    dir: TempDir,
    part: Vec<u8>,
    lsn: u64,
    seg_name: String,
    archive_name: String,
    spool_name: String,
    pending_name: String,
    wal_dir: PathBuf,
}

fn wal_ref_fixture(label: &str) -> WalRefFixture {
    let dir = simple_valid_cluster(label);
    let part = minimal_pgrc_part(0, 16393).0;
    let wal_dir = dir.path().join("wal_input");
    std::fs::create_dir_all(&wal_dir).expect("create wal_input");
    let mut seg = TestWalSeg::new(1, 1);
    // Non-columnar WAL records and a different `pgrc` record kind must be
    // ignored without attempting to decode their payloads.
    let _ = seg.append(0, 0x30, 0, &wal_main_data_body(&42u32.to_ne_bytes()));
    let _ = seg.append(
        150,
        XLOG_PGRC_ROWID_RESERVE,
        0,
        &wal_main_data_body(&[0xAB; 20]),
    );
    let (lsn, _crc) = append_ref_record(&mut seg, REF_DIR, "part-0.pgrc", &part);
    let _ = seg.append(0, 0x30, 0, &wal_main_data_body(&7u32.to_ne_bytes()));
    let seg_name = write_wal_segment(&wal_dir, 1, 1, &seg);
    let archive_name = archive_name(&seg_name, lsn, T_WAL_SEG_SIZE_U64);
    let spool_name = spool_name(lsn);
    let pending_name = pending_name(REF_DIR, "part-0.pgrc");
    assert_eq!(
        parse_pending_name(&pending_name).map(|(d, f)| (d, f.to_string())),
        Some((REF_DIR, "part-0.pgrc".to_string()))
    );
    WalRefFixture {
        dir,
        part,
        lsn,
        seg_name,
        archive_name,
        spool_name,
        pending_name,
        wal_dir,
    }
}

#[test]
fn wal_assisted_binds_clean_archive_and_ignores_other_records_and_extra_files() {
    let fx = wal_ref_fixture("wal-clean");
    let archive = fx.dir.path().join("wal_archive");
    write_file(&archive.join(&fx.archive_name), &fx.part);
    // An extra, unreferenced but valid archived part is still standalone
    // validated and is not an error (old WAL range / other timeline).
    let extra = minimal_pgrc_part(0, 16394).0;
    write_file(
        &archive.join(format!("{}.0000F000.pgrc", fx.seg_name)),
        &extra,
    );
    // Non-columnar files are ignored by the WAL scanner and archive scanner.
    write_file(&fx.wal_dir.join("00000002.history"), b"1\t0/0\tx\n");
    write_file(
        &fx.wal_dir.join("000000010000000000000001.00000028.backup"),
        b"backup",
    );
    write_file(
        &fx.wal_dir.join("000000010000000000000001.partial"),
        b"not a segment",
    );

    let before = snapshot_tree(fx.dir.path());
    let archive_str = archive.to_str().expect("archive path");
    let wal_str = fx.wal_dir.to_str().expect("wal path");
    let dir_str = fx.dir.path_str();
    let (stdout, stderr, code) = run(&[
        "--check",
        "--pgrc-archive",
        archive_str,
        "--wal-dir",
        wal_str,
        dir_str,
    ]);
    assert_eq!(code, 0, "{stderr}");
    assert_eq!(stderr, "");
    assert_eq!(
        stdout,
        "Checksum operation completed\n\
         Files scanned:   1\n\
         Blocks scanned:  1\n\
         Columnar archive files scanned: 2\n\
         Columnar archive files skipped: 0\n\
         Columnar WAL references: 1\n\
         Columnar WAL references bound: 1\n\
         Columnar WAL references missing: 0\n\
         Bad checksums:  0\n\
         Bad columnar archive files: 0\n\
         Bad columnar WAL references: 0\n\
         Data checksum version: 1\n"
    );
    assert_eq!(
        before,
        snapshot_tree(fx.dir.path()),
        "--check --wal-dir must not modify files"
    );

    let (stdout, stderr, code) = run(&[
        "--check",
        "--verbose",
        "--pgrc-archive",
        archive_str,
        "--wal-dir",
        wal_str,
        dir_str,
    ]);
    assert_eq!(code, 0, "{stderr}");
    assert!(stdout.contains("Columnar WAL references bound: 1\n"));
    assert!(
        stderr.contains("columnar WAL reference at LSN ")
            && stderr.contains("bound to archive part \"")
            && stderr.contains(&fx.archive_name),
        "{stderr}"
    );
    assert!(
        stderr.contains(&format!(
            "columnar archive file \"{}\" verified (part)",
            archive.join(&fx.archive_name).display()
        )),
        "{stderr}"
    );
}

#[test]
fn wal_assisted_binds_final_and_pending_spool_entries_without_archive() {
    let fx = wal_ref_fixture("wal-spool-clean");
    let spool = fx.dir.path().join("pg_pgrc_spool");
    write_file(&spool.join(&fx.spool_name), &fx.part);

    let wal_str = fx.wal_dir.to_str().expect("wal path");
    let dir_str = fx.dir.path_str();
    let (stdout, stderr, code) = run(&["--check", "--wal-dir", wal_str, dir_str]);
    assert_eq!(code, 0, "{stderr}");
    assert_eq!(stderr, "");
    assert_eq!(
        stdout,
        "Checksum operation completed\n\
         Files scanned:   1\n\
         Blocks scanned:  1\n\
         Columnar archive files scanned: 1\n\
         Columnar archive files skipped: 0\n\
         Columnar WAL references: 1\n\
         Columnar WAL references bound: 1\n\
         Columnar WAL references missing: 0\n\
         Bad checksums:  0\n\
         Bad columnar archive files: 0\n\
         Bad columnar WAL references: 0\n\
         Data checksum version: 1\n"
    );

    // A crash-left pending link is also a valid bound source; final missing
    // is fine because no --pgrc-archive directory was requested.
    std::fs::remove_file(spool.join(&fx.spool_name)).expect("remove final spool entry");
    write_file(&spool.join(&fx.pending_name), &fx.part);
    let (stdout, stderr, code) = run(&["--check", "--verbose", "--wal-dir", wal_str, dir_str]);
    assert_eq!(code, 0, "{stderr}");
    assert_eq!(
        stdout,
        "Checksum operation completed\n\
         Files scanned:   1\n\
         Blocks scanned:  1\n\
         Columnar archive files scanned: 1\n\
         Columnar archive files skipped: 0\n\
         Columnar WAL references: 1\n\
         Columnar WAL references bound: 1\n\
         Columnar WAL references missing: 0\n\
         Bad checksums:  0\n\
         Bad columnar archive files: 0\n\
         Bad columnar WAL references: 0\n\
         Data checksum version: 1\n"
    );
    assert!(
        stderr.contains("bound to pending spool entry \"") && stderr.contains(&fx.pending_name),
        "{stderr}"
    );
}

#[test]
fn wal_assisted_reports_missing_archive_part_and_missing_spool_entry() {
    let fx = wal_ref_fixture("wal-missing");
    let archive = fx.dir.path().join("wal_archive");
    std::fs::create_dir_all(&archive).expect("create empty archive");
    let archive_str = archive.to_str().expect("archive path");
    let wal_str = fx.wal_dir.to_str().expect("wal path");
    let dir_str = fx.dir.path_str();
    let lsn_text = format!("{:X}/{:08X}", (fx.lsn >> 32) as u32, fx.lsn as u32);
    let before = snapshot_tree(fx.dir.path());

    let (stdout, stderr, code) = run(&[
        "--check",
        "--pgrc-archive",
        archive_str,
        "--wal-dir",
        wal_str,
        dir_str,
    ]);
    assert_eq!(code, 1);
    assert_eq!(
        stdout,
        "Checksum operation completed\n\
         Files scanned:   1\n\
         Blocks scanned:  1\n\
         Columnar archive files scanned: 0\n\
         Columnar archive files skipped: 0\n\
         Columnar WAL references: 1\n\
         Columnar WAL references bound: 0\n\
         Columnar WAL references missing: 1\n\
         Bad checksums:  0\n\
         Bad columnar archive files: 0\n\
         Bad columnar WAL references: 1\n\
         Data checksum version: 1\n"
    );
    assert!(
        stderr.contains(&format!(
            "pg_checksums: error: columnar WAL reference at LSN {lsn_text} (timeline 1) for 1663/5/16393/part-0.pgrc"
        )),
        "{stderr}"
    );
    assert!(
        stderr.contains(&format!(
            "is missing: expected archive part \"{}\" was not found in the provided archive directories (spool entry \"{}\" is also absent)",
            fx.archive_name, fx.spool_name
        )),
        "{stderr}"
    );
    assert_eq!(
        before,
        snapshot_tree(fx.dir.path()),
        "--check --wal-dir must not modify files"
    );

    // A matching pending spool entry does not excuse a missing archive part
    // when --pgrc-archive is requested.
    let spool = fx.dir.path().join("pg_pgrc_spool");
    write_file(&spool.join(&fx.pending_name), &fx.part);
    let (stdout, stderr, code) = run(&[
        "--check",
        "--pgrc-archive",
        archive_str,
        "--wal-dir",
        wal_str,
        dir_str,
    ]);
    assert_eq!(code, 1);
    assert!(stdout.contains("Columnar WAL references missing: 1\n"));
    assert!(stdout.contains("Bad columnar WAL references: 1\n"));
    assert!(
        stderr.contains("(a matching spool entry exists:"),
        "{stderr}"
    );

    // Without --pgrc-archive, the auto-scanned PGDATA/pg_pgrc_spool entry
    // satisfies every reference.
    let (stdout, stderr, code) = run(&["--check", "--wal-dir", wal_str, dir_str]);
    assert_eq!(code, 0, "{stderr}");
    assert_eq!(stderr, "");
    assert!(stdout.contains("Columnar WAL references bound: 1\n"));
    assert!(stdout.contains("Columnar WAL references missing: 0\n"));

    // Removing the spool entry with no archive source reports the missing
    // spool entry clearly and exits 1.
    std::fs::remove_file(spool.join(&fx.pending_name)).expect("remove pending spool entry");
    let (stdout, stderr, code) = run(&["--check", "--wal-dir", wal_str, dir_str]);
    assert_eq!(code, 1);
    assert!(stdout.contains("Columnar WAL references missing: 1\n"));
    assert!(stdout.contains("Bad columnar WAL references: 1\n"));
    assert!(
        stderr.contains(&format!(
            "is missing: expected spool entry \"{}\" (or pending \"{}\") was not found in the provided spool directories (no --pgrc-archive directory was given)",
            fx.spool_name, fx.pending_name
        )),
        "{stderr}"
    );
}

#[test]
fn wal_assisted_rejects_wrong_archive_identity_and_corrupted_part() {
    let fx = wal_ref_fixture("wal-mismatch");
    let archive = fx.dir.path().join("wal_archive");
    let archive_str = archive.to_str().expect("archive path");
    let wal_str = fx.wal_dir.to_str().expect("wal path");
    let dir_str = fx.dir.path_str();
    let archive_path = archive.join(&fx.archive_name);
    let archive_path_str = archive_path.to_str().expect("archive file path");

    // A different but internally valid minimal part under the expected
    // archive name: standalone format validation passes, WAL masked CRC
    // binding must fail.
    let mut altered_body = b"columnar-test-payload".to_vec();
    altered_body[0] = b'X';
    let wrong = minimal_pgrc_part_with_body(0, 16393, &altered_body).0;
    assert_eq!(wrong.len(), fx.part.len());
    assert_ne!(wrong, fx.part);
    write_file(&archive_path, &wrong);
    let (stdout, stderr, code) = run(&[
        "--check",
        "--pgrc-archive",
        archive_str,
        "--wal-dir",
        wal_str,
        dir_str,
    ]);
    assert_eq!(code, 1);
    assert!(stdout.contains("Columnar archive files scanned: 1\n"));
    assert!(stdout.contains("Bad columnar archive files: 0\n"));
    assert!(stdout.contains("Columnar WAL references bound: 0\n"));
    assert!(stdout.contains("Columnar WAL references missing: 0\n"));
    assert!(stdout.contains("Bad columnar WAL references: 1\n"));
    assert!(
        stderr.contains(&format!(
            "does not match archive part file \"{archive_path_str}\": masked crc "
        )),
        "{stderr}"
    );
    assert!(
        stderr.contains(&format!(
            "{:08X}",
            masked_crc(&fx.part, &test_ref_masks(fx.part.len()))
        )),
        "{stderr}"
    );

    // Corrupt a byte outside the masked publish-time regions: both the
    // standalone format check and the WAL binding report failures.
    let mut corrupt = fx.part.clone();
    corrupt[70] ^= 0x40;
    write_file(&archive_path, &corrupt);
    let before = snapshot_tree(fx.dir.path());
    let (stdout, stderr, code) = run(&[
        "--check",
        "--pgrc-archive",
        archive_str,
        "--wal-dir",
        wal_str,
        dir_str,
    ]);
    assert_eq!(code, 1);
    assert!(stdout.contains("Bad columnar archive files: 1\n"));
    assert!(stdout.contains("Bad columnar WAL references: 1\n"));
    assert!(
        stderr.contains(&format!(
            "columnar archive file \"{archive_path_str}\" failed integrity check:"
        )),
        "{stderr}"
    );
    assert!(
        stderr.contains(&format!(
            "does not match archive part file \"{archive_path_str}\": masked crc "
        )),
        "{stderr}"
    );
    assert_eq!(before, snapshot_tree(fx.dir.path()));
}

#[test]
fn wal_assisted_scans_multiple_segments_and_timelines_and_dedupes_dirs() {
    let dir = simple_valid_cluster("wal-multi");
    let wal_a = dir.path().join("wal_a");
    let wal_b = dir.path().join("wal_b");
    std::fs::create_dir_all(&wal_a).expect("create wal_a");
    std::fs::create_dir_all(&wal_b).expect("create wal_b");
    let part1 = minimal_pgrc_part(0, 16393).0;
    let part2 = minimal_pgrc_part(0, 16394).0;
    let part3 = minimal_pgrc_part(0, 16395).0;

    // Timeline 1, segment 1 (in wal_a).
    let mut seg1 = TestWalSeg::new(1, 1);
    let _ = seg1.append(0, 0x30, 0, &wal_main_data_body(&1u32.to_ne_bytes()));
    let (lsn1, _) = append_ref_record(&mut seg1, REF_DIR, "part-0.pgrc", &part1);
    let name1 = write_wal_segment(&wal_a, 1, 1, &seg1);
    // Timeline 1, segment 3 (segment 2 absent: split run; in wal_b).
    let mut seg2 = TestWalSeg::new(1, 3);
    let _ = seg2.append(0, 0x30, 0, &wal_main_data_body(&2u32.to_ne_bytes()));
    let (lsn2, _) = append_ref_record(
        &mut seg2,
        DirLoc {
            relnumber: 16394,
            ..REF_DIR
        },
        "part-0.pgrc",
        &part2,
    );
    let name2 = write_wal_segment(&wal_b, 1, 3, &seg2);
    // Timeline 2, segment 1 (in wal_b); archive names include timeline 2.
    let mut seg3 = TestWalSeg::new(2, 1);
    let _ = seg3.append(0, 0x30, 0, &wal_main_data_body(&3u32.to_ne_bytes()));
    let (lsn3, _) = append_ref_record(
        &mut seg3,
        DirLoc {
            relnumber: 16395,
            ..REF_DIR
        },
        "part-0.pgrc",
        &part3,
    );
    let name3 = write_wal_segment(&wal_b, 2, 1, &seg3);
    assert!(name1.starts_with("00000001"));
    assert!(name2.starts_with("00000001"));
    assert!(name3.starts_with("00000002"));

    let archive = dir.path().join("wal_archive");
    for (seg_name, lsn, bytes) in [
        (&name1, lsn1, &part1),
        (&name2, lsn2, &part2),
        (&name3, lsn3, &part3),
    ] {
        write_file(
            &archive.join(archive_name(seg_name, lsn, T_WAL_SEG_SIZE_U64)),
            bytes,
        );
    }

    let dir_str = dir.path_str();
    let archive_str = archive.to_str().expect("archive path");
    let wal_a_str = wal_a.to_str().expect("wal_a path");
    let wal_b_str = wal_b.to_str().expect("wal_b path");
    let (stdout, stderr, code) = run(&[
        "--check",
        "--pgrc-archive",
        archive_str,
        "--wal-dir",
        wal_a_str,
        "--wal-dir",
        wal_b_str,
        dir_str,
    ]);
    assert_eq!(code, 0, "{stderr}");
    assert_eq!(stderr, "");
    assert!(
        stdout.contains("Columnar archive files scanned: 3\n"),
        "{stdout}"
    );
    assert!(stdout.contains("Columnar WAL references: 3\n"), "{stdout}");
    assert!(
        stdout.contains("Columnar WAL references bound: 3\n"),
        "{stdout}"
    );
    assert!(
        stdout.contains("Columnar WAL references missing: 0\n"),
        "{stdout}"
    );
    assert!(
        stdout.contains("Bad columnar WAL references: 0\n"),
        "{stdout}"
    );

    // Passing the same WAL directory twice deduplicates identical references.
    let (stdout, stderr, code) = run(&[
        "--check",
        "--pgrc-archive",
        archive_str,
        "--wal-dir",
        wal_a_str,
        "--wal-dir",
        wal_a_str,
        "--wal-dir",
        wal_b_str,
        dir_str,
    ]);
    assert_eq!(code, 0, "{stderr}");
    assert_eq!(stderr, "");
    assert!(stdout.contains("Columnar WAL references: 3\n"), "{stdout}");
    assert!(
        stdout.contains("Columnar WAL references bound: 3\n"),
        "{stdout}"
    );
}

// ---------------------------------------------------------------------------
// Live manifest/generation binding tests (PGDATA columnar dir + archive/WAL).
// ---------------------------------------------------------------------------

fn write_binding_cluster(label: &str) -> (TempDir, Vec<u8>) {
    let dir = simple_valid_cluster(label);
    let (_, _) = write_minimal_pgrc_dir(&dir.path().join("base/5/pgrc_16393"), 16393, true);
    let part = copy_file_bytes(&dir.path().join("base/5/pgrc_16393/part-0.pgrc"));
    (dir, part)
}

#[test]
fn manifest_binding_clean_archive_and_wal_passes() {
    let (dir, part) = write_binding_cluster("manifest-binding-clean");
    let rowmap = copy_file_bytes(&dir.path().join("base/5/pgrc_16393/part-0-rowmap-1.pgrcs"));
    let wal_dir = dir.path().join("wal_input");
    std::fs::create_dir_all(&wal_dir).expect("create wal_input");
    let mut seg = TestWalSeg::new(1, 1);
    let (lsn1, _) = append_ref_record(&mut seg, REF_DIR, "part-0.pgrc", &part);
    let (lsn2, _) = append_ref_record(&mut seg, REF_DIR, "tmp-7-0.pgrct", &rowmap);
    let seg_name = write_wal_segment(&wal_dir, 1, 1, &seg);
    let archive = dir.path().join("wal_archive");
    write_file(
        &archive.join(archive_name(&seg_name, lsn1, T_WAL_SEG_SIZE_U64)),
        &part,
    );
    write_file(
        &archive.join(archive_name(&seg_name, lsn2, T_WAL_SEG_SIZE_U64)),
        &rowmap,
    );
    let before = snapshot_tree(dir.path());
    let (stdout, stderr, code) = run(&[
        "--check",
        "--pgrc-archive",
        archive.to_str().expect("archive path"),
        "--wal-dir",
        wal_dir.to_str().expect("wal path"),
        dir.path_str(),
    ]);
    assert_eq!(code, 0, "{stderr}");
    assert_eq!(stderr, "");
    assert!(
        stdout.contains("Columnar table manifest bindings: 1\n"),
        "{stdout}"
    );
    assert!(
        stdout.contains("Columnar archive manifest bindings: 2\n"),
        "{stdout}"
    );
    assert!(
        stdout.contains("Bad columnar manifest bindings: 0\n"),
        "{stdout}"
    );
    assert!(stdout.contains("Columnar WAL references: 2\n"), "{stdout}");
    assert!(
        stdout.contains("Columnar WAL references bound: 2\n"),
        "{stdout}"
    );
    assert!(
        stdout.contains("Columnar WAL references missing: 0\n"),
        "{stdout}"
    );
    assert!(
        stdout.contains("Bad columnar WAL references: 0\n"),
        "{stdout}"
    );
    assert_eq!(
        before,
        snapshot_tree(dir.path()),
        "manifest binding check must be read-only"
    );

    let (stdout, stderr, code) = run(&[
        "--check",
        "--verbose",
        "--pgrc-archive",
        archive.to_str().expect("archive path"),
        "--wal-dir",
        wal_dir.to_str().expect("wal path"),
        dir.path_str(),
    ]);
    assert_eq!(code, 0, "{stderr}");
    assert!(
        stderr.contains("columnar table directory")
            && stderr.contains("bound to CURRENT manifest-1"),
        "{stderr}"
    );
    assert!(
        stderr.contains("bound to table") && stderr.contains("CURRENT manifest-1 -> part-0.pgrc"),
        "{stderr}"
    );
    assert!(stderr.contains("bound to live manifest chain"), "{stderr}");
    assert!(stdout.contains("Columnar archive manifest bindings: 2\n"));
}

#[test]
fn manifest_binding_binds_spool_and_wal_reference_to_current_manifest() {
    let (dir, part) = write_binding_cluster("manifest-binding-spool");
    let spool = dir.path().join("pg_pgrc_spool");
    let wal_dir = dir.path().join("wal_input");
    std::fs::create_dir_all(&wal_dir).expect("create wal_input");
    let mut seg = TestWalSeg::new(1, 1);
    let (lsn, _) = append_ref_record(&mut seg, REF_DIR, "part-0.pgrc", &part);
    let _ = write_wal_segment(&wal_dir, 1, 1, &seg);
    write_file(&spool.join(spool_name(lsn)), &part);
    let (stdout, stderr, code) = run(&[
        "--check",
        "--wal-dir",
        wal_dir.to_str().expect("wal path"),
        dir.path_str(),
    ]);
    assert_eq!(code, 0, "{stderr}");
    assert_eq!(stderr, "");
    assert!(
        stdout.contains("Columnar table manifest bindings: 1\n"),
        "{stdout}"
    );
    assert!(
        stdout.contains("Columnar archive manifest bindings: 1\n"),
        "{stdout}"
    );
    assert!(
        stdout.contains("Columnar WAL references bound: 1\n"),
        "{stdout}"
    );
    assert!(
        stdout.contains("Bad columnar manifest bindings: 0\n"),
        "{stdout}"
    );
}

#[test]
fn manifest_binding_detects_missing_stale_and_corrupt_commit_pointer_and_manifest() {
    let archive_empty = |dir: &TempDir| {
        let a = dir.path().join("wal_archive");
        std::fs::create_dir_all(&a).expect("create archive");
        a
    };

    // Missing CURRENT.
    let (dir, _) = write_binding_cluster("binding-missing-current");
    std::fs::remove_file(dir.path().join("base/5/pgrc_16393/CURRENT")).expect("remove CURRENT");
    let archive = archive_empty(&dir);
    let (stdout, stderr, code) = run(&[
        "--check",
        "--pgrc-archive",
        archive.to_str().expect("archive path"),
        dir.path_str(),
    ]);
    assert_eq!(code, 1);
    assert!(
        stderr.contains("failed manifest binding: CURRENT commit pointer is missing"),
        "{stderr}"
    );
    assert!(
        !stdout.contains("Bad columnar manifest bindings: 0\n"),
        "{stdout}"
    );

    // Corrupt CURRENT.
    let (dir, _) = write_binding_cluster("binding-corrupt-current");
    let current = dir.path().join("base/5/pgrc_16393/CURRENT");
    let mut bytes = copy_file_bytes(&current);
    bytes[0] ^= 0x40;
    write_file(&current, &bytes);
    let archive = archive_empty(&dir);
    let (stdout, stderr, code) = run(&[
        "--check",
        "--pgrc-archive",
        archive.to_str().expect("archive path"),
        dir.path_str(),
    ]);
    assert_eq!(code, 1);
    assert!(stdout.contains("Bad columnar files: 1\n"), "{stdout}");
    assert!(
        stderr.contains("columnar file")
            && stderr.contains("CURRENT")
            && stderr.contains("failed integrity check"),
        "{stderr}"
    );
    assert!(
        stderr.contains("CURRENT commit pointer is invalid/corrupted"),
        "{stderr}"
    );
    assert!(
        !stdout.contains("Bad columnar manifest bindings: 0\n"),
        "{stdout}"
    );

    // Stale CURRENT: a valid newer manifest-2 exists but CURRENT still names gen 1.
    let (dir, _) = write_binding_cluster("binding-stale-current");
    let mdir = dir.path().join("base/5/pgrc_16393");
    let m1 = copy_file_bytes(&mdir.join("manifest-1.pgrcm"));
    let mut manifest = Manifest::decode(&m1).expect("decode manifest-1");
    manifest.header.gen = 2;
    manifest.header.prev_gen = 1;
    write_file(&mdir.join("manifest-2.pgrcm"), &manifest.encode());
    let archive = archive_empty(&dir);
    let (stdout, stderr, code) = run(&[
        "--check",
        "--pgrc-archive",
        archive.to_str().expect("archive path"),
        dir.path_str(),
    ]);
    assert_eq!(code, 1);
    assert!(
        stderr.contains("CURRENT points to generation 1 but newer manifest-2.pgrcm is present (stale commit pointer)"),
        "{stderr}"
    );
    assert!(
        !stdout.contains("Bad columnar manifest bindings: 0\n"),
        "{stdout}"
    );

    // Missing manifest referenced by CURRENT.
    let (dir, _) = write_binding_cluster("binding-missing-manifest");
    std::fs::remove_file(dir.path().join("base/5/pgrc_16393/manifest-1.pgrcm"))
        .expect("remove manifest-1");
    let archive = archive_empty(&dir);
    let (stdout, stderr, code) = run(&[
        "--check",
        "--pgrc-archive",
        archive.to_str().expect("archive path"),
        dir.path_str(),
    ]);
    assert_eq!(code, 1);
    assert!(stdout.contains("Bad columnar files: 1\n"), "{stdout}");
    assert!(
        stderr.contains("manifest-1.pgrcm") && stderr.contains("CURRENT"),
        "{stderr}"
    );
    assert!(
        !stdout.contains("Bad columnar manifest bindings: 0\n"),
        "{stdout}"
    );

    // Corrupted manifest bytes referenced by CURRENT.
    let (dir, _) = write_binding_cluster("binding-corrupt-manifest");
    let m1_path = dir.path().join("base/5/pgrc_16393/manifest-1.pgrcm");
    let mut m1 = copy_file_bytes(&m1_path);
    let mid = m1.len() / 2;
    m1[mid] ^= 0x20;
    write_file(&m1_path, &m1);
    let archive = archive_empty(&dir);
    let (stdout, stderr, code) = run(&[
        "--check",
        "--pgrc-archive",
        archive.to_str().expect("archive path"),
        dir.path_str(),
    ]);
    assert_eq!(code, 1);
    assert!(stdout.contains("Bad columnar files: 1\n"), "{stdout}");
    assert!(
        stderr.contains("manifest-1.pgrcm")
            && (stderr.contains("failed integrity check") || stderr.contains("crc mismatch")),
        "{stderr}"
    );
    assert!(
        !stdout.contains("Bad columnar manifest bindings: 0\n"),
        "{stdout}"
    );
}

#[test]
fn manifest_binding_detects_swapped_manifest_and_part_and_extra_archive_part() {
    // Swapped manifest-1/manifest-2 contents (both valid manifests, wrong generations).
    let (dir, _) = write_binding_cluster("binding-swapped-manifest");
    let mdir = dir.path().join("base/5/pgrc_16393");
    let m1 = copy_file_bytes(&mdir.join("manifest-1.pgrcm"));
    let mut manifest = Manifest::decode(&m1).expect("decode manifest-1");
    manifest.header.gen = 2;
    manifest.header.prev_gen = 1;
    let m2 = manifest.encode();
    write_file(&mdir.join("manifest-1.pgrcm"), &m2);
    write_file(&mdir.join("manifest-2.pgrcm"), &m1);
    let archive = dir.path().join("wal_archive");
    std::fs::create_dir_all(&archive).expect("create archive");
    let (stdout, stderr, code) = run(&[
        "--check",
        "--pgrc-archive",
        archive.to_str().expect("archive path"),
        dir.path_str(),
    ]);
    assert_eq!(code, 1);
    assert!(
        stderr.contains("manifest-1.pgrcm") || stderr.contains("CURRENT"),
        "{stderr}"
    );
    assert!(
        !stdout.contains("Bad columnar manifest bindings: 0\n"),
        "{stdout}"
    );

    // Swapped part: a valid part from another relation replaces part-0.pgrc.
    let (dir, _) = write_binding_cluster("binding-swapped-part");
    let swapped = minimal_pgrc_part(0, 16394).0;
    write_file(&dir.path().join("base/5/pgrc_16393/part-0.pgrc"), &swapped);
    let archive = dir.path().join("wal_archive");
    std::fs::create_dir_all(&archive).expect("create archive");
    let (stdout, stderr, code) = run(&[
        "--check",
        "--pgrc-archive",
        archive.to_str().expect("archive path"),
        dir.path_str(),
    ]);
    assert_eq!(code, 1);
    assert!(
        stderr.contains("manifest-1.pgrcm part \"part-0.pgrc\" does not match live part file")
            && stderr.contains("part header locator"),
        "{stderr}"
    );
    assert!(
        !stdout.contains("Bad columnar manifest bindings: 0\n"),
        "{stdout}"
    );

    // Unreferenced/extra valid archive part (no matching live table/manifest).
    let (dir, part) = write_binding_cluster("binding-extra-archive");
    let archive = dir.path().join("wal_archive");
    let seg = "000000010000000000000001";
    write_file(&archive.join(format!("{seg}.00001000.pgrc")), &part);
    let extra = minimal_pgrc_part(0, 16394).0;
    write_file(&archive.join(format!("{seg}.00002000.pgrc")), &extra);
    let (stdout, stderr, code) = run(&[
        "--check",
        "--pgrc-archive",
        archive.to_str().expect("archive path"),
        dir.path_str(),
    ]);
    assert_eq!(code, 1);
    assert!(
        stdout.contains("Columnar archive manifest bindings: 1\n"),
        "{stdout}"
    );
    assert!(
        stdout.contains("Bad columnar manifest bindings: 1\n"),
        "{stdout}"
    );
    assert!(
        stderr.contains("is not bound to the live manifest generation chain")
            && stderr.contains("no live pgrcolumnar table directory"),
        "{stderr}"
    );
}

#[test]
fn manifest_binding_wal_reference_must_match_referenced_table_manifest() {
    let (dir, part) = write_binding_cluster("binding-wal-wrong-dir");
    let wal_dir = dir.path().join("wal_input");
    std::fs::create_dir_all(&wal_dir).expect("create wal_input");
    let mut seg = TestWalSeg::new(1, 1);
    let wrong_dir = DirLoc {
        relnumber: 16394,
        ..REF_DIR
    };
    let (lsn, _) = append_ref_record(&mut seg, wrong_dir, "part-0.pgrc", &part);
    let seg_name = write_wal_segment(&wal_dir, 1, 1, &seg);
    let archive = dir.path().join("wal_archive");
    write_file(
        &archive.join(archive_name(&seg_name, lsn, T_WAL_SEG_SIZE_U64)),
        &part,
    );
    let (stdout, stderr, code) = run(&[
        "--check",
        "--pgrc-archive",
        archive.to_str().expect("archive path"),
        "--wal-dir",
        wal_dir.to_str().expect("wal path"),
        dir.path_str(),
    ]);
    assert_eq!(code, 1);
    assert!(
        stdout.contains("Columnar WAL references bound: 0\n"),
        "{stdout}"
    );
    assert!(
        stdout.contains("Bad columnar WAL references: 1\n"),
        "{stdout}"
    );
    assert!(
        stderr.contains("not bound to the live manifest generation chain")
            && stderr.contains("16394"),
        "{stderr}"
    );
}

// ---------------------------------------------------------------------------
// WAL-assisted WALGEN generation-stamp binding tests (`--wal-dir` over a
// stamped PGDATA columnar table directory).
// ---------------------------------------------------------------------------

const SMGR_RMID: u8 = 2;
const SMGR_TABLE_DIR_GEN: u8 = 0x80;
const SMGR_CREATE_TABLE_DIR: u8 = 0x70;

fn append_table_dir_gen(seg: &mut TestWalSeg, dir: DirLoc, stamp: &WalGen) -> u64 {
    let mut payload = Vec::new();
    payload.extend_from_slice(&dir.spc.to_ne_bytes());
    payload.extend_from_slice(&dir.db.to_ne_bytes());
    payload.extend_from_slice(&dir.relnumber.to_ne_bytes());
    payload.extend_from_slice(&stamp.payload());
    // Include XLR_SPECIAL_REL_UPDATE (0x01 in the low info nibble) to verify
    // the scanner masks the info nibble like storage_xlog/smgr_redo.
    seg.append(
        SMGR_RMID,
        SMGR_TABLE_DIR_GEN | 0x01,
        0,
        &wal_main_data_body(&payload),
    )
}

fn append_raw_table_dir_gen(seg: &mut TestWalSeg, payload: &[u8]) -> u64 {
    seg.append(
        SMGR_RMID,
        SMGR_TABLE_DIR_GEN,
        0,
        &wal_main_data_body(payload),
    )
}

fn write_walgen_stamp(dir: &Path, stamp: &WalGen) {
    write_file(&dir.join(WALGEN_FILE_NAME), stamp.encode().as_bytes());
}

/// Rewrite `manifest-<gen>.pgrcm` with a stamped header, refresh `sections`
/// and `CURRENT` to name it, and write a matching `WALGEN` stamp.
fn write_walgen_generation(
    mdir: &Path,
    template_manifest: &[u8],
    gen: u64,
    prev_gen: u64,
    publisher: u64,
    base_publisher: u64,
) {
    let mut manifest = Manifest::decode(template_manifest).expect("decode template manifest");
    manifest.header.gen = gen;
    manifest.header.prev_gen = prev_gen;
    manifest.header.publisher_fxid = publisher;
    manifest.header.reserved |= MANIFEST_RESERVED_WALGEN;
    let bytes = manifest.encode();
    let mcrc = manifest_crc(&bytes);
    write_file(&mdir.join(format!("manifest-{gen}.pgrcm")), &bytes);
    let sections = assemble(&manifest, mcrc, &[]).expect("assemble sections");
    write_file(&mdir.join(format!("sections-{gen}.pgrcx")), &sections);
    let current = CommitPointer::new(gen, bytes.len() as u64, mcrc).encode();
    write_file(&mdir.join("CURRENT"), &current);
    write_walgen_stamp(
        mdir,
        &WalGen {
            gen,
            publisher_fxid: publisher,
            base_gen: prev_gen,
            base_publisher_fxid: base_publisher,
        },
    );
}

struct WalGenFixture {
    dir: TempDir,
    mdir: PathBuf,
    wal_dir: PathBuf,
}

/// Stamped 3-generation columnar table directory (gen1 publisher 7, gen2
/// publisher 8, gen3 publisher 9) with matching WAL TABLE_DIR_GEN records.
fn walgen_fixture(label: &str, with_wal_records: bool) -> WalGenFixture {
    let dir = simple_valid_cluster(label);
    let mdir = dir.path().join("base/5/pgrc_16393");
    write_minimal_pgrc_dir(&mdir, 16393, true);
    let template = copy_file_bytes(&mdir.join("manifest-1.pgrcm"));
    write_walgen_generation(&mdir, &template, 1, 0, 7, 0);
    write_walgen_generation(&mdir, &template, 2, 1, 8, 7);
    write_walgen_generation(&mdir, &template, 3, 2, 9, 8);
    let wal_dir = dir.path().join("wal_input");
    std::fs::create_dir_all(&wal_dir).expect("create wal_input");
    let mut seg = TestWalSeg::new(1, 1);
    if with_wal_records {
        let _ = append_table_dir_gen(
            &mut seg,
            REF_DIR,
            &WalGen {
                gen: 1,
                publisher_fxid: 7,
                base_gen: 0,
                base_publisher_fxid: 0,
            },
        );
        let _ = append_table_dir_gen(
            &mut seg,
            REF_DIR,
            &WalGen {
                gen: 2,
                publisher_fxid: 8,
                base_gen: 1,
                base_publisher_fxid: 7,
            },
        );
        let _ = append_table_dir_gen(
            &mut seg,
            REF_DIR,
            &WalGen {
                gen: 3,
                publisher_fxid: 9,
                base_gen: 2,
                base_publisher_fxid: 8,
            },
        );
    } else {
        let _ = seg.append(0, 0x30, 0, &wal_main_data_body(&1u32.to_ne_bytes()));
    }
    let _ = write_wal_segment(&wal_dir, 1, 1, &seg);
    WalGenFixture { dir, mdir, wal_dir }
}

fn run_walgen_check(fx: &WalGenFixture) -> (String, String, i32) {
    run(&[
        "--check",
        "--wal-dir",
        fx.wal_dir.to_str().expect("wal path"),
        fx.dir.path_str(),
    ])
}

#[test]
fn walgen_check_binds_clean_multi_generation_chain_and_is_read_only() {
    let fx = walgen_fixture("walgen-clean", true);
    let before = snapshot_tree(fx.dir.path());
    let (stdout, stderr, code) = run_walgen_check(&fx);
    assert_eq!(code, 0, "{stderr}");
    assert_eq!(stderr, "");
    assert!(
        stdout.contains("Columnar WAL generation records: 3\n"),
        "{stdout}"
    );
    assert!(
        stdout.contains("Columnar WAL generations bound: 3\n"),
        "{stdout}"
    );
    assert!(
        stdout.contains("Columnar WAL generations missing: 0\n"),
        "{stdout}"
    );
    assert!(
        stdout.contains("Bad columnar WAL generations: 0\n"),
        "{stdout}"
    );
    assert_eq!(
        before,
        snapshot_tree(fx.dir.path()),
        "WAL generation binding check must be read-only"
    );

    let (stdout, stderr, code) = run(&[
        "--check",
        "--verbose",
        "--wal-dir",
        fx.wal_dir.to_str().expect("wal path"),
        fx.dir.path_str(),
    ]);
    assert_eq!(code, 0, "{stderr}");
    assert!(stdout.contains("Columnar WAL generations bound: 3\n"));
    assert!(
        stderr.contains("WAL generations 1..=3 bound to WALGEN stamp and CURRENT manifest-3"),
        "{stderr}"
    );
}

#[test]
fn walgen_check_detects_missing_stamped_walgen_with_and_without_wal_records() {
    // Missing WALGEN even when the provided WAL has no TABLE_DIR_GEN records.
    let fx = walgen_fixture("walgen-missing-no-records", false);
    std::fs::remove_file(fx.mdir.join(WALGEN_FILE_NAME)).expect("remove WALGEN");
    let (stdout, stderr, code) = run_walgen_check(&fx);
    assert_eq!(code, 1);
    assert!(
        stderr.contains("missing_generation")
            && stderr.contains("has no WALGEN stamp for its stamped effective generation 3")
            && stderr.contains("MANIFEST_RESERVED_WALGEN"),
        "{stderr}"
    );
    assert!(
        stdout.contains("Columnar WAL generation records: 0\n"),
        "{stdout}"
    );
    assert!(
        stdout.contains("Columnar WAL generations missing: 1\n"),
        "{stdout}"
    );
    assert!(
        stdout.contains("Bad columnar WAL generations: 1\n"),
        "{stdout}"
    );

    // Missing WALGEN with matching WAL records.
    let fx = walgen_fixture("walgen-missing-with-records", true);
    std::fs::remove_file(fx.mdir.join(WALGEN_FILE_NAME)).expect("remove WALGEN");
    let (stdout, stderr, code) = run_walgen_check(&fx);
    assert_eq!(code, 1);
    assert!(
        stderr.contains("has no WALGEN stamp for its stamped effective generation 3"),
        "{stderr}"
    );
    assert!(stdout.contains("Columnar WAL generation records: 3\n"));
    assert!(
        stdout.contains("Columnar WAL generations missing: 1\n"),
        "{stdout}"
    );
    assert!(
        stdout.contains("Bad columnar WAL generations: 1\n"),
        "{stdout}"
    );
}

#[test]
fn walgen_check_detects_tampered_or_stale_walgen_stamp() {
    // Stale WALGEN (gen2) against effective manifest/MANIFEST and WAL gen3.
    let fx = walgen_fixture("walgen-stale-stamp", true);
    write_walgen_stamp(
        &fx.mdir,
        &WalGen {
            gen: 2,
            publisher_fxid: 8,
            base_gen: 1,
            base_publisher_fxid: 7,
        },
    );
    let (stdout, stderr, code) = run_walgen_check(&fx);
    assert_eq!(code, 1);
    assert!(
        stderr.contains(
            "WALGEN stamp is stale: newest entry generation 2 is below effective generation 3"
        ),
        "{stderr}"
    );
    assert!(
        stderr.contains("do not match latest WAL generation record gen 3"),
        "{stderr}"
    );
    assert!(
        stdout.contains("Bad columnar WAL generations: 2\n"),
        "{stdout}"
    );
    assert!(
        stdout.contains("Columnar WAL generations bound: 0\n"),
        "{stdout}"
    );

    // Tampered publisher in an otherwise well-formed stamp.
    let fx = walgen_fixture("walgen-tampered-publisher", true);
    write_walgen_stamp(
        &fx.mdir,
        &WalGen {
            gen: 3,
            publisher_fxid: 99,
            base_gen: 2,
            base_publisher_fxid: 8,
        },
    );
    let (stdout, stderr, code) = run_walgen_check(&fx);
    assert_eq!(code, 1);
    assert!(
        stderr.contains(
            "WALGEN entry generation 3 publisher 99 disagrees with manifest-3.pgrcm publisher 9"
        ),
        "{stderr}"
    );
    assert!(
        stderr.contains("do not match latest WAL generation record gen 3 publisher 9"),
        "{stderr}"
    );
    assert!(!stdout.contains("Bad columnar WAL generations: 0\n"));

    // Corrupt stamp text.
    let fx = walgen_fixture("walgen-corrupt-stamp", true);
    write_file(&fx.mdir.join(WALGEN_FILE_NAME), b"pgrc-walgen 1\n3");
    let (_, stderr, code) = run_walgen_check(&fx);
    assert_eq!(code, 1);
    assert!(
        stderr.contains("WALGEN generation stamp is corrupt or truncated")
            && stderr.contains("WALGEN stamp")
            && stderr.contains("corrupt or truncated"),
        "{stderr}"
    );
}

#[test]
fn walgen_check_detects_wal_generation_ahead_behind_base_and_publisher_mismatch() {
    // WAL behind live manifest: only gens 1-2 supplied for effective gen3.
    let fx = walgen_fixture("walgen-wal-behind", true);
    let wal_dir2 = fx.dir.path().join("wal_behind");
    std::fs::create_dir_all(&wal_dir2).expect("create wal_behind");
    let mut seg = TestWalSeg::new(1, 1);
    let _ = append_table_dir_gen(
        &mut seg,
        REF_DIR,
        &WalGen {
            gen: 1,
            publisher_fxid: 7,
            base_gen: 0,
            base_publisher_fxid: 0,
        },
    );
    let _ = append_table_dir_gen(
        &mut seg,
        REF_DIR,
        &WalGen {
            gen: 2,
            publisher_fxid: 8,
            base_gen: 1,
            base_publisher_fxid: 7,
        },
    );
    let _ = write_wal_segment(&wal_dir2, 1, 1, &seg);
    let (stdout, stderr, code) = run(&[
        "--check",
        "--wal-dir",
        wal_dir2.to_str().expect("wal path"),
        fx.dir.path_str(),
    ]);
    assert_eq!(code, 1);
    assert!(
        stderr.contains("latest WAL generation record gen 2")
            && stderr.contains("is behind live effective generation 3"),
        "{stderr}"
    );
    assert!(!stdout.contains("Bad columnar WAL generations: 0\n"));

    // WAL ahead of live effective generation 3 (gen4 base3 record).
    let fx = walgen_fixture("walgen-wal-ahead", true);
    let wal_dir2 = fx.dir.path().join("wal_ahead");
    std::fs::create_dir_all(&wal_dir2).expect("create wal_ahead");
    let mut seg = TestWalSeg::new(1, 1);
    for (gen, pub_, base, base_pub) in [(1, 7, 0, 0), (2, 8, 1, 7), (3, 9, 2, 8), (4, 10, 3, 9)] {
        let _ = append_table_dir_gen(
            &mut seg,
            REF_DIR,
            &WalGen {
                gen,
                publisher_fxid: pub_,
                base_gen: base,
                base_publisher_fxid: base_pub,
            },
        );
    }
    let _ = write_wal_segment(&wal_dir2, 1, 1, &seg);
    let (stdout, stderr, code) = run(&[
        "--check",
        "--wal-dir",
        wal_dir2.to_str().expect("wal path"),
        fx.dir.path_str(),
    ]);
    assert_eq!(code, 1);
    assert!(
        stderr.contains("missing_generation")
            && stderr.contains("gen 4")
            && stderr.contains("is ahead of live effective generation 3"),
        "{stderr}"
    );
    assert!(
        stdout.contains("Columnar WAL generations missing: 1\n"),
        "{stdout}"
    );
    assert!(!stdout.contains("Bad columnar WAL generations: 0\n"));

    // Dispatching publisher/base mismatch against the live manifest.
    let fx = walgen_fixture("walgen-mismatch-base", true);
    // Rewrite stamp and manifest-3 to a wrong base (gen1 instead of gen2),
    // keeping the WAL record at the canonical gen3 base2.
    write_walgen_stamp(
        &fx.mdir,
        &WalGen {
            gen: 3,
            publisher_fxid: 9,
            base_gen: 1,
            base_publisher_fxid: 7,
        },
    );
    let (_, stderr, code) = run_walgen_check(&fx);
    assert_eq!(code, 1);
    assert!(
        stderr.contains("WALGEN base generation 1 disagrees with manifest-3.pgrcm prev_gen 2"),
        "{stderr}"
    );

    // Base publisher disagreeing with the base WAL record.
    let fx = walgen_fixture("walgen-wrong-base-publisher", true);
    let wal_dir2 = fx.dir.path().join("wal_bad_base_pub");
    std::fs::create_dir_all(&wal_dir2).expect("create wal_bad_base_pub");
    let mut seg = TestWalSeg::new(1, 1);
    for (gen, pub_, base, base_pub) in [(1, 7, 0, 0), (2, 8, 1, 7), (3, 9, 2, 999)] {
        let _ = append_table_dir_gen(
            &mut seg,
            REF_DIR,
            &WalGen {
                gen,
                publisher_fxid: pub_,
                base_gen: base,
                base_publisher_fxid: base_pub,
            },
        );
    }
    let _ = write_wal_segment(&wal_dir2, 1, 1, &seg);
    let (_, stderr, code) = run(&[
        "--check",
        "--wal-dir",
        wal_dir2.to_str().expect("wal path"),
        fx.dir.path_str(),
    ]);
    assert_eq!(code, 1);
    assert!(
        stderr.contains("WAL generation 3 base generation 2 publisher 999 disagrees with WAL generation 2 publisher 8"),
        "{stderr}"
    );
}

#[test]
fn walgen_check_binds_canonical_chain_and_ignores_aborted_duplicate_generation_records() {
    // An aborted/failed publisher can leave a TABLE_DIR_GEN WAL record for a
    // generation that a later publisher retries with a different publisher
    // fxid. live manifests/WALGEN select the canonical chain; off-chain
    // duplicates must not fail or inflate the bound count.
    let fx = walgen_fixture("walgen-abandoned-dup", true);
    let wal_dir2 = fx.dir.path().join("wal_abandoned");
    std::fs::create_dir_all(&wal_dir2).expect("create wal_abandoned");
    let mut seg = TestWalSeg::new(1, 1);
    let stamps = [
        (1, 7, 0, 0),
        (2, 99, 1, 7), // abandoned aborted-publish branch for gen2
        (2, 8, 1, 7),  // canonical committed gen2
        (3, 9, 2, 8),  // canonical gen3 matching live manifest/WALGEN
        (3, 77, 2, 8), // abandoned duplicate at the newest live gen
    ];
    for (gen, pub_, base, base_pub) in stamps {
        let _ = append_table_dir_gen(
            &mut seg,
            REF_DIR,
            &WalGen {
                gen,
                publisher_fxid: pub_,
                base_gen: base,
                base_publisher_fxid: base_pub,
            },
        );
    }
    let _ = write_wal_segment(&wal_dir2, 1, 1, &seg);
    let (stdout, stderr, code) = run(&[
        "--check",
        "--verbose",
        "--wal-dir",
        wal_dir2.to_str().expect("wal path"),
        fx.dir.path_str(),
    ]);
    assert_eq!(code, 0, "{stderr}");
    assert!(
        stdout.contains("Columnar WAL generations bound: 3\n"),
        "{stdout}"
    );
    assert!(
        stderr.contains("ignored 2 off-chain TABLE_DIR_GEN record(s)"),
        "{stderr}"
    );
}

#[test]
fn walgen_check_detects_missing_intermediate_generation_in_wal_chain() {
    let fx = walgen_fixture("walgen-missing-intermediate", true);
    let wal_dir2 = fx.dir.path().join("wal_gap");
    std::fs::create_dir_all(&wal_dir2).expect("create wal_gap");
    let mut seg = TestWalSeg::new(1, 1);
    let _ = append_table_dir_gen(
        &mut seg,
        REF_DIR,
        &WalGen {
            gen: 1,
            publisher_fxid: 7,
            base_gen: 0,
            base_publisher_fxid: 0,
        },
    );
    // gen2 is omitted; gen3 chains on base gen2, which is inside the observed
    // WAL range -> missing intermediate generation.
    let _ = append_table_dir_gen(
        &mut seg,
        REF_DIR,
        &WalGen {
            gen: 3,
            publisher_fxid: 9,
            base_gen: 2,
            base_publisher_fxid: 8,
        },
    );
    let _ = write_wal_segment(&wal_dir2, 1, 1, &seg);
    let (stdout, stderr, code) = run(&[
        "--check",
        "--wal-dir",
        wal_dir2.to_str().expect("wal path"),
        fx.dir.path_str(),
    ]);
    assert_eq!(code, 1);
    assert!(
        stderr.contains("missing_generation")
            && stderr.contains("chains on base generation 2 which is missing from the provided WAL generation chain"),
        "{stderr}"
    );
    assert!(
        stdout.contains("Columnar WAL generations missing: 1\n"),
        "{stdout}"
    );
    assert!(!stdout.contains("Bad columnar WAL generations: 0\n"));
}

#[test]
fn walgen_check_allows_legacy_unstamped_and_skips_other_records() {
    // Legacy directory: manifest reserved=0, no WALGEN, no TABLE_DIR_GEN.
    let dir = simple_valid_cluster("walgen-legacy");
    let mdir = dir.path().join("base/5/pgrc_16393");
    write_minimal_pgrc_dir(&mdir, 16393, true);
    assert!(!mdir.join(WALGEN_FILE_NAME).exists());
    let wal_dir = dir.path().join("wal_input");
    std::fs::create_dir_all(&wal_dir).expect("create wal_input");
    let mut seg = TestWalSeg::new(1, 1);
    // Other SMGR info (CREATE_TABLE_DIR 0x70) and other RM at info 0x80 with
    // garbage payloads must be skipped without decoding.
    let _ = seg.append(
        SMGR_RMID,
        SMGR_CREATE_TABLE_DIR,
        0,
        &wal_main_data_body(b"garbage"),
    );
    let _ = seg.append(150, 0x80, 0, &wal_main_data_body(b"not a bulk rows record"));
    let _ = write_wal_segment(&wal_dir, 1, 1, &seg);
    let (stdout, stderr, code) = run(&[
        "--check",
        "--wal-dir",
        wal_dir.to_str().expect("wal path"),
        dir.path_str(),
    ]);
    assert_eq!(code, 0, "{stderr}");
    assert_eq!(stderr, "");
    assert!(
        stdout.contains("Columnar WAL generation records: 0\n"),
        "{stdout}"
    );
    assert!(
        stdout.contains("Columnar WAL generations missing: 0\n"),
        "{stdout}"
    );
    assert!(
        stdout.contains("Bad columnar WAL generations: 0\n"),
        "{stdout}"
    );

    // Clean stamped table with unrelated SMGR/other-RM records appended still
    // binds only its three real TABLE_DIR_GEN records.
    let fx = walgen_fixture("walgen-unrelated", true);
    let wal_dir2 = fx.dir.path().join("wal_unrelated");
    std::fs::create_dir_all(&wal_dir2).expect("create wal_unrelated");
    let mut seg = TestWalSeg::new(1, 1);
    let _ = seg.append(
        SMGR_RMID,
        SMGR_CREATE_TABLE_DIR,
        0,
        &wal_main_data_body(b"garbage"),
    );
    let _ = seg.append(0, SMGR_TABLE_DIR_GEN, 0, &wal_main_data_body(b"other rm"));
    for (gen, pub_, base, base_pub) in [(1, 7, 0, 0), (2, 8, 1, 7), (3, 9, 2, 8)] {
        let _ = append_table_dir_gen(
            &mut seg,
            REF_DIR,
            &WalGen {
                gen,
                publisher_fxid: pub_,
                base_gen: base,
                base_publisher_fxid: base_pub,
            },
        );
    }
    let _ = write_wal_segment(&wal_dir2, 1, 1, &seg);
    let (stdout, stderr, code) = run(&[
        "--check",
        "--wal-dir",
        wal_dir2.to_str().expect("wal path"),
        fx.dir.path_str(),
    ]);
    assert_eq!(code, 0, "{stderr}");
    assert_eq!(stderr, "");
    assert!(
        stdout.contains("Columnar WAL generation records: 3\n"),
        "{stdout}"
    );
    assert!(
        stdout.contains("Columnar WAL generations bound: 3\n"),
        "{stdout}"
    );
    assert!(
        stdout.contains("Bad columnar WAL generations: 0\n"),
        "{stdout}"
    );
}

#[test]
fn walgen_check_rejects_malformed_and_structurally_invalid_records() {
    // Truncated payload (10 bytes instead of 44).
    let fx = walgen_fixture("walgen-malformed-short", true);
    let wal_dir2 = fx.dir.path().join("wal_short");
    std::fs::create_dir_all(&wal_dir2).expect("create wal_short");
    let mut seg = TestWalSeg::new(1, 1);
    let _ = append_raw_table_dir_gen(&mut seg, &[0xAB; 10]);
    let _ = write_wal_segment(&wal_dir2, 1, 1, &seg);
    let (stdout, stderr, code) = run(&[
        "--check",
        "--wal-dir",
        wal_dir2.to_str().expect("wal path"),
        fx.dir.path_str(),
    ]);
    assert_eq!(code, 1);
    assert!(
        stderr.contains("malformed SMGR TABLE_DIR_GEN record at LSN ")
            && stderr.contains("payload is 10 bytes (expected 44"),
        "{stderr}"
    );
    assert!(
        stdout.contains("Columnar WAL generation records: 1\n"),
        "{stdout}"
    );
    assert!(
        stdout.contains("Bad columnar WAL generations: 1\n"),
        "{stdout}"
    );

    // Structurally invalid WalGen payload (generation 0, publisher 0).
    let fx = walgen_fixture("walgen-malformed-gen0", true);
    let wal_dir2 = fx.dir.path().join("wal_gen0");
    std::fs::create_dir_all(&wal_dir2).expect("create wal_gen0");
    let mut seg = TestWalSeg::new(1, 1);
    let mut payload = Vec::new();
    payload.extend_from_slice(&REF_DIR.spc.to_ne_bytes());
    payload.extend_from_slice(&REF_DIR.db.to_ne_bytes());
    payload.extend_from_slice(&REF_DIR.relnumber.to_ne_bytes());
    payload.extend_from_slice(
        &WalGen {
            gen: 0,
            publisher_fxid: 7,
            base_gen: 0,
            base_publisher_fxid: 0,
        }
        .payload(),
    );
    let _ = append_raw_table_dir_gen(&mut seg, &payload);
    let _ = write_wal_segment(&wal_dir2, 1, 1, &seg);
    let (stdout, stderr, code) = run(&[
        "--check",
        "--wal-dir",
        wal_dir2.to_str().expect("wal path"),
        fx.dir.path_str(),
    ]);
    assert_eq!(code, 1);
    assert!(
        stderr.contains("malformed SMGR TABLE_DIR_GEN record at LSN ")
            && stderr.contains("generation 0"),
        "{stderr}"
    );
    assert!(
        stdout.contains("Bad columnar WAL generations: 1\n"),
        "{stdout}"
    );
    // The stamped table has no valid WAL records to bind but still validates
    // its own WALGEN/manifest chain cleanly (zero bound, no extra errors).
    assert!(
        stdout.contains("Columnar WAL generations bound: 0\n"),
        "{stdout}"
    );
}

// W165 offline publisher commit-status awareness (pg_xact + shutdown
// pg_control nextXid) tests.
const T_CLOG_XACTS_PER_PAGE: u32 = BLCKSZ as u32 * 4;
const T_CLOG_PAGES_PER_SEGMENT: u32 = 32;

fn set_control_next_xid(dir: &Path, next_xid: u64) {
    let (mut cf, crc_ok) = read_control(dir);
    assert!(crc_ok, "fixture control crc");
    cf.checkPointCopy.nextXid = types_core::FullTransactionId::from_u64(next_xid);
    write_control_file_data(dir, &cf);
}

fn set_control_state(dir: &Path, state: i32) {
    let (mut cf, crc_ok) = read_control(dir);
    assert!(crc_ok, "fixture control crc");
    cf.state = state;
    write_control_file_data(dir, &cf);
}

fn set_pg_xact_status(dir: &Path, xid: u32, status: u8) {
    let page = xid / T_CLOG_XACTS_PER_PAGE;
    let segno = page / T_CLOG_PAGES_PER_SEGMENT;
    let rpageno = (page % T_CLOG_PAGES_PER_SEGMENT) as usize;
    let path = dir.join(format!("pg_xact/{segno:04X}"));
    let mut bytes = match std::fs::read(&path) {
        Ok(b) => b,
        Err(_) => vec![0u8; (rpageno + 1) * BLCKSZ],
    };
    let need = (rpageno + 1) * BLCKSZ;
    if bytes.len() < need {
        bytes.resize(need, 0);
    }
    let byte = ((xid % T_CLOG_XACTS_PER_PAGE) / 4) as usize;
    let shift = (xid % 4) * 2;
    let idx = rpageno * BLCKSZ + byte;
    bytes[idx] = (bytes[idx] & !(0b11u8 << shift)) | (status << shift);
    write_file(&path, &bytes);
}

fn write_walgen_segment(dir: &Path, subdir: &str, stamps: &[(u64, u64, u64, u64)]) -> PathBuf {
    let wal_dir = dir.join(subdir);
    std::fs::create_dir_all(&wal_dir).expect("create wal dir");
    let mut seg = TestWalSeg::new(1, 1);
    for &(gen, pub_, base, base_pub) in stamps {
        let _ = append_table_dir_gen(
            &mut seg,
            REF_DIR,
            &WalGen {
                gen,
                publisher_fxid: pub_,
                base_gen: base,
                base_publisher_fxid: base_pub,
            },
        );
    }
    let _ = write_wal_segment(&wal_dir, 1, 1, &seg);
    wal_dir
}

fn canonical_plus_ahead(ahead_publisher: u64) -> Vec<(u64, u64, u64, u64)> {
    vec![
        (1, 7, 0, 0),
        (2, 8, 1, 7),
        (3, 9, 2, 8),
        (4, ahead_publisher, 3, 9),
    ]
}

fn run_check_wal(dir: &Path, wal_dir: &Path, verbose: bool) -> (String, String, i32) {
    let mut args = vec!["--check"];
    if verbose {
        args.push("--verbose");
    }
    args.extend([
        "--wal-dir",
        wal_dir.to_str().expect("wal path"),
        dir.to_str().expect("pgdata path"),
    ]);
    run(&args)
}

#[test]
fn walgen_check_ignores_ahead_aborted_publisher_records_with_diagnostics() {
    for (label, clog_status, state, prepared) in [
        ("walgen-aborted-explicit", 2u8, DB_SHUTDOWNED, false),
        ("walgen-aborted-crash-implicit", 0u8, DB_SHUTDOWNED, false),
    ] {
        let fx = walgen_fixture(label, true);
        let wal_dir = write_walgen_segment(
            fx.dir.path(),
            "wal_aborted_ahead",
            &[
                (1, 7, 0, 0),
                (2, 8, 1, 7),
                (3, 9, 2, 8),
                (4, 10, 3, 9),
                (5, 10, 4, 10),
            ],
        );
        set_control_state(fx.dir.path(), state);
        set_control_next_xid(fx.dir.path(), 20);
        set_pg_xact_status(fx.dir.path(), 10, clog_status);
        if prepared {
            write_file(
                &fx.dir.path().join("pg_twophase/000000000000000A"),
                b"prepared",
            );
        }
        let before = snapshot_tree(fx.dir.path());
        let (stdout, stderr, code) = run_check_wal(fx.dir.path(), &wal_dir, false);
        assert_eq!(code, 0, "{label}: {stderr}");
        assert_eq!(stderr, "", "{label}: non-verbose stderr");
        assert!(
            stdout.contains("Columnar WAL generation records: 5\n"),
            "{label}: {stdout}"
        );
        assert!(
            stdout.contains("Columnar WAL generations bound: 3\n"),
            "{label}: {stdout}"
        );
        assert!(
            stdout.contains("Columnar WAL generations missing: 0\n"),
            "{label}: {stdout}"
        );
        assert!(
            stdout.contains("Columnar WAL aborted generation records ignored: 2\n"),
            "{label}: {stdout}"
        );
        assert!(
            stdout.contains("Bad columnar WAL generations: 0\n"),
            "{label}: {stdout}"
        );
        assert_eq!(
            before,
            snapshot_tree(fx.dir.path()),
            "{label}: --check with aborted ahead records must be read-only"
        );

        let (_, verbose_err, verbose_code) = run_check_wal(fx.dir.path(), &wal_dir, true);
        assert_eq!(verbose_code, 0, "{label}: {verbose_err}");
        assert!(
            verbose_err.contains(
                "ignored 2 TABLE_DIR_GEN WAL record(s) from provably aborted publisher(s) ahead of effective generation 3"
            ) && verbose_err.contains("gen 4 publisher fxid 10")
                && verbose_err.contains("gen 5 publisher fxid 10"),
            "{label}: {verbose_err}"
        );
    }
}

#[test]
fn walgen_check_refuses_ahead_committed_in_progress_prepared_or_unknown_publishers() {
    // Committed publisher ahead of effective: still missing published files.
    let fx = walgen_fixture("walgen-ahead-committed", true);
    let wal_dir = write_walgen_segment(
        fx.dir.path(),
        "wal_ahead_committed",
        &canonical_plus_ahead(10),
    );
    set_control_next_xid(fx.dir.path(), 20);
    set_pg_xact_status(fx.dir.path(), 10, 1);
    let (stdout, stderr, code) = run_check_wal(fx.dir.path(), &wal_dir, false);
    assert_eq!(code, 1);
    assert!(
        stderr.contains("missing_generation")
            && stderr.contains("gen 4")
            && stderr.contains("is ahead of live effective generation 3")
            && stderr.contains("publisher fxid 10 status committed")
            && stderr.contains("pg_xact marks xid 10 committed"),
        "{stderr}"
    );
    assert!(
        stdout.contains("Columnar WAL aborted generation records ignored: 0\n"),
        "{stdout}"
    );
    assert!(
        stdout.contains("Columnar WAL generations missing: 1\n"),
        "{stdout}"
    );
    assert!(!stdout.contains("Bad columnar WAL generations: 0\n"));

    // In-progress CLOG status in a recovery/standby shutdown image could still
    // commit upstream: fail closed.
    let fx = walgen_fixture("walgen-ahead-in-progress-recovery", true);
    let wal_dir = write_walgen_segment(
        fx.dir.path(),
        "wal_ahead_in_progress",
        &canonical_plus_ahead(10),
    );
    set_control_state(fx.dir.path(), DB_SHUTDOWNED_IN_RECOVERY);
    set_control_next_xid(fx.dir.path(), 20);
    set_pg_xact_status(fx.dir.path(), 10, 0);
    let (stdout, stderr, code) = run_check_wal(fx.dir.path(), &wal_dir, false);
    assert_eq!(code, 1);
    assert!(
        stderr.contains("is ahead of live effective generation 3")
            && stderr.contains("publisher fxid 10 status in-progress")
            && stderr.contains("not a clean primary shutdown"),
        "{stderr}"
    );
    assert!(
        stdout.contains("Columnar WAL aborted generation records ignored: 0\n"),
        "{stdout}"
    );

    // Prepared transaction: in-progress status is ambiguous (could commit).
    let fx = walgen_fixture("walgen-ahead-prepared", true);
    let wal_dir = write_walgen_segment(
        fx.dir.path(),
        "wal_ahead_prepared",
        &canonical_plus_ahead(10),
    );
    set_control_state(fx.dir.path(), DB_SHUTDOWNED);
    set_control_next_xid(fx.dir.path(), 20);
    set_pg_xact_status(fx.dir.path(), 10, 0);
    write_file(
        &fx.dir.path().join("pg_twophase/000000000000000A"),
        b"prepared",
    );
    let (stdout, stderr, code) = run_check_wal(fx.dir.path(), &wal_dir, false);
    assert_eq!(code, 1);
    assert!(
        stderr.contains("publisher fxid 10 status in-progress")
            && stderr.contains("prepared-transaction state file exists"),
        "{stderr}"
    );
    assert!(
        stdout.contains("Columnar WAL aborted generation records ignored: 0\n"),
        "{stdout}"
    );

    // No pg_xact evidence (session evidence still required): fail closed.
    let fx = walgen_fixture("walgen-ahead-no-clog", true);
    let wal_dir = write_walgen_segment(
        fx.dir.path(),
        "wal_ahead_no_clog",
        &canonical_plus_ahead(10),
    );
    set_control_next_xid(fx.dir.path(), 20);
    let (stdout, stderr, code) = run_check_wal(fx.dir.path(), &wal_dir, false);
    assert_eq!(code, 1);
    assert!(
        stderr.contains("publisher fxid 10 status unknown")
            && stderr.contains("pg_xact status for xid 10 unavailable"),
        "{stderr}"
    );
    assert!(
        stdout.contains("Columnar WAL aborted generation records ignored: 0\n"),
        "{stdout}"
    );

    // Truncated CLOG page (crash during SLRU write/truncation) is unknown.
    let fx = walgen_fixture("walgen-ahead-truncated-clog", true);
    let wal_dir = write_walgen_segment(
        fx.dir.path(),
        "wal_ahead_truncated_clog",
        &canonical_plus_ahead(10),
    );
    set_control_next_xid(fx.dir.path(), 20);
    write_file(&fx.dir.path().join("pg_xact/0000"), &[0u8; 7]);
    let (stdout, stderr, code) = run_check_wal(fx.dir.path(), &wal_dir, false);
    assert_eq!(code, 1);
    assert!(
        stderr.contains("publisher fxid 10 status unknown")
            && stderr.contains("could not read full SLRU page"),
        "{stderr}"
    );
    assert!(
        stdout.contains("Columnar WAL aborted generation records ignored: 0\n"),
        "{stdout}"
    );

    // Recycled epoch/fxid not matching pg_control nextXid is unknown even if
    // the reused CLOG slot says aborted.
    let fx = walgen_fixture("walgen-ahead-epoch-aliased", true);
    let aliased_publisher = 0x0000_0001_0000_000A;
    let wal_dir = write_walgen_segment(
        fx.dir.path(),
        "wal_ahead_epoch",
        &canonical_plus_ahead(aliased_publisher),
    );
    set_control_next_xid(fx.dir.path(), 20);
    set_pg_xact_status(fx.dir.path(), 10, 2);
    let (stdout, stderr, code) = run_check_wal(fx.dir.path(), &wal_dir, false);
    assert_eq!(code, 1);
    assert!(
        stderr.contains("status unknown")
            && stderr.contains("not below pg_control checkpoint nextXid"),
        "{stderr}"
    );
    assert!(
        stdout.contains("Columnar WAL aborted generation records ignored: 0\n"),
        "{stdout}"
    );

    // An aborted ahead record must not mask a conflicting committed ahead
    // record at the same generation.
    let fx = walgen_fixture("walgen-ahead-aborted-plus-committed", true);
    let wal_dir = write_walgen_segment(
        fx.dir.path(),
        "wal_ahead_conflict",
        &[
            (1, 7, 0, 0),
            (2, 8, 1, 7),
            (3, 9, 2, 8),
            (4, 10, 3, 9), // aborted ahead branch
            (4, 11, 3, 9), // committed ahead branch
        ],
    );
    set_control_next_xid(fx.dir.path(), 20);
    set_pg_xact_status(fx.dir.path(), 10, 2);
    set_pg_xact_status(fx.dir.path(), 11, 1);
    let (stdout, stderr, code) = run_check_wal(fx.dir.path(), &wal_dir, false);
    assert_eq!(code, 1);
    assert!(
        stderr.contains("publisher fxid 11 status committed")
            && stderr.contains("is ahead of live effective generation 3"),
        "{stderr}"
    );
    assert!(
        stdout.contains("Columnar WAL aborted generation records ignored: 1\n"),
        "{stdout}"
    );
    assert!(
        stdout.contains("Columnar WAL generations missing: 1\n"),
        "{stdout}"
    );
}

#[test]
fn walgen_check_aborted_ahead_does_not_mask_malformed_or_conflicting_duplicate_records() {
    // Malformed record alongside a provably aborted ahead record still fails.
    let fx = walgen_fixture("walgen-aborted-plus-malformed", true);
    let wal_dir = write_walgen_segment(
        fx.dir.path(),
        "wal_aborted_malformed",
        &canonical_plus_ahead(10),
    );
    let mut seg = TestWalSeg::new(1, 2);
    let _ = append_raw_table_dir_gen(&mut seg, &[0xAB; 10]);
    let _ = write_wal_segment(&wal_dir, 1, 2, &seg);
    set_control_next_xid(fx.dir.path(), 20);
    set_pg_xact_status(fx.dir.path(), 10, 2);
    let (stdout, stderr, code) = run_check_wal(fx.dir.path(), &wal_dir, false);
    assert_eq!(code, 1);
    assert!(
        stderr.contains("malformed SMGR TABLE_DIR_GEN record at LSN ")
            && stderr.contains("payload is 10 bytes (expected 44"),
        "{stderr}"
    );
    assert!(
        stdout.contains("Bad columnar WAL generations: 1\n"),
        "{stdout}"
    );

    // Conflicting duplicate TABLE_DIR_GEN records at the same LSN in two WAL
    // directories still fail in the scanner even with aborted publisher
    // evidence present.
    let fx = walgen_fixture("walgen-aborted-conflicting-dup", true);
    let wal_a = write_walgen_segment(fx.dir.path(), "wal_conflict_a", &canonical_plus_ahead(10));
    let wal_b = write_walgen_segment(fx.dir.path(), "wal_conflict_b", &canonical_plus_ahead(11));
    set_control_next_xid(fx.dir.path(), 20);
    set_pg_xact_status(fx.dir.path(), 10, 2);
    set_pg_xact_status(fx.dir.path(), 11, 2);
    let (_, stderr, code) = run(&[
        "--check",
        "--wal-dir",
        wal_a.to_str().expect("wal path"),
        "--wal-dir",
        wal_b.to_str().expect("wal path"),
        fx.dir.path_str(),
    ]);
    assert_eq!(code, 1);
    assert!(
        stderr.contains("conflicting duplicate SMGR TABLE_DIR_GEN record at LSN "),
        "{stderr}"
    );
}

#[test]
fn wal_scan_handles_zero_tail_with_recycled_stale_pages_and_resumes_next_segment() {
    let dir = simple_valid_cluster("wal-recycled-tail");
    let part = minimal_pgrc_part(0, 16393).0;
    let wal_dir = dir.path().join("wal_input");
    std::fs::create_dir_all(&wal_dir).expect("create wal_input");

    // Segment 1 has one non-pgrc record and then a clean zero record boundary
    // in the first page. Page 2 holds stale bytes from an older recycled
    // segment: a valid WAL page header naming a different absolute address.
    let mut seg1 = TestWalSeg::new(1, 1);
    let _ = seg1.append(0, 0x30, 0, &wal_main_data_body(&1u32.to_ne_bytes()));
    let mut seg1_bytes = seg1.bytes().to_vec();
    let stale_pageaddr = 0x1000_2000u64;
    assert_ne!(stale_pageaddr, T_WAL_SEG_SIZE_U64 + T_WAL_PAGE_SIZE as u64);
    seg1_bytes[T_WAL_PAGE_SIZE..T_WAL_PAGE_SIZE + 2]
        .copy_from_slice(&T_XLOG_PAGE_MAGIC.to_ne_bytes());
    seg1_bytes[T_WAL_PAGE_SIZE + 8..T_WAL_PAGE_SIZE + 16]
        .copy_from_slice(&stale_pageaddr.to_ne_bytes());
    seg1_bytes[T_WAL_PAGE_SIZE + 24] = 0x5A;
    write_file(&wal_dir.join(test_seg_file_name(1, 1)), &seg1_bytes);

    // Contiguous segment 2 carries a real pgrc FILE_REF record; the scanner
    // must resume after segment 1's zeroed record boundary.
    let mut seg2 = TestWalSeg::new(1, 2);
    let (lsn2, _) = append_ref_record(&mut seg2, REF_DIR, "part-0.pgrc", &part);
    let name2 = write_wal_segment(&wal_dir, 1, 2, &seg2);
    let archive = dir.path().join("wal_archive");
    write_file(
        &archive.join(archive_name(&name2, lsn2, T_WAL_SEG_SIZE_U64)),
        &part,
    );

    let (stdout, stderr, code) = run(&[
        "--check",
        "--pgrc-archive",
        archive.to_str().expect("archive path"),
        "--wal-dir",
        wal_dir.to_str().expect("wal path"),
        dir.path_str(),
    ]);
    assert_eq!(code, 0, "{stderr}");
    assert_eq!(stderr, "");
    assert!(stdout.contains("Columnar WAL references: 1\n"), "{stdout}");
    assert!(
        stdout.contains("Columnar WAL references bound: 1\n"),
        "{stdout}"
    );

    // A nonzero byte in the remainder of the current page after the clean
    // record boundary is still corruption and must not be masked as a tail.
    let dir = simple_valid_cluster("wal-corrupt-current-page-tail");
    let wal_dir = dir.path().join("wal_input");
    std::fs::create_dir_all(&wal_dir).expect("create wal_input");
    let mut seg = TestWalSeg::new(1, 1);
    let _ = seg.append(0, 0x30, 0, &wal_main_data_body(&1u32.to_ne_bytes()));
    let mut bytes = seg.bytes().to_vec();
    let tail_off = (seg.insert - seg.base) as usize;
    assert_eq!(bytes[tail_off], 0);
    bytes[tail_off + 5] = 0x7F;
    write_file(&wal_dir.join(test_seg_file_name(1, 1)), &bytes);
    let (_, stderr, code) = run(&[
        "--check",
        "--wal-dir",
        wal_dir.to_str().expect("wal path"),
        dir.path_str(),
    ]);
    assert_eq!(code, 1);
    assert!(
        stderr.contains("error in WAL record at ") && stderr.contains("invalid record length at "),
        "{stderr}"
    );
}

fn write_zero_segment(wal_dir: &Path, tli: u32, segno: u64) -> String {
    let name = test_seg_file_name(tli, segno);
    write_file(&wal_dir.join(&name), &vec![0u8; T_WAL_SEG_SIZE]);
    name
}

#[test]
fn wal_scan_skips_trailing_all_zero_segments_and_counts_them() {
    // W194/W192: preallocated future segments past the last valid record are
    // all-zero; the check must pass, diagnose each skip, and count them.
    let dir = simple_valid_cluster("wal-trailing-zero-segments");
    let part = minimal_pgrc_part(0, 16393).0;
    let wal_dir = dir.path().join("wal_input");
    std::fs::create_dir_all(&wal_dir).expect("create wal_input");
    let mut seg1 = TestWalSeg::new(1, 1);
    let (lsn1, _) = append_ref_record(&mut seg1, REF_DIR, "part-0.pgrc", &part);
    let name1 = write_wal_segment(&wal_dir, 1, 1, &seg1);
    let zero2 = write_zero_segment(&wal_dir, 1, 2);
    let zero3 = write_zero_segment(&wal_dir, 1, 3);
    let archive = dir.path().join("wal_archive");
    write_file(
        &archive.join(archive_name(&name1, lsn1, T_WAL_SEG_SIZE_U64)),
        &part,
    );
    let (stdout, stderr, code) = run(&[
        "--check",
        "--pgrc-archive",
        archive.to_str().expect("archive path"),
        "--wal-dir",
        wal_dir.to_str().expect("wal path"),
        dir.path_str(),
    ]);
    assert_eq!(code, 0, "{stderr}");
    assert!(
        stderr.contains(&format!(
            "skipped all-zero WAL segment \"{}\"",
            wal_dir.join(&zero2).display()
        )) && stderr.contains(&format!(
            "skipped all-zero WAL segment \"{}\"",
            wal_dir.join(&zero3).display()
        )),
        "{stderr}"
    );
    assert!(
        stdout.contains("Columnar WAL references bound: 1\n")
            && stdout.contains("Columnar WAL zero segments skipped: 2\n"),
        "{stdout}"
    );

    // A directory whose only segment is all-zero: no records, segment size
    // inferred from the zero file length, still a clean skip.
    let dir = simple_valid_cluster("wal-only-zero-segment");
    let wal_dir = dir.path().join("wal_input");
    std::fs::create_dir_all(&wal_dir).expect("create wal_input");
    let zero1 = write_zero_segment(&wal_dir, 1, 1);
    let (stdout, stderr, code) = run(&[
        "--check",
        "--wal-dir",
        wal_dir.to_str().expect("wal path"),
        dir.path_str(),
    ]);
    assert_eq!(code, 0, "{stderr}");
    assert!(stderr.contains(&zero1), "{stderr}");
    assert!(
        stdout.contains("Columnar WAL references: 0\n")
            && stdout.contains("Columnar WAL zero segments skipped: 1\n"),
        "{stdout}"
    );
}

#[test]
fn wal_scan_rejects_zero_segment_before_initialized_segment_as_gap() {
    // Zero segment followed by an initialized segment on the same timeline
    // may hide missing records: fatal missing_records gap, never a skip.
    let dir = simple_valid_cluster("wal-zero-before-valid");
    let part = minimal_pgrc_part(0, 16393).0;
    let wal_dir = dir.path().join("wal_input");
    std::fs::create_dir_all(&wal_dir).expect("create wal_input");
    let zero1 = write_zero_segment(&wal_dir, 1, 1);
    let mut seg2 = TestWalSeg::new(1, 2);
    let _ = append_ref_record(&mut seg2, REF_DIR, "part-0.pgrc", &part);
    let name2 = write_wal_segment(&wal_dir, 1, 2, &seg2);
    let (stdout, stderr, code) = run(&[
        "--check",
        "--wal-dir",
        wal_dir.to_str().expect("wal path"),
        dir.path_str(),
    ]);
    assert_eq!(code, 1);
    assert!(
        stderr.contains("all-zero WAL segment")
            && stderr.contains(&zero1)
            && stderr.contains("missing_records")
            && stderr.contains(&name2),
        "{stderr}"
    );
    assert!(!stdout.contains("Checksum operation completed"), "{stdout}");
}

#[test]
fn wal_scan_rejects_nonzero_bad_magic_and_partially_zero_segments() {
    // Nonzero bad magic still fails with the typed invalid-magic error.
    let dir = simple_valid_cluster("wal-nonzero-bad-magic");
    let wal_dir = dir.path().join("wal_input");
    std::fs::create_dir_all(&wal_dir).expect("create wal_input");
    let mut seg1 = TestWalSeg::new(1, 1);
    let _ = seg1.append(0, 0x30, 0, &wal_main_data_body(&1u32.to_ne_bytes()));
    let _ = write_wal_segment(&wal_dir, 1, 1, &seg1);
    let mut bad = vec![0u8; T_WAL_SEG_SIZE];
    bad[0..2].copy_from_slice(&0x9999u16.to_ne_bytes());
    write_file(&wal_dir.join(test_seg_file_name(1, 2)), &bad);
    let (_, stderr, code) = run(&[
        "--check",
        "--wal-dir",
        wal_dir.to_str().expect("wal path"),
        dir.path_str(),
    ]);
    assert_eq!(code, 1);
    assert!(stderr.contains("invalid WAL page magic 0x9999"), "{stderr}");

    // Zero first page but a nonzero byte later: partially zero/corrupt.
    let dir = simple_valid_cluster("wal-partially-zero-segment");
    let wal_dir = dir.path().join("wal_input");
    std::fs::create_dir_all(&wal_dir).expect("create wal_input");
    let mut seg1 = TestWalSeg::new(1, 1);
    let _ = seg1.append(0, 0x30, 0, &wal_main_data_body(&1u32.to_ne_bytes()));
    let _ = write_wal_segment(&wal_dir, 1, 1, &seg1);
    let mut partial = vec![0u8; T_WAL_SEG_SIZE];
    partial[100_000] = 0x7F;
    write_file(&wal_dir.join(test_seg_file_name(1, 2)), &partial);
    let (_, stderr, code) = run(&[
        "--check",
        "--wal-dir",
        wal_dir.to_str().expect("wal path"),
        dir.path_str(),
    ]);
    assert_eq!(code, 1);
    assert!(
        stderr.contains("invalid WAL page magic 0x0000") && stderr.contains("partially zero"),
        "{stderr}"
    );

    // Nonzero byte inside the zero first page is corrupt too, not a tail.
    let dir = simple_valid_cluster("wal-zero-first-page-nonzero");
    let wal_dir = dir.path().join("wal_input");
    std::fs::create_dir_all(&wal_dir).expect("create wal_input");
    let mut partial = vec![0u8; T_WAL_SEG_SIZE];
    partial[100] = 0x7F;
    write_file(&wal_dir.join(test_seg_file_name(1, 1)), &partial);
    let (_, stderr, code) = run(&[
        "--check",
        "--wal-dir",
        wal_dir.to_str().expect("wal path"),
        dir.path_str(),
    ]);
    assert_eq!(code, 1);
    assert!(stderr.contains("invalid WAL page magic 0x0000"), "{stderr}");
}

#[test]
fn walgen_repair_zero_segment_gap_refuses_without_writes_and_trailing_zero_repairs() {
    // Gap semantics apply to --repair-walgen too: a zero segment before the
    // initialized generation chain refuses repair and writes nothing.
    let fx = walgen_fixture("walgen-repair-zero-gap", true);
    let wal_dir = fx.dir.path().join("wal_zero_gap");
    std::fs::create_dir_all(&wal_dir).expect("create wal_zero_gap");
    let _ = write_zero_segment(&wal_dir, 1, 1);
    let mut seg2 = TestWalSeg::new(1, 2);
    for (gen, pub_, base, base_pub) in [(1, 7, 0, 0), (2, 8, 1, 7), (3, 9, 2, 8)] {
        let _ = append_table_dir_gen(
            &mut seg2,
            REF_DIR,
            &WalGen {
                gen,
                publisher_fxid: pub_,
                base_gen: base,
                base_publisher_fxid: base_pub,
            },
        );
    }
    let _ = write_wal_segment(&wal_dir, 1, 2, &seg2);
    std::fs::remove_file(fx.mdir.join(WALGEN_FILE_NAME)).expect("remove WALGEN");
    let before = snapshot_tree(fx.dir.path());
    let (_, stderr, code) = run_walgen_repair_in(fx.dir.path(), &wal_dir);
    assert_eq!(code, 1);
    assert!(
        stderr.contains("WALGEN repair refused") && stderr.contains("missing_records"),
        "{stderr}"
    );
    assert_eq!(
        before,
        snapshot_tree(fx.dir.path()),
        "gap refusal must not write"
    );
    assert!(!fx.mdir.join(WALGEN_FILE_NAME).exists());

    // Trailing all-zero segment after the valid chain: same skip semantics
    // as --check, repair proceeds from the initialized records alone.
    let fx = walgen_fixture("walgen-repair-trailing-zero", true);
    let _ = write_zero_segment(&fx.wal_dir, 1, 2);
    std::fs::remove_file(fx.mdir.join(WALGEN_FILE_NAME)).expect("remove WALGEN");
    let (stdout, stderr, code) = run_walgen_repair_in(fx.dir.path(), &fx.wal_dir);
    assert_eq!(code, 0, "{stderr}");
    assert!(
        stdout.contains("WALGEN repaired: 1\n")
            && stdout.contains("WALGEN skipped all-zero WAL segments: 1\n"),
        "{stdout}"
    );
    assert_eq!(
        std::fs::read(fx.mdir.join(WALGEN_FILE_NAME)).expect("read repaired WALGEN"),
        expected_walgen_gen34()
    );
}

// ---------------------------------------------------------------------------
// Offline WALGEN repair tests (`--repair-walgen`).
// ---------------------------------------------------------------------------

fn expected_walgen_gen34() -> Vec<u8> {
    WalGen {
        gen: 3,
        publisher_fxid: 9,
        base_gen: 2,
        base_publisher_fxid: 8,
    }
    .encode()
    .into_bytes()
}

fn run_walgen_repair_in(dir: &Path, wal_dir: &Path) -> (String, String, i32) {
    run(&[
        "--repair-walgen",
        "--wal-dir",
        wal_dir.to_str().expect("wal path"),
        dir.to_str().expect("pgdata path"),
    ])
}

#[test]
fn walgen_repair_rebuilds_missing_corrupt_and_stale_stamp_then_check_passes() {
    let cases: Vec<(&str, Option<Vec<u8>>)> = vec![
        ("walgen-repair-missing", None),
        ("walgen-repair-corrupt", Some(b"pgrc-walgen 1\n3".to_vec())),
        (
            "walgen-repair-stale",
            Some(
                WalGen {
                    gen: 2,
                    publisher_fxid: 8,
                    base_gen: 1,
                    base_publisher_fxid: 7,
                }
                .encode()
                .into_bytes(),
            ),
        ),
        (
            "walgen-repair-tampered",
            Some(
                WalGen {
                    gen: 3,
                    publisher_fxid: 99,
                    base_gen: 2,
                    base_publisher_fxid: 8,
                }
                .encode()
                .into_bytes(),
            ),
        ),
    ];
    for (label, mutated) in cases {
        let fx = walgen_fixture(label, true);
        let stamp_path = fx.mdir.join(WALGEN_FILE_NAME);
        match mutated {
            None => std::fs::remove_file(&stamp_path).expect("remove WALGEN"),
            Some(bytes) => write_file(&stamp_path, &bytes),
        }
        let before = snapshot_tree(fx.dir.path());
        let (stdout, stderr, code) = run_walgen_repair_in(fx.dir.path(), &fx.wal_dir);
        assert_eq!(code, 0, "{label}: {stderr}");
        assert!(stdout.contains("WALGEN repaired: 1\n"), "{label}: {stdout}");
        assert!(
            stderr.contains("repaired WALGEN:")
                && stderr.contains("gen 3 publisher 9 base 2 publisher 8"),
            "{label}: {stderr}"
        );
        assert_eq!(
            std::fs::read(&stamp_path).expect("read repaired WALGEN"),
            expected_walgen_gen34(),
            "{label}"
        );
        assert!(
            !fx.mdir.join("WALGEN.tmp").exists(),
            "{label}: WALGEN.tmp must be renamed away"
        );
        // Only WALGEN changed; no manifest/part/CURRENT was rewritten.
        let after = snapshot_tree(fx.dir.path());
        for (path, bytes) in &before {
            if path == Path::new("base/5/pgrc_16393/WALGEN") {
                continue;
            }
            let found = after.iter().find(|(p, _)| p == path).map(|(_, b)| b);
            assert_eq!(
                found,
                Some(bytes),
                "{label}: repair changed unrelated file {path:?}"
            );
        }
        let (check_out, check_err, check_code) = run_walgen_check(&fx);
        assert_eq!(check_code, 0, "{label} post-repair check: {check_err}");
        assert_eq!(check_err, "", "{label} post-repair check");
        assert!(
            check_out.contains("Bad columnar WAL generations: 0\n"),
            "{label}: {check_out}"
        );

        // Second repair is a no-op and reports the valid stamp.
        let before_second = snapshot_tree(fx.dir.path());
        let (stdout2, stderr2, code2) = run_walgen_repair_in(fx.dir.path(), &fx.wal_dir);
        assert_eq!(code2, 0, "{label} second repair: {stderr2}");
        assert!(
            stdout2.contains("WALGEN repaired: 0\n")
                && stdout2.contains("WALGEN already valid: 1\n"),
            "{label}: {stdout2}"
        );
        assert_eq!(
            before_second,
            snapshot_tree(fx.dir.path()),
            "{label}: second repair must be read-only"
        );
    }
}

#[test]
fn walgen_repair_allows_legacy_unstamped_directory_without_writing() {
    let dir = simple_valid_cluster("walgen-repair-legacy");
    let mdir = dir.path().join("base/5/pgrc_16393");
    write_minimal_pgrc_dir(&mdir, 16393, true);
    assert!(!mdir.join(WALGEN_FILE_NAME).exists());
    let wal_dir = dir.path().join("wal_input");
    std::fs::create_dir_all(&wal_dir).expect("create wal_input");
    let mut seg = TestWalSeg::new(1, 1);
    let _ = seg.append(
        SMGR_RMID,
        SMGR_CREATE_TABLE_DIR,
        0,
        &wal_main_data_body(b"garbage"),
    );
    let _ = write_wal_segment(&wal_dir, 1, 1, &seg);
    let before = snapshot_tree(dir.path());
    let (stdout, stderr, code) = run_walgen_repair_in(dir.path(), &wal_dir);
    assert_eq!(code, 0, "{stderr}");
    assert_eq!(stderr, "");
    assert!(
        stdout.contains("WALGEN repaired: 0\n")
            && stdout.contains("WALGEN already valid: 0\n")
            && stdout.contains("WALGEN legacy skipped: 1\n"),
        "{stdout}"
    );
    assert_eq!(
        before,
        snapshot_tree(dir.path()),
        "legacy skip must not write"
    );
    assert!(!mdir.join(WALGEN_FILE_NAME).exists());
}

#[test]
fn walgen_repair_refuses_wal_ahead_behind_conflict_and_missing_chain_without_writes() {
    // WAL ahead of live effective generation 3 (gen4 base3 record).
    let fx = walgen_fixture("walgen-repair-wal-ahead", true);
    let wal_ahead = fx.dir.path().join("wal_ahead");
    std::fs::create_dir_all(&wal_ahead).expect("create wal_ahead");
    let mut seg = TestWalSeg::new(1, 1);
    for (gen, pub_, base, base_pub) in [(1, 7, 0, 0), (2, 8, 1, 7), (3, 9, 2, 8), (4, 10, 3, 9)] {
        let _ = append_table_dir_gen(
            &mut seg,
            REF_DIR,
            &WalGen {
                gen,
                publisher_fxid: pub_,
                base_gen: base,
                base_publisher_fxid: base_pub,
            },
        );
    }
    let _ = write_wal_segment(&wal_ahead, 1, 1, &seg);
    std::fs::remove_file(fx.mdir.join(WALGEN_FILE_NAME)).expect("remove WALGEN");
    let before = snapshot_tree(fx.dir.path());
    let (_, stderr, code) = run_walgen_repair_in(fx.dir.path(), &wal_ahead);
    assert_eq!(code, 1);
    assert!(
        stderr.contains("WALGEN repair refused")
            && stderr.contains("missing_generation")
            && stderr.contains("ahead of live effective generation 3"),
        "{stderr}"
    );
    assert_eq!(
        before,
        snapshot_tree(fx.dir.path()),
        "ahead refusal must not write"
    );

    // WAL behind live effective generation 3 (only gens 1-2).
    let fx = walgen_fixture("walgen-repair-wal-behind", true);
    let wal_behind = fx.dir.path().join("wal_behind");
    std::fs::create_dir_all(&wal_behind).expect("create wal_behind");
    let mut seg = TestWalSeg::new(1, 1);
    for (gen, pub_, base, base_pub) in [(1, 7, 0, 0), (2, 8, 1, 7)] {
        let _ = append_table_dir_gen(
            &mut seg,
            REF_DIR,
            &WalGen {
                gen,
                publisher_fxid: pub_,
                base_gen: base,
                base_publisher_fxid: base_pub,
            },
        );
    }
    let _ = write_wal_segment(&wal_behind, 1, 1, &seg);
    std::fs::remove_file(fx.mdir.join(WALGEN_FILE_NAME)).expect("remove WALGEN");
    let before = snapshot_tree(fx.dir.path());
    let (_, stderr, code) = run_walgen_repair_in(fx.dir.path(), &wal_behind);
    assert_eq!(code, 1);
    assert!(
        stderr.contains("WALGEN repair refused")
            && stderr.contains("end at gen 2, behind live effective generation 3"),
        "{stderr}"
    );
    assert_eq!(before, snapshot_tree(fx.dir.path()));

    // Conflicting WAL record for effective gen3 (publisher 99 vs manifest 9).
    let fx = walgen_fixture("walgen-repair-wal-conflict", true);
    let wal_conflict = fx.dir.path().join("wal_conflict");
    std::fs::create_dir_all(&wal_conflict).expect("create wal_conflict");
    let mut seg = TestWalSeg::new(1, 1);
    for (gen, pub_, base, base_pub) in [(1, 7, 0, 0), (2, 8, 1, 7), (3, 99, 2, 8)] {
        let _ = append_table_dir_gen(
            &mut seg,
            REF_DIR,
            &WalGen {
                gen,
                publisher_fxid: pub_,
                base_gen: base,
                base_publisher_fxid: base_pub,
            },
        );
    }
    let _ = write_wal_segment(&wal_conflict, 1, 1, &seg);
    std::fs::remove_file(fx.mdir.join(WALGEN_FILE_NAME)).expect("remove WALGEN");
    let before = snapshot_tree(fx.dir.path());
    let (_, stderr, code) = run_walgen_repair_in(fx.dir.path(), &wal_conflict);
    assert_eq!(code, 1);
    assert!(
        stderr.contains("WALGEN repair refused")
            && stderr.contains("publisher 99 disagrees with effective manifest publisher 9"),
        "{stderr}"
    );
    assert_eq!(before, snapshot_tree(fx.dir.path()));

    // Missing intermediate generation 2 in the WAL chain (gen1 + gen3 base2).
    let fx = walgen_fixture("walgen-repair-missing-intermediate", true);
    let wal_gap = fx.dir.path().join("wal_gap");
    std::fs::create_dir_all(&wal_gap).expect("create wal_gap");
    let mut seg = TestWalSeg::new(1, 1);
    for (gen, pub_, base, base_pub) in [(1, 7, 0, 0), (3, 9, 2, 8)] {
        let _ = append_table_dir_gen(
            &mut seg,
            REF_DIR,
            &WalGen {
                gen,
                publisher_fxid: pub_,
                base_gen: base,
                base_publisher_fxid: base_pub,
            },
        );
    }
    let _ = write_wal_segment(&wal_gap, 1, 1, &seg);
    std::fs::remove_file(fx.mdir.join(WALGEN_FILE_NAME)).expect("remove WALGEN");
    let before = snapshot_tree(fx.dir.path());
    let (_, stderr, code) = run_walgen_repair_in(fx.dir.path(), &wal_gap);
    assert_eq!(code, 1);
    assert!(
        stderr.contains("WALGEN repair refused")
            && stderr.contains("missing_generation")
            && stderr.contains("chains on base generation 2 which is missing"),
        "{stderr}"
    );
    assert_eq!(before, snapshot_tree(fx.dir.path()));

    // Missing base-generation proof: manifest-2 removed and WAL has no
    // TABLE_DIR_GEN records for the locator.
    let fx = walgen_fixture("walgen-repair-missing-base-evidence", false);
    std::fs::remove_file(fx.mdir.join("manifest-2.pgrcm")).expect("remove manifest-2");
    std::fs::remove_file(fx.mdir.join("sections-2.pgrcx")).expect("remove sections-2");
    std::fs::remove_file(fx.mdir.join(WALGEN_FILE_NAME)).expect("remove WALGEN");
    let before = snapshot_tree(fx.dir.path());
    let (_, stderr, code) = run_walgen_repair_in(fx.dir.path(), &fx.wal_dir);
    assert_eq!(code, 1);
    assert!(
        stderr.contains("WALGEN repair refused")
            && stderr.contains("missing base generation publisher"),
        "{stderr}"
    );
    assert_eq!(before, snapshot_tree(fx.dir.path()));

    // Broken manifest chain/part: repair refuses before touching WALGEN.
    let fx = walgen_fixture("walgen-repair-bad-manifest", true);
    std::fs::remove_file(fx.mdir.join("manifest-3.pgrcm")).expect("remove manifest-3");
    let before = snapshot_tree(fx.dir.path());
    let (_, stderr, code) = run_walgen_repair_in(fx.dir.path(), &fx.wal_dir);
    assert_eq!(code, 1);
    assert!(
        stderr.contains("WALGEN repair refused")
            && (stderr.contains("missing manifest-3.pgrcm") || stderr.contains("manifest-3.pgrcm")),
        "{stderr}"
    );
    assert_eq!(before, snapshot_tree(fx.dir.path()));
}

#[test]
fn walgen_repair_can_use_manifest_chain_when_wal_has_no_locator_records() {
    let fx = walgen_fixture("walgen-repair-manifest-only", false);
    std::fs::remove_file(fx.mdir.join(WALGEN_FILE_NAME)).expect("remove WALGEN");
    let (stdout, stderr, code) = run_walgen_repair_in(fx.dir.path(), &fx.wal_dir);
    assert_eq!(code, 0, "{stderr}");
    assert!(stdout.contains("WALGEN repaired: 1\n"), "{stdout}");
    assert_eq!(
        std::fs::read(fx.mdir.join(WALGEN_FILE_NAME)).expect("read repaired WALGEN"),
        expected_walgen_gen34()
    );
    // Check accepts the manifest-reconstructed stamp even with no WAL records.
    let (_, check_err, check_code) = run_walgen_check(&fx);
    assert_eq!(check_code, 0, "{check_err}");
}

#[test]
fn walgen_repair_refuses_stale_tmp_and_non_shutdown_cluster_without_writes() {
    // A leftover WALGEN.tmp from an interrupted writer/repair must fail loud
    // during planning; nothing (including the tmp file) may be modified.
    let fx = walgen_fixture("walgen-repair-stale-tmp", true);
    let stamp_path = fx.mdir.join(WALGEN_FILE_NAME);
    write_file(&stamp_path, b"old-stamp-before-repair\n");
    let tmp_path = fx.mdir.join("WALGEN.tmp");
    write_file(&tmp_path, b"partial-old-tmp");
    let before = snapshot_tree(fx.dir.path());
    let (_, stderr, code) = run_walgen_repair_in(fx.dir.path(), &fx.wal_dir);
    assert_eq!(code, 1);
    assert!(
        stderr.contains("WALGEN repair refused")
            && stderr.contains("stale WALGEN.tmp")
            && stderr.contains("no files changed"),
        "{stderr}"
    );
    assert_eq!(
        before,
        snapshot_tree(fx.dir.path()),
        "stale tmp refusal must not modify any file"
    );
    assert_eq!(
        std::fs::read(&tmp_path).expect("read leftover tmp"),
        b"partial-old-tmp"
    );

    // A running/in-production cluster is refused before planning/writing.
    let fx = walgen_fixture("walgen-repair-in-production", true);
    let mut cf = sample_control_file(1);
    cf.state = DB_IN_PRODUCTION;
    write_control_file_data(fx.dir.path(), &cf);
    std::fs::remove_file(fx.mdir.join(WALGEN_FILE_NAME)).expect("remove WALGEN");
    let before = snapshot_tree(fx.dir.path());
    let (_, stderr, code) = run_walgen_repair_in(fx.dir.path(), &fx.wal_dir);
    assert_eq!(code, 1);
    assert!(stderr.contains("cluster must be shut down"), "{stderr}");
    assert_eq!(
        before,
        snapshot_tree(fx.dir.path()),
        "non-shutdown refusal must not write"
    );
}

#[test]
fn walgen_repair_ignores_provably_aborted_ahead_records_and_repairs_safely() {
    // Already-valid WALGEN with an aborted ahead WAL record: safe no-op.
    let fx = walgen_fixture("walgen-repair-aborted-ahead-valid", true);
    let wal_dir = write_walgen_segment(
        fx.dir.path(),
        "wal_aborted_ahead",
        &canonical_plus_ahead(10),
    );
    set_control_state(fx.dir.path(), DB_SHUTDOWNED);
    set_control_next_xid(fx.dir.path(), 20);
    set_pg_xact_status(fx.dir.path(), 10, 0); // crash-implicit abort
    let before = snapshot_tree(fx.dir.path());
    let (stdout, stderr, code) = run_walgen_repair_in(fx.dir.path(), &wal_dir);
    assert_eq!(code, 0, "{stderr}");
    assert!(
        stdout.contains("WALGEN repaired: 0\n")
            && stdout.contains("WALGEN already valid: 1\n")
            && stdout.contains("WALGEN aborted WAL generation records ignored: 1\n"),
        "{stdout}"
    );
    assert_eq!(
        before,
        snapshot_tree(fx.dir.path()),
        "already-valid repair must not modify files"
    );
    let (_, verbose_err, verbose_code) = run(&[
        "--repair-walgen",
        "--verbose",
        "--wal-dir",
        wal_dir.to_str().expect("wal path"),
        fx.dir.path_str(),
    ]);
    assert_eq!(verbose_code, 0, "{verbose_err}");
    assert!(
        verbose_err.contains(
            "ignored 1 TABLE_DIR_GEN WAL record(s) from provably aborted publisher(s) ahead of effective generation 3"
        ),
        "{verbose_err}"
    );

    // Missing/corrupt WALGEN with an explicitly aborted ahead record can be
    // reconstructed from the valid effective chain only.
    for (label, clog_status, mutated) in [
        ("walgen-repair-aborted-ahead-missing", 2u8, false),
        ("walgen-repair-aborted-ahead-corrupt", 2u8, true),
    ] {
        let fx = walgen_fixture(label, true);
        let wal_dir = write_walgen_segment(
            fx.dir.path(),
            "wal_aborted_ahead",
            &canonical_plus_ahead(10),
        );
        set_control_state(fx.dir.path(), DB_SHUTDOWNED);
        set_control_next_xid(fx.dir.path(), 20);
        set_pg_xact_status(fx.dir.path(), 10, clog_status);
        let stamp_path = fx.mdir.join(WALGEN_FILE_NAME);
        if mutated {
            write_file(&stamp_path, b"pgrc-walgen 1\n3");
        } else {
            std::fs::remove_file(&stamp_path).expect("remove WALGEN");
        }
        let (stdout, stderr, code) = run_walgen_repair_in(fx.dir.path(), &wal_dir);
        assert_eq!(code, 0, "{label}: {stderr}");
        assert!(
            stdout.contains("WALGEN repaired: 1\n")
                && stdout.contains("WALGEN aborted WAL generation records ignored: 1\n"),
            "{label}: {stdout}"
        );
        assert_eq!(
            std::fs::read(&stamp_path).expect("read repaired WALGEN"),
            expected_walgen_gen34(),
            "{label}"
        );
        assert!(!fx.mdir.join("WALGEN.tmp").exists(), "{label}");
        let (_, check_err, check_code) = run_check_wal(fx.dir.path(), &wal_dir, false);
        assert_eq!(check_code, 0, "{label} post-repair check: {check_err}");
    }
}

#[test]
fn walgen_repair_refuses_ahead_records_without_provable_abort() {
    let cases: Vec<(&str, i32, Option<u8>, bool, &str)> = vec![
        (
            "walgen-repair-ahead-committed",
            DB_SHUTDOWNED,
            Some(1),
            false,
            "status committed",
        ),
        (
            "walgen-repair-ahead-recovery-in-progress",
            DB_SHUTDOWNED_IN_RECOVERY,
            Some(0),
            false,
            "status in-progress",
        ),
        (
            "walgen-repair-ahead-prepared",
            DB_SHUTDOWNED,
            Some(0),
            true,
            "prepared-transaction state file exists",
        ),
        (
            "walgen-repair-ahead-unknown",
            DB_SHUTDOWNED,
            None,
            false,
            "status unknown",
        ),
    ];
    for (label, state, clog_status, prepared, expected) in cases {
        let fx = walgen_fixture(label, true);
        let wal_dir =
            write_walgen_segment(fx.dir.path(), "wal_ahead_refuse", &canonical_plus_ahead(10));
        set_control_state(fx.dir.path(), state);
        set_control_next_xid(fx.dir.path(), 20);
        if let Some(status) = clog_status {
            set_pg_xact_status(fx.dir.path(), 10, status);
        }
        if prepared {
            write_file(
                &fx.dir.path().join("pg_twophase/000000000000000A"),
                b"prepared",
            );
        }
        std::fs::remove_file(fx.mdir.join(WALGEN_FILE_NAME)).expect("remove WALGEN");
        let before = snapshot_tree(fx.dir.path());
        let (_, stderr, code) = run_walgen_repair_in(fx.dir.path(), &wal_dir);
        assert_eq!(code, 1, "{label}: {stderr}");
        assert!(
            stderr.contains("WALGEN repair refused")
                && stderr.contains("missing_generation")
                && stderr.contains("ahead of live effective generation 3")
                && stderr.contains(expected),
            "{label}: {stderr}"
        );
        assert_eq!(
            before,
            snapshot_tree(fx.dir.path()),
            "{label}: refusal must not modify files"
        );
        assert!(!fx.mdir.join("WALGEN.tmp").exists(), "{label}");
    }
}

#[test]
fn walgen_repair_plan_failure_on_one_table_writes_no_other_table() {
    // Table 16400 is repairable (missing WALGEN, stamped manifest chain only);
    // table 16393 has a broken manifest chain. Planning must fail the whole
    // run before any stamp is written, including the otherwise-repairable one.
    let fx = walgen_fixture("walgen-repair-multi-plan-abort", true);
    let mdir2 = fx.dir.path().join("base/5/pgrc_16400");
    write_minimal_pgrc_dir(&mdir2, 16400, true);
    let template = copy_file_bytes(&mdir2.join("manifest-1.pgrcm"));
    write_walgen_generation(&mdir2, &template, 1, 0, 7, 0);
    std::fs::remove_file(mdir2.join(WALGEN_FILE_NAME)).expect("remove table2 WALGEN");
    std::fs::remove_file(fx.mdir.join("manifest-3.pgrcm")).expect("break table1 manifest");
    let before = snapshot_tree(fx.dir.path());
    let (_, stderr, code) = run_walgen_repair_in(fx.dir.path(), &fx.wal_dir);
    assert_eq!(code, 1);
    assert!(
        stderr.contains("WALGEN repair refused") && stderr.contains("manifest-3.pgrcm"),
        "{stderr}"
    );
    assert!(!mdir2.join(WALGEN_FILE_NAME).exists());
    assert!(!mdir2.join("WALGEN.tmp").exists());
    assert_eq!(
        before,
        snapshot_tree(fx.dir.path()),
        "plan abort must write no table stamp"
    );
}

#[cfg(unix)]
#[test]
fn walgen_repair_permission_failure_preserves_old_stamp_and_leaves_no_tmp() {
    use std::os::unix::fs::PermissionsExt;

    let fx = walgen_fixture("walgen-repair-permission-denied", true);
    let stamp_path = fx.mdir.join(WALGEN_FILE_NAME);
    let old_stamp = b"old-stamp-before-repair\n".to_vec();
    write_file(&stamp_path, &old_stamp);
    let original = std::fs::metadata(&fx.mdir)
        .expect("metadata table dir")
        .permissions();
    let mut readonly = original.clone();
    readonly.set_mode(0o555);
    std::fs::set_permissions(&fx.mdir, readonly).expect("chmod 0555 table dir");
    let probe = fx.mdir.join(".permission-probe");
    if std::fs::write(&probe, b"x").is_ok() {
        // Running as root (or ACL-bypassing filesystem): permission denial is
        // not enforceable here; restore and skip.
        let _ = std::fs::remove_file(&probe);
        std::fs::set_permissions(&fx.mdir, original).expect("restore table dir mode");
        return;
    }
    let before = snapshot_tree(fx.dir.path());
    let (_, stderr, code) = run_walgen_repair_in(fx.dir.path(), &fx.wal_dir);
    std::fs::set_permissions(&fx.mdir, original).expect("restore table dir mode");
    assert_eq!(code, 1, "{stderr}");
    assert!(
        stderr.contains("WALGEN repair failed while writing WALGEN")
            && stderr.contains("re-run --repair-walgen")
            && stderr.contains("could not create")
            && stderr.contains("WALGEN.tmp")
            && !stderr.contains("no files changed"),
        "{stderr}"
    );
    assert_eq!(
        std::fs::read(&stamp_path).expect("read old WALGEN"),
        old_stamp
    );
    assert!(!fx.mdir.join("WALGEN.tmp").exists());
    assert_eq!(
        before,
        snapshot_tree(fx.dir.path()),
        "failed tmp create must leave old stamp only"
    );
    // Re-running after permissions are restored completes idempotently.
    let (stdout, stderr, code) = run_walgen_repair_in(fx.dir.path(), &fx.wal_dir);
    assert_eq!(code, 0, "{stderr}");
    assert!(stdout.contains("WALGEN repaired: 1\n"), "{stdout}");
    assert_eq!(
        std::fs::read(&stamp_path).expect("read repaired WALGEN"),
        expected_walgen_gen34()
    );
    assert!(!fx.mdir.join("WALGEN.tmp").exists());
}

#[cfg(target_os = "linux")]
fn compile_walgen_fault_shim(build: &TempDir) -> Option<PathBuf> {
    let source = concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/../../../scripts/ops/walgen_fault_shim.c"
    );
    if !Path::new(source).is_file() || std::fs::read_link("/proc/self/fd/0").is_err() {
        return None;
    }
    let shim = build.path().join("walgen_fault_shim.so");
    let candidates: Vec<String> = {
        let mut v = Vec::new();
        if let Ok(cc) = std::env::var("CC") {
            if !cc.is_empty() {
                v.push(cc);
            }
        }
        v.extend(["cc", "gcc", "clang"].iter().map(|s| s.to_string()));
        v
    };
    for cc in candidates {
        let output = match Command::new(&cc)
            .args(["-shared", "-fPIC", "-O2", "-Wall", "-Wextra", "-o"])
            .arg(&shim)
            .arg(source)
            .arg("-ldl")
            .output()
        {
            Ok(o) => o,
            Err(_) => continue,
        };
        assert!(
            output.status.success(),
            "failed to compile WALGEN fault shim with {cc}: {}",
            String::from_utf8_lossy(&output.stderr)
        );
        return Some(shim);
    }
    None
}

#[cfg(target_os = "linux")]
fn run_walgen_repair_fault(
    dir: &Path,
    wal_dir: &Path,
    shim: &Path,
    trigger: &Path,
    log: &Path,
    op: &str,
    errno_name: &str,
) -> (String, String, i32) {
    let mut cmd = Command::new(bin());
    cmd.args([
        "--repair-walgen",
        "--wal-dir",
        wal_dir.to_str().expect("wal path"),
        dir.to_str().expect("pgdata path"),
    ])
    .env_remove("PGDATA")
    .env("LC_ALL", "C")
    .env("TZ", "UTC")
    .env("LD_PRELOAD", shim)
    .env("WALGEN_FAULT_TRIGGER", trigger)
    .env("WALGEN_FAULT_OP", op)
    .env("WALGEN_FAULT_ERRNO", errno_name)
    .env("WALGEN_FAULT_PATH_MATCH", "pgrc_16393")
    .env("WALGEN_FAULT_DIR_MATCH", "pgrc_16393")
    .env("WALGEN_FAULT_LOG", log);
    let out = cmd.output().expect("run pg_checksums under fault shim");
    (
        String::from_utf8_lossy(&out.stdout).into_owned(),
        String::from_utf8_lossy(&out.stderr).into_owned(),
        out.status.code().expect("exit code"),
    )
}

#[cfg(target_os = "linux")]
#[test]
fn walgen_repair_tmp_faults_preserve_old_stamp_clean_tmp_and_rerun_idempotently() {
    let build = TempDir::new("walgen-repair-shim-build");
    let Some(shim) = compile_walgen_fault_shim(&build) else {
        return;
    };
    let cases = [
        ("open_tmp", "EACCES", 13, "could not create", false),
        ("write_tmp", "EIO", 5, "could not write/sync", false),
        ("fsync_tmp", "ENOSPC", 28, "could not write/sync", false),
        ("rename", "EIO", 5, "could not rename", false),
        (
            "fsync_dir",
            "EIO",
            5,
            "could not fsync table directory",
            true,
        ),
    ];
    let old_stamp = b"old-stamp-before-repair\n".to_vec();
    for (idx, (op, errno_name, errno_num, expected_msg, replaced)) in cases.into_iter().enumerate()
    {
        let fx = walgen_fixture(&format!("walgen-repair-fault-{op}"), true);
        let stamp_path = fx.mdir.join(WALGEN_FILE_NAME);
        write_file(&stamp_path, &old_stamp);
        let trigger = build.path().join(format!("trigger-{idx}"));
        let log = build.path().join(format!("inject-{idx}.log"));
        std::fs::write(&trigger, b"").expect("arm trigger");
        let before = snapshot_tree(fx.dir.path());
        let (_, stderr, code) = run_walgen_repair_fault(
            fx.dir.path(),
            &fx.wal_dir,
            &shim,
            &trigger,
            &log,
            op,
            errno_name,
        );
        assert_eq!(code, 1, "{op}: {stderr}");
        assert!(
            stderr.contains("WALGEN repair failed while writing WALGEN")
                && stderr.contains("re-run --repair-walgen")
                && stderr.contains(expected_msg)
                && !stderr.contains("no files changed"),
            "{op}: {stderr}"
        );
        assert!(!trigger.exists(), "{op}: shim did not consume trigger");
        let inject = std::fs::read_to_string(&log).expect("read shim log");
        assert!(
            inject.contains(&format!("injected {op} errno={errno_num} path=")),
            "{op}: unexpected injection log: {inject}"
        );
        assert!(
            !fx.mdir.join("WALGEN.tmp").exists(),
            "{op}: WALGEN.tmp left behind after failed repair"
        );
        let stamp_after = std::fs::read(&stamp_path).expect("read WALGEN after fault");
        if replaced {
            assert_eq!(stamp_after, expected_walgen_gen34(), "{op}");
            assert_ne!(
                before,
                snapshot_tree(fx.dir.path()),
                "{op}: dir-fsync failure should occur after rename"
            );
        } else {
            assert_eq!(stamp_after, old_stamp, "{op}: old stamp must be preserved");
            assert_eq!(
                before,
                snapshot_tree(fx.dir.path()),
                "{op}: failed pre-rename write must leave tree unchanged"
            );
        }
        // Rerun without the fault: pre-rename failures repair once; a dir-fsync
        // failure is an idempotent AlreadyValid no-op on the renamed stamp.
        let (stdout, stderr, code) = run_walgen_repair_in(fx.dir.path(), &fx.wal_dir);
        assert_eq!(code, 0, "{op} rerun: {stderr}");
        if replaced {
            assert!(
                stdout.contains("WALGEN repaired: 0\n")
                    && stdout.contains("WALGEN already valid: 1\n"),
                "{op} rerun: {stdout}"
            );
            assert_eq!(
                stamp_after,
                std::fs::read(&stamp_path).expect("read WALGEN after idempotent rerun")
            );
        } else {
            assert!(
                stdout.contains("WALGEN repaired: 1\n"),
                "{op} rerun: {stdout}"
            );
            assert_eq!(
                std::fs::read(&stamp_path).expect("read repaired WALGEN"),
                expected_walgen_gen34()
            );
        }
        assert!(!fx.mdir.join("WALGEN.tmp").exists());
        let (_, check_err, check_code) = run_walgen_check(&fx);
        assert_eq!(check_code, 0, "{op} post-repair check: {check_err}");
    }
}

// ---------------------------------------------------------------------------
// W188 offline publisher status: recovery state, RM_XACT WAL correlation,
// pg_subtrans resolution, conflicts, recycled/future fxids, malformed WAL.
// ---------------------------------------------------------------------------

fn set_control_oldest_xid(dir: &Path, oldest_xid: u32) {
    let (mut cf, crc_ok) = read_control(dir);
    assert!(crc_ok, "fixture control crc");
    cf.checkPointCopy.oldestXid = oldest_xid;
    write_control_file_data(dir, &cf);
}

const T_XACT_RMID: u8 = 1;
const T_XLOG_XACT_COMMIT: u8 = 0x00;
const T_XLOG_XACT_PREPARE: u8 = 0x10;
const T_XLOG_XACT_ABORT: u8 = 0x20;
const T_XLOG_XACT_COMMIT_PREPARED: u8 = 0x30;
const T_XLOG_XACT_ABORT_PREPARED: u8 = 0x40;
const T_XLOG_XACT_HAS_INFO: u8 = 0x80;
const T_XACT_XINFO_HAS_SUBXACTS: u32 = 1 << 1;
const T_XACT_XINFO_HAS_TWOPHASE: u32 = 1 << 4;

fn append_xact_commit(seg: &mut TestWalSeg, xid: u32) -> u64 {
    let body = 0i64.to_ne_bytes();
    seg.append(
        T_XACT_RMID,
        T_XLOG_XACT_COMMIT,
        xid,
        &wal_main_data_body(&body),
    )
}

fn append_xact_abort(seg: &mut TestWalSeg, xid: u32) -> u64 {
    let body = 0i64.to_ne_bytes();
    seg.append(
        T_XACT_RMID,
        T_XLOG_XACT_ABORT,
        xid,
        &wal_main_data_body(&body),
    )
}

fn append_xact_commit_with_subxacts(seg: &mut TestWalSeg, xid: u32, subxacts: &[u32]) -> u64 {
    let mut body = Vec::new();
    body.extend_from_slice(&0i64.to_ne_bytes());
    body.extend_from_slice(&T_XACT_XINFO_HAS_SUBXACTS.to_ne_bytes());
    body.extend_from_slice(&(subxacts.len() as i32).to_ne_bytes());
    for sx in subxacts {
        body.extend_from_slice(&sx.to_ne_bytes());
    }
    seg.append(
        T_XACT_RMID,
        T_XLOG_XACT_COMMIT | T_XLOG_XACT_HAS_INFO,
        xid,
        &wal_main_data_body(&body),
    )
}

fn append_xact_prepared_terminal(
    seg: &mut TestWalSeg,
    info: u8,
    header_xid: u32,
    twophase_xid: u32,
) -> u64 {
    let mut body = Vec::new();
    body.extend_from_slice(&0i64.to_ne_bytes());
    body.extend_from_slice(&T_XACT_XINFO_HAS_TWOPHASE.to_ne_bytes());
    body.extend_from_slice(&twophase_xid.to_ne_bytes());
    seg.append(
        T_XACT_RMID,
        info | T_XLOG_XACT_HAS_INFO,
        header_xid,
        &wal_main_data_body(&body),
    )
}

fn append_xact_commit_prepared(seg: &mut TestWalSeg, twophase_xid: u32) -> u64 {
    append_xact_prepared_terminal(seg, T_XLOG_XACT_COMMIT_PREPARED, 0, twophase_xid)
}

fn append_xact_abort_prepared(seg: &mut TestWalSeg, twophase_xid: u32) -> u64 {
    append_xact_prepared_terminal(seg, T_XLOG_XACT_ABORT_PREPARED, 0, twophase_xid)
}

fn append_xact_prepare(seg: &mut TestWalSeg, xid: u32, subxacts: &[u32]) -> u64 {
    let mut body = vec![0u8; 72];
    body[0..4].copy_from_slice(&0x57F9_4534u32.to_ne_bytes());
    body[4..8].copy_from_slice(&(80u32 + subxacts.len() as u32 * 4).to_ne_bytes());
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
    seg.append(
        T_XACT_RMID,
        T_XLOG_XACT_PREPARE,
        xid,
        &wal_main_data_body(&body),
    )
}

fn append_malformed_xact(seg: &mut TestWalSeg, info: u8, xid: u32, body: &[u8]) -> u64 {
    seg.append(T_XACT_RMID, info, xid, &wal_main_data_body(body))
}

fn write_walgen_segment_with_xacts<F: FnOnce(&mut TestWalSeg)>(
    dir: &Path,
    subdir: &str,
    stamps: &[(u64, u64, u64, u64)],
    mutate: F,
) -> PathBuf {
    let wal_dir = dir.join(subdir);
    std::fs::create_dir_all(&wal_dir).expect("create wal dir");
    let mut seg = TestWalSeg::new(1, 1);
    for &(gen, pub_, base, base_pub) in stamps {
        let _ = append_table_dir_gen(
            &mut seg,
            REF_DIR,
            &WalGen {
                gen,
                publisher_fxid: pub_,
                base_gen: base,
                base_publisher_fxid: base_pub,
            },
        );
    }
    mutate(&mut seg);
    let _ = write_wal_segment(&wal_dir, 1, 1, &seg);
    wal_dir
}

fn write_pg_subtrans_parent(dir: &Path, xid: u32, parent: u32) {
    // xid/parent are in page 0 for these fixtures; every entry is 4 bytes and
    // an SLRU page is BLCKSZ bytes. A complete page is required.
    let mut page = vec![0u8; BLCKSZ];
    let off = (xid as usize) * 4;
    page[off..off + 4].copy_from_slice(&parent.to_ne_bytes());
    write_file(&dir.join("pg_subtrans/0000"), &page);
}

fn write_pg_twophase(dir: &Path, fxid: u64) {
    let epoch = (fxid >> 32) as u32;
    let xid = fxid as u32;
    write_file(
        &dir.join(format!("pg_twophase/{epoch:08X}{xid:08X}")),
        b"prepared",
    );
}

#[test]
fn walgen_check_recovery_state_classifies_committed_aborted_and_in_progress() {
    // DB_SHUTDOWNED_IN_RECOVERY (standby/PITR stopped image): explicit
    // committed/aborted CLOG statuses are durable and trusted.
    for (label, status, expected_code) in [
        ("walgen-recovery-committed", 1u8, 1),
        ("walgen-recovery-aborted", 2u8, 0),
    ] {
        let fx = walgen_fixture(label, true);
        let wal_dir =
            write_walgen_segment(fx.dir.path(), "wal_recovery", &canonical_plus_ahead(10));
        set_control_state(fx.dir.path(), DB_SHUTDOWNED_IN_RECOVERY);
        set_control_next_xid(fx.dir.path(), 20);
        set_pg_xact_status(fx.dir.path(), 10, status);
        let (stdout, stderr, code) = run_check_wal(fx.dir.path(), &wal_dir, false);
        assert_eq!(code, expected_code, "{label}: {stderr}");
        if expected_code == 0 {
            assert!(
                stdout.contains("Columnar WAL aborted generation records ignored: 1\n"),
                "{label}: {stdout}"
            );
            let (_, verbose_err, verbose_code) = run_check_wal(fx.dir.path(), &wal_dir, true);
            assert_eq!(verbose_code, 0, "{label}: {verbose_err}");
            assert!(
                verbose_err.contains("pg_xact marks xid 10 aborted")
                    && verbose_err.contains("[evidence: CLOG]"),
                "{label}: {verbose_err}"
            );
        } else {
            assert!(
                stderr.contains("missing_generation")
                    && stderr.contains("publisher fxid 10 status committed")
                    && stderr.contains("pg_xact marks xid 10 committed")
                    && stderr.contains("[evidence: CLOG]"),
                "{label}: {stderr}"
            );
            assert!(
                stdout.contains("Columnar WAL aborted generation records ignored: 0\n"),
                "{label}: {stdout}"
            );
        }
    }

    // In-progress in recovery remains fail-closed, even with no prepared file.
    let fx = walgen_fixture("walgen-recovery-inprogress", true);
    let wal_dir = write_walgen_segment(
        fx.dir.path(),
        "wal_recovery_inprogress",
        &canonical_plus_ahead(10),
    );
    set_control_state(fx.dir.path(), DB_SHUTDOWNED_IN_RECOVERY);
    set_control_next_xid(fx.dir.path(), 20);
    set_pg_xact_status(fx.dir.path(), 10, 0);
    let (stdout, stderr, code) = run_check_wal(fx.dir.path(), &wal_dir, false);
    assert_eq!(code, 1);
    assert!(
        stderr.contains("publisher fxid 10 status in-progress")
            && stderr.contains("not a clean primary shutdown"),
        "{stderr}"
    );
    assert!(
        stdout.contains("Columnar WAL aborted generation records ignored: 0\n"),
        "{stdout}"
    );
}

#[test]
fn walgen_check_archive_recovery_state_uses_explicit_status_and_fails_closed_in_progress() {
    // Crash-stopped standby copy (DB_IN_ARCHIVE_RECOVERY) is accepted by
    // read-only --check, with the same fail-closed publisher classification
    // as DB_SHUTDOWNED_IN_RECOVERY: explicit CLOG/WAL terminal evidence is
    // trusted, in-progress remains InProgress, and no crash-implicit abort.
    let warning_prefix =
        "pg_checksums: warning: cluster is in archive recovery state; running read-only --check";

    let fx = walgen_fixture("walgen-archive-recovery-aborted", true);
    let wal_dir = write_walgen_segment(
        fx.dir.path(),
        "wal_archive_recovery",
        &canonical_plus_ahead(10),
    );
    set_control_state(fx.dir.path(), DB_IN_ARCHIVE_RECOVERY);
    set_control_next_xid(fx.dir.path(), 20);
    set_pg_xact_status(fx.dir.path(), 10, 2);
    let (stdout, stderr, code) = run_check_wal(fx.dir.path(), &wal_dir, false);
    assert_eq!(code, 0, "{stderr}");
    assert!(stderr.starts_with(warning_prefix), "{stderr}");
    assert!(
        stdout.contains("Columnar WAL aborted generation records ignored: 1\n"),
        "{stdout}"
    );
    let (_, verbose_err, verbose_code) = run_check_wal(fx.dir.path(), &wal_dir, true);
    assert_eq!(verbose_code, 0, "{verbose_err}");
    assert!(
        verbose_err.starts_with(warning_prefix)
            && verbose_err.contains("pg_xact marks xid 10 aborted")
            && verbose_err.contains("[evidence: CLOG]"),
        "{verbose_err}"
    );

    let fx = walgen_fixture("walgen-archive-recovery-committed", true);
    let wal_dir = write_walgen_segment(
        fx.dir.path(),
        "wal_archive_recovery",
        &canonical_plus_ahead(10),
    );
    set_control_state(fx.dir.path(), DB_IN_ARCHIVE_RECOVERY);
    set_control_next_xid(fx.dir.path(), 20);
    set_pg_xact_status(fx.dir.path(), 10, 1);
    let (stdout, stderr, code) = run_check_wal(fx.dir.path(), &wal_dir, false);
    assert_eq!(code, 1, "{stderr}");
    assert!(stderr.starts_with(warning_prefix), "{stderr}");
    assert!(
        stderr.contains("missing_generation")
            && stderr.contains("publisher fxid 10 status committed"),
        "{stderr}"
    );
    assert!(
        stdout.contains("Columnar WAL aborted generation records ignored: 0\n"),
        "{stdout}"
    );

    let fx = walgen_fixture("walgen-archive-recovery-in-progress", true);
    let wal_dir = write_walgen_segment(
        fx.dir.path(),
        "wal_archive_recovery_inprogress",
        &canonical_plus_ahead(10),
    );
    set_control_state(fx.dir.path(), DB_IN_ARCHIVE_RECOVERY);
    set_control_next_xid(fx.dir.path(), 20);
    set_pg_xact_status(fx.dir.path(), 10, 0);
    let (stdout, stderr, code) = run_check_wal(fx.dir.path(), &wal_dir, false);
    assert_eq!(code, 1, "{stderr}");
    assert!(stderr.starts_with(warning_prefix), "{stderr}");
    assert!(
        stderr.contains("publisher fxid 10 status in-progress")
            && stderr.contains("not a clean primary shutdown (state 5)"),
        "{stderr}"
    );
    assert!(
        stdout.contains("Columnar WAL aborted generation records ignored: 0\n"),
        "{stdout}"
    );
}

#[test]
fn walgen_check_wal_terminal_records_supplement_missing_and_truncated_clog() {
    // Missing pg_xact + correlated WAL commit -> committed, denied ignore.
    let fx = walgen_fixture("walgen-wal-commit-missing-clog", true);
    let wal_dir = write_walgen_segment_with_xacts(
        fx.dir.path(),
        "wal_wal_commit",
        &canonical_plus_ahead(10),
        |seg| {
            append_xact_commit(seg, 10);
        },
    );
    set_control_next_xid(fx.dir.path(), 20);
    let (stdout, stderr, code) = run_check_wal(fx.dir.path(), &wal_dir, false);
    assert_eq!(code, 1);
    assert!(
        stderr.contains("publisher fxid 10 status committed")
            && stderr.contains("pg_xact status for xid 10 unavailable")
            && stderr.contains("WAL RM_XACT commit record")
            && stderr.contains("[evidence: WAL]"),
        "{stderr}"
    );
    assert!(
        stdout.contains("Columnar WAL aborted generation records ignored: 0\n"),
        "{stdout}"
    );

    // Missing pg_xact + correlated WAL abort -> provably aborted and ignored.
    let fx = walgen_fixture("walgen-wal-abort-missing-clog", true);
    let wal_dir = write_walgen_segment_with_xacts(
        fx.dir.path(),
        "wal_wal_abort",
        &canonical_plus_ahead(10),
        |seg| {
            append_xact_abort(seg, 10);
        },
    );
    set_control_next_xid(fx.dir.path(), 20);
    let (stdout, stderr, code) = run_check_wal(fx.dir.path(), &wal_dir, false);
    assert_eq!(code, 0, "{stderr}");
    assert!(
        stdout.contains("Columnar WAL aborted generation records ignored: 1\n"),
        "{stdout}"
    );
    let (_, verbose_err, verbose_code) = run_check_wal(fx.dir.path(), &wal_dir, true);
    assert_eq!(verbose_code, 0, "{verbose_err}");
    assert!(
        verbose_err.contains("gen 4 publisher fxid 10")
            && verbose_err.contains("WAL RM_XACT abort record")
            && verbose_err.contains("[evidence: WAL]"),
        "{verbose_err}"
    );

    // Truncated CLOG page + WAL abort also resolves from WAL.
    let fx = walgen_fixture("walgen-wal-abort-truncated-clog", true);
    let wal_dir = write_walgen_segment_with_xacts(
        fx.dir.path(),
        "wal_wal_abort_trunc",
        &canonical_plus_ahead(10),
        |seg| {
            append_xact_abort(seg, 10);
        },
    );
    set_control_next_xid(fx.dir.path(), 20);
    write_file(&fx.dir.path().join("pg_xact/0000"), &[0u8; 7]);
    let (stdout, stderr, code) = run_check_wal(fx.dir.path(), &wal_dir, false);
    assert_eq!(code, 0, "{stderr}");
    assert!(
        stdout.contains("Columnar WAL aborted generation records ignored: 1\n"),
        "{stdout}"
    );

    // CLOG in-progress + WAL abort -> both sources agree aborted (WAL proves it).
    let fx = walgen_fixture("walgen-wal-abort-clog-inprogress", true);
    let wal_dir = write_walgen_segment_with_xacts(
        fx.dir.path(),
        "wal_wal_abort_both",
        &canonical_plus_ahead(10),
        |seg| {
            append_xact_abort(seg, 10);
        },
    );
    set_control_next_xid(fx.dir.path(), 20);
    set_pg_xact_status(fx.dir.path(), 10, 0);
    let (stdout, stderr, code) = run_check_wal(fx.dir.path(), &wal_dir, true);
    assert_eq!(code, 0, "{stderr}");
    assert!(
        stdout.contains("Columnar WAL aborted generation records ignored: 1\n"),
        "{stdout}"
    );
    assert!(
        stderr.contains("pg_xact marks xid 10 in progress but WAL RM_XACT abort record")
            && stderr.contains("[evidence: CLOG+WAL]"),
        "{stderr}"
    );

    // WAL subxact list resolves a subcommitted child even when pg_subtrans is
    // absent: commit record for top parent 9 lists child 10.
    let fx = walgen_fixture("walgen-wal-subxact-commit", true);
    let wal_dir = write_walgen_segment_with_xacts(
        fx.dir.path(),
        "wal_wal_subxact",
        &canonical_plus_ahead(10),
        |seg| {
            append_xact_commit_with_subxacts(seg, 9, &[10]);
        },
    );
    set_control_next_xid(fx.dir.path(), 20);
    set_pg_xact_status(fx.dir.path(), 10, 3);
    let (stdout, stderr, code) = run_check_wal(fx.dir.path(), &wal_dir, false);
    assert_eq!(code, 1);
    assert!(
        stderr.contains("publisher fxid 10 status committed")
            && stderr.contains("pg_xact marks xid 10 subcommitted")
            && stderr.contains("WAL RM_XACT commit record"),
        "{stderr}"
    );
    assert!(
        stdout.contains("Columnar WAL aborted generation records ignored: 0\n"),
        "{stdout}"
    );

    // WAL abort record before the publisher's TABLE_DIR_GEN LSN cannot prove
    // the ahead record aborted; missing CLOG stays unknown.
    let fx = walgen_fixture("walgen-wal-before-publish", true);
    let wal_dir = fx.dir.path().join("wal_before_publish");
    std::fs::create_dir_all(&wal_dir).expect("create wal dir");
    let mut seg = TestWalSeg::new(1, 1);
    for &(gen, pub_, base, base_pub) in &canonical_plus_ahead(10)[..3] {
        let _ = append_table_dir_gen(
            &mut seg,
            REF_DIR,
            &WalGen {
                gen,
                publisher_fxid: pub_,
                base_gen: base,
                base_publisher_fxid: base_pub,
            },
        );
    }
    let _ = append_xact_abort(&mut seg, 10);
    for &(gen, pub_, base, base_pub) in &canonical_plus_ahead(10)[3..] {
        let _ = append_table_dir_gen(
            &mut seg,
            REF_DIR,
            &WalGen {
                gen,
                publisher_fxid: pub_,
                base_gen: base,
                base_publisher_fxid: base_pub,
            },
        );
    }
    let _ = write_wal_segment(&wal_dir, 1, 1, &seg);
    set_control_next_xid(fx.dir.path(), 20);
    let (stdout, stderr, code) = run_check_wal(fx.dir.path(), &wal_dir, false);
    assert_eq!(code, 1);
    assert!(
        stderr.contains("publisher fxid 10 status unknown")
            && stderr.contains("no WAL RM_XACT commit/abort/prepare record"),
        "{stderr}"
    );
    assert!(
        stdout.contains("Columnar WAL aborted generation records ignored: 0\n"),
        "{stdout}"
    );
}

#[test]
fn walgen_check_prepared_wal_records_and_prepared_files_fail_closed_or_resolve() {
    // COMMIT_PREPARED resolves a prepared file/missing CLOG to committed.
    let fx = walgen_fixture("walgen-prepared-commit", true);
    let wal_dir = write_walgen_segment_with_xacts(
        fx.dir.path(),
        "wal_prepared_commit",
        &canonical_plus_ahead(10),
        |seg| {
            append_xact_commit_prepared(seg, 10);
        },
    );
    set_control_next_xid(fx.dir.path(), 20);
    write_pg_twophase(fx.dir.path(), 10);
    let (_, stderr, code) = run_check_wal(fx.dir.path(), &wal_dir, false);
    assert_eq!(code, 1);
    assert!(
        stderr.contains("publisher fxid 10 status committed")
            && stderr.contains("WAL RM_XACT commit record"),
        "{stderr}"
    );

    // ABORT_PREPARED resolves a prepared file/missing CLOG to aborted.
    let fx = walgen_fixture("walgen-prepared-abort", true);
    let wal_dir = write_walgen_segment_with_xacts(
        fx.dir.path(),
        "wal_prepared_abort",
        &canonical_plus_ahead(10),
        |seg| {
            append_xact_abort_prepared(seg, 10);
        },
    );
    set_control_next_xid(fx.dir.path(), 20);
    write_pg_twophase(fx.dir.path(), 10);
    let (stdout, stderr, code) = run_check_wal(fx.dir.path(), &wal_dir, false);
    assert_eq!(code, 0, "{stderr}");
    assert!(
        stdout.contains("Columnar WAL aborted generation records ignored: 1\n"),
        "{stdout}"
    );

    // PREPARE only (clean primary, no prepared file) is still in-progress, not
    // a crash-implicit abort.
    let fx = walgen_fixture("walgen-prepared-only-wal", true);
    let wal_dir = write_walgen_segment_with_xacts(
        fx.dir.path(),
        "wal_prepare_only",
        &canonical_plus_ahead(10),
        |seg| {
            append_xact_prepare(seg, 10, &[]);
        },
    );
    set_control_next_xid(fx.dir.path(), 20);
    set_pg_xact_status(fx.dir.path(), 10, 0);
    let (stdout, stderr, code) = run_check_wal(fx.dir.path(), &wal_dir, false);
    assert_eq!(code, 1);
    assert!(
        stderr.contains("publisher fxid 10 status in-progress")
            && stderr.contains("WAL RM_XACT PREPARE record"),
        "{stderr}"
    );
    assert!(
        stdout.contains("Columnar WAL aborted generation records ignored: 0\n"),
        "{stdout}"
    );

    // Prepared file alone with missing CLOG is in-progress/prepared fail-closed.
    let fx = walgen_fixture("walgen-prepared-file-missing-clog", true);
    let wal_dir = write_walgen_segment(
        fx.dir.path(),
        "wal_prepared_file_only",
        &canonical_plus_ahead(10),
    );
    set_control_next_xid(fx.dir.path(), 20);
    write_pg_twophase(fx.dir.path(), 10);
    let (stdout, stderr, code) = run_check_wal(fx.dir.path(), &wal_dir, false);
    assert_eq!(code, 1);
    assert!(
        stderr.contains("publisher fxid 10 status in-progress")
            && stderr.contains("prepared-transaction state file exists")
            && stderr.contains("[evidence: prepared-file]"),
        "{stderr}"
    );
    assert!(
        stdout.contains("Columnar WAL aborted generation records ignored: 0\n"),
        "{stdout}"
    );
}

#[test]
fn walgen_check_refuses_clog_wal_conflicts_and_wal_self_conflicts() {
    // CLOG aborted + WAL commit conflict -> Unknown fail closed.
    let fx = walgen_fixture("walgen-conflict-clog-aborted-wal-commit", true);
    let wal_dir = write_walgen_segment_with_xacts(
        fx.dir.path(),
        "wal_conflict_abort_commit",
        &canonical_plus_ahead(10),
        |seg| {
            append_xact_commit(seg, 10);
        },
    );
    set_control_next_xid(fx.dir.path(), 20);
    set_pg_xact_status(fx.dir.path(), 10, 2);
    let (stdout, stderr, code) = run_check_wal(fx.dir.path(), &wal_dir, false);
    assert_eq!(code, 1);
    assert!(
        stderr.contains("publisher fxid 10 status unknown")
            && stderr
                .contains("conflict: pg_xact marks xid 10 aborted but WAL RM_XACT commit record")
            && stderr.contains("[evidence: CLOG+WAL]"),
        "{stderr}"
    );
    assert!(
        stdout.contains("Columnar WAL aborted generation records ignored: 0\n"),
        "{stdout}"
    );

    // CLOG committed + WAL abort conflict -> Unknown fail closed.
    let fx = walgen_fixture("walgen-conflict-clog-committed-wal-abort", true);
    let wal_dir = write_walgen_segment_with_xacts(
        fx.dir.path(),
        "wal_conflict_commit_abort",
        &canonical_plus_ahead(10),
        |seg| {
            append_xact_abort(seg, 10);
        },
    );
    set_control_next_xid(fx.dir.path(), 20);
    set_pg_xact_status(fx.dir.path(), 10, 1);
    let (stdout, stderr, code) = run_check_wal(fx.dir.path(), &wal_dir, false);
    assert_eq!(code, 1);
    assert!(
        stderr.contains("publisher fxid 10 status unknown")
            && stderr.contains("pg_xact marks xid 10 committed but WAL RM_XACT abort record")
            && stderr.contains("[evidence: CLOG+WAL]"),
        "{stderr}"
    );
    assert!(
        stdout.contains("Columnar WAL aborted generation records ignored: 0\n"),
        "{stdout}"
    );

    // WAL self-conflict commit + abort -> Unknown fail closed; repair refuses
    // with zero writes.
    let fx = walgen_fixture("walgen-conflict-wal-self", true);
    let wal_dir = write_walgen_segment_with_xacts(
        fx.dir.path(),
        "wal_self_conflict",
        &canonical_plus_ahead(10),
        |seg| {
            append_xact_commit(seg, 10);
            append_xact_abort(seg, 10);
        },
    );
    set_control_next_xid(fx.dir.path(), 20);
    let (stdout, stderr, code) = run_check_wal(fx.dir.path(), &wal_dir, false);
    assert_eq!(code, 1);
    assert!(
        stderr.contains("publisher fxid 10 status unknown")
            && stderr.contains("WAL RM_XACT records conflict for xid 10"),
        "{stderr}"
    );
    assert!(
        stdout.contains("Columnar WAL aborted generation records ignored: 0\n"),
        "{stdout}"
    );
    std::fs::remove_file(fx.mdir.join(WALGEN_FILE_NAME)).expect("remove WALGEN");
    let before = snapshot_tree(fx.dir.path());
    let (_, repair_err, repair_code) = run_walgen_repair_in(fx.dir.path(), &wal_dir);
    assert_eq!(repair_code, 1);
    assert!(
        repair_err.contains("WALGEN repair refused")
            && repair_err.contains("publisher fxid 10 status unknown"),
        "{repair_err}"
    );
    assert_eq!(
        before,
        snapshot_tree(fx.dir.path()),
        "conflict refusal must not write"
    );
}

#[test]
fn walgen_check_subcommitted_resolves_via_pg_subtrans_or_refuses() {
    // Complete pg_subtrans page + committed parent -> committed, denied ignore.
    let fx = walgen_fixture("walgen-subtrans-committed", true);
    let wal_dir = write_walgen_segment(
        fx.dir.path(),
        "wal_subtrans_committed",
        &canonical_plus_ahead(10),
    );
    set_control_next_xid(fx.dir.path(), 20);
    set_pg_xact_status(fx.dir.path(), 10, 3);
    set_pg_xact_status(fx.dir.path(), 9, 1);
    write_pg_subtrans_parent(fx.dir.path(), 10, 9);
    let (stdout, stderr, code) = run_check_wal(fx.dir.path(), &wal_dir, false);
    assert_eq!(code, 1);
    assert!(
        stderr.contains("publisher fxid 10 status committed")
            && stderr.contains("pg_xact marks xid 10 subcommitted")
            && stderr.contains("pg_subtrans resolves parent xid 9"),
        "{stderr}"
    );
    assert!(
        stdout.contains("Columnar WAL aborted generation records ignored: 0\n"),
        "{stdout}"
    );

    // Aborted top parent -> child aborted and ignored.
    set_pg_xact_status(fx.dir.path(), 9, 2);
    let (stdout, stderr, code) = run_check_wal(fx.dir.path(), &wal_dir, true);
    assert_eq!(code, 0, "{stderr}");
    assert!(
        stdout.contains("Columnar WAL aborted generation records ignored: 1\n"),
        "{stdout}"
    );
    assert!(
        stderr.contains("pg_subtrans resolves parent xid 9")
            && stderr.contains("pg_xact marks xid 9 aborted"),
        "{stderr}"
    );

    // Missing pg_subtrans -> unknown fail closed.
    std::fs::remove_dir_all(fx.dir.path().join("pg_subtrans")).expect("remove pg_subtrans");
    let (stdout, stderr, code) = run_check_wal(fx.dir.path(), &wal_dir, false);
    assert_eq!(code, 1);
    assert!(
        stderr.contains("publisher fxid 10 status unknown")
            && stderr.contains("pg_subtrans parent lookup for xid 10 unavailable"),
        "{stderr}"
    );
    assert!(
        stdout.contains("Columnar WAL aborted generation records ignored: 0\n"),
        "{stdout}"
    );

    // Truncated pg_subtrans page -> unknown fail closed.
    write_file(&fx.dir.path().join("pg_subtrans/0000"), &[0u8; 7]);
    let (_, stderr, code) = run_check_wal(fx.dir.path(), &wal_dir, false);
    assert_eq!(code, 1);
    assert!(
        stderr.contains("publisher fxid 10 status unknown")
            && stderr.contains("could not read full SLRU page"),
        "{stderr}"
    );
}

#[test]
fn walgen_check_rejects_recycled_and_future_fxids_with_wal_or_clog() {
    // Publisher fxid below checkpoint oldestXid cannot trust a recycled/frozen
    // CLOG slot or WAL record.
    let fx = walgen_fixture("walgen-oldest-xid", true);
    let wal_dir = write_walgen_segment_with_xacts(
        fx.dir.path(),
        "wal_oldest_xid",
        &canonical_plus_ahead(10),
        |seg| {
            append_xact_abort(seg, 10);
        },
    );
    set_control_next_xid(fx.dir.path(), 20);
    set_control_oldest_xid(fx.dir.path(), 11);
    set_pg_xact_status(fx.dir.path(), 10, 2);
    let (stdout, stderr, code) = run_check_wal(fx.dir.path(), &wal_dir, false);
    assert_eq!(code, 1);
    assert!(
        stderr.contains("publisher fxid 10 status unknown")
            && stderr.contains("older than pg_control checkpoint oldestXid"),
        "{stderr}"
    );
    assert!(
        stdout.contains("Columnar WAL aborted generation records ignored: 0\n"),
        "{stdout}"
    );

    // Future fxid (not below checkpoint nextXid) stays unknown even with WAL.
    let fx = walgen_fixture("walgen-future-fxid", true);
    let wal_dir = write_walgen_segment_with_xacts(
        fx.dir.path(),
        "wal_future_fxid",
        &canonical_plus_ahead(25),
        |seg| {
            append_xact_abort(seg, 25);
        },
    );
    set_control_next_xid(fx.dir.path(), 20);
    let (stdout, stderr, code) = run_check_wal(fx.dir.path(), &wal_dir, false);
    assert_eq!(code, 1);
    assert!(
        stderr.contains("publisher fxid 25 status unknown")
            && stderr.contains("not below pg_control checkpoint nextXid 20"),
        "{stderr}"
    );
    assert!(
        stdout.contains("Columnar WAL aborted generation records ignored: 0\n"),
        "{stdout}"
    );
}

#[test]
fn walgen_check_malformed_xact_records_fail_closed_and_repair_refuses() {
    let fx = walgen_fixture("walgen-malformed-xact", true);
    let wal_dir = write_walgen_segment_with_xacts(
        fx.dir.path(),
        "wal_malformed_xact",
        &canonical_plus_ahead(10),
        |seg| {
            // Truncated plain COMMIT payload (xact_time needs 8 bytes).
            append_malformed_xact(seg, T_XLOG_XACT_COMMIT, 10, &[0u8; 3]);
        },
    );
    set_control_next_xid(fx.dir.path(), 20);
    set_pg_xact_status(fx.dir.path(), 10, 2);
    let (stdout, stderr, code) = run_check_wal(fx.dir.path(), &wal_dir, false);
    assert_eq!(code, 1);
    assert!(
        stderr.contains("malformed RM_XACT record at LSN") && stderr.contains("truncated"),
        "{stderr}"
    );
    assert!(
        stdout.contains("Bad WAL transaction records: 1\n"),
        "{stdout}"
    );

    // Repair refuses before planning/writing any WALGEN.
    std::fs::remove_file(fx.mdir.join(WALGEN_FILE_NAME)).expect("remove WALGEN");
    let before = snapshot_tree(fx.dir.path());
    let (_, repair_err, repair_code) = run_walgen_repair_in(fx.dir.path(), &wal_dir);
    assert_eq!(repair_code, 1);
    assert!(
        repair_err.contains("WALGEN repair refused (no files changed)")
            && repair_err.contains("malformed RM_XACT transaction record"),
        "{repair_err}"
    );
    assert_eq!(before, snapshot_tree(fx.dir.path()));
}

#[test]
fn walgen_repair_ignores_wal_and_recovery_proven_aborted_ahead_records() {
    // WAL abort evidence (missing pg_xact) lets repair rebuild a missing
    // WALGEN from the effective chain.
    let fx = walgen_fixture("walgen-repair-wal-aborted-ahead", true);
    let wal_dir = write_walgen_segment_with_xacts(
        fx.dir.path(),
        "wal_repair_abort",
        &canonical_plus_ahead(10),
        |seg| {
            append_xact_abort(seg, 10);
        },
    );
    set_control_next_xid(fx.dir.path(), 20);
    let original = std::fs::read(fx.mdir.join(WALGEN_FILE_NAME)).expect("read WALGEN");
    std::fs::remove_file(fx.mdir.join(WALGEN_FILE_NAME)).expect("remove WALGEN");
    let (stdout, stderr, code) = run_walgen_repair_in(fx.dir.path(), &wal_dir);
    assert_eq!(code, 0, "{stderr}");
    assert!(
        stdout.contains("WALGEN repaired: 1\n")
            && stdout.contains("WALGEN aborted WAL generation records ignored: 1\n"),
        "{stdout}"
    );
    assert_eq!(
        std::fs::read(fx.mdir.join(WALGEN_FILE_NAME)).expect("read repaired WALGEN"),
        original,
        "repair must rebuild the exact effective chain stamp"
    );

    // Recovery-state explicit CLOG aborted also lets repair rebuild.
    let fx = walgen_fixture("walgen-repair-recovery-aborted-ahead", true);
    let wal_dir = write_walgen_segment(
        fx.dir.path(),
        "wal_repair_recovery_abort",
        &canonical_plus_ahead(10),
    );
    set_control_state(fx.dir.path(), DB_SHUTDOWNED_IN_RECOVERY);
    set_control_next_xid(fx.dir.path(), 20);
    set_pg_xact_status(fx.dir.path(), 10, 2);
    let original = std::fs::read(fx.mdir.join(WALGEN_FILE_NAME)).expect("read WALGEN");
    std::fs::remove_file(fx.mdir.join(WALGEN_FILE_NAME)).expect("remove WALGEN");
    let (stdout, stderr, code) = run_walgen_repair_in(fx.dir.path(), &wal_dir);
    assert_eq!(code, 0, "{stderr}");
    assert!(
        stdout.contains("WALGEN repaired: 1\n")
            && stdout.contains("WALGEN aborted WAL generation records ignored: 1\n"),
        "{stdout}"
    );
    assert_eq!(
        std::fs::read(fx.mdir.join(WALGEN_FILE_NAME)).expect("read repaired WALGEN"),
        original
    );
}
