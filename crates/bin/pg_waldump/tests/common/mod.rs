//! Deterministic synthetic WAL segment fixtures for pg_waldump CLI tests.
//! The fixture uses the minimum valid PG18 segment size (1 MB) so the stock
//! official pg_waldump can read the same files for differential checks.

use std::fs;
use std::path::Path;

pub const SEG_SIZE: usize = 1024 * 1024;
pub const SEG_SIZE_U64: u64 = SEG_SIZE as u64;
pub const PAGE_SIZE: usize = 8192;
pub const REC_HDR: usize = 24;
pub const LONG_HDR: usize = 40;
pub const SHORT_HDR: usize = 24;
pub const SYS_ID: u64 = 0x1122_3344_5566_7788;
pub const BLCKSZ: usize = 8192;

const XLOG_PAGE_MAGIC: u16 = 0xD118;
const XLP_FIRST_IS_CONTRECORD: u16 = 0x0001;
const XLP_LONG_HEADER: u16 = 0x0002;

fn header_size_at(lsn: u64) -> u64 {
    if lsn.is_multiple_of(SEG_SIZE_U64) {
        LONG_HDR as u64
    } else {
        SHORT_HDR as u64
    }
}

pub struct WalSeg {
    base: u64,
    tli: u32,
    buf: Vec<u8>,
    insert: u64,
    prev: u64,
}

impl WalSeg {
    pub fn new(segno: u64) -> Self {
        let base = segno * SEG_SIZE_U64;
        let mut seg = WalSeg {
            base,
            tli: 1,
            buf: vec![0u8; SEG_SIZE],
            insert: base,
            prev: 0,
        };
        seg.page_init(base, 0);
        seg.insert = base + LONG_HDR as u64;
        seg
    }

    fn off(&self, lsn: u64) -> usize {
        (lsn - self.base) as usize
    }

    fn page_init(&mut self, pageaddr: u64, rem_len: u32) {
        let long = pageaddr.is_multiple_of(SEG_SIZE_U64);
        let mut info: u16 = 0;
        if long {
            info |= XLP_LONG_HEADER;
        }
        if rem_len > 0 {
            info |= XLP_FIRST_IS_CONTRECORD;
        }
        let o = self.off(pageaddr);
        self.buf[o..o + 2].copy_from_slice(&XLOG_PAGE_MAGIC.to_ne_bytes());
        self.buf[o + 2..o + 4].copy_from_slice(&info.to_ne_bytes());
        self.buf[o + 4..o + 8].copy_from_slice(&self.tli.to_ne_bytes());
        self.buf[o + 8..o + 16].copy_from_slice(&pageaddr.to_ne_bytes());
        self.buf[o + 16..o + 20].copy_from_slice(&rem_len.to_ne_bytes());
        if long {
            self.buf[o + 24..o + 32].copy_from_slice(&SYS_ID.to_ne_bytes());
            self.buf[o + 32..o + 36].copy_from_slice(&(SEG_SIZE as u32).to_ne_bytes());
            self.buf[o + 36..o + 40].copy_from_slice(&(PAGE_SIZE as u32).to_ne_bytes());
        }
    }

    pub fn append(&mut self, rmid: u8, info: u8, xid: u32, body: &[u8]) -> u64 {
        if self.insert.is_multiple_of(PAGE_SIZE as u64) {
            self.page_init(self.insert, 0);
            self.insert += header_size_at(self.insert);
        }
        let start = self.insert;
        let tot_len = (REC_HDR + body.len()) as u32;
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
        crc = crc32c::pg_comp_crc32c(crc, &rec[REC_HDR..]);
        crc = crc32c::pg_comp_crc32c(crc, &rec[..20]);
        let crc = crc32c::fin_crc32c(crc);
        rec[20..24].copy_from_slice(&crc.to_ne_bytes());

        let mut pos = start;
        let mut written = 0usize;
        while written < rec.len() {
            if pos.is_multiple_of(PAGE_SIZE as u64) {
                self.page_init(pos, (rec.len() - written) as u32);
                pos += header_size_at(pos);
            }
            let page_off = (pos % PAGE_SIZE as u64) as usize;
            let page_free = PAGE_SIZE - page_off;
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

    pub fn bytes(&self) -> &[u8] {
        &self.buf
    }

    pub fn end_lsn(&self) -> u64 {
        self.insert
    }
}

pub fn main_data_body(data: &[u8]) -> Vec<u8> {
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

pub struct BlockSpec<'a> {
    pub block_id: u8,
    pub fork: u8,
    pub rlocator: (u32, u32, u32),
    pub blkno: u32,
    pub data: &'a [u8],
    pub image: Option<(&'a [u8], u16, u16, u8)>, // bytes, hole offset, hole length, extra info
}

pub fn block_body(blocks: &[BlockSpec<'_>], main: &[u8]) -> Vec<u8> {
    let mut hdr = Vec::new();
    let mut payload = Vec::new();
    for b in blocks {
        let mut fork_flags = b.fork & 0x0F;
        if !b.data.is_empty() {
            fork_flags |= 0x20; // BKPBLOCK_HAS_DATA
        }
        if b.image.is_some() {
            fork_flags |= 0x10; // BKPBLOCK_HAS_IMAGE
        }
        hdr.push(b.block_id);
        hdr.push(fork_flags);
        hdr.extend_from_slice(&(b.data.len() as u16).to_ne_bytes());
        if let Some((img, hole_off, hole_len, extra)) = b.image {
            hdr.extend_from_slice(&(img.len() as u16).to_ne_bytes());
            hdr.extend_from_slice(&hole_off.to_ne_bytes());
            let mut bimg_info: u8 = extra | 0x02; // BKPIMAGE_APPLY
            if hole_len > 0 {
                bimg_info |= 0x01; // BKPIMAGE_HAS_HOLE
            }
            hdr.push(bimg_info);
            payload.extend_from_slice(img);
        }
        hdr.extend_from_slice(&b.rlocator.0.to_ne_bytes());
        hdr.extend_from_slice(&b.rlocator.1.to_ne_bytes());
        hdr.extend_from_slice(&b.rlocator.2.to_ne_bytes());
        hdr.extend_from_slice(&b.blkno.to_ne_bytes());
        payload.extend_from_slice(b.data);
    }
    let mut body = hdr;
    if !main.is_empty() {
        if main.len() <= 255 {
            body.push(255);
            body.push(main.len() as u8);
        } else {
            body.push(254);
            body.extend_from_slice(&(main.len() as u32).to_ne_bytes());
        }
    }
    body.extend_from_slice(&payload);
    body.extend_from_slice(main);
    body
}

pub fn seg_file_name(tli: u32, segno: u64) -> String {
    let per = 0x1_0000_0000u64 / SEG_SIZE_U64;
    format!("{tli:08X}{:08X}{:08X}", segno / per, segno % per)
}

pub struct Fixture {
    pub wal_dir: std::path::PathBuf,
    pub lsn1: u64,
    pub lsn2: u64,
    pub lsn3: u64,
    pub lsn4: u64,
    pub lsn5: u64,
    pub end1: u64,
    pub lsn_seg2: u64,
    pub end_seg2: u64,
    pub fp_page: Vec<u8>,
    pub fp_filename: String,
}

pub fn lsn_str(lsn: u64) -> String {
    format!("{:X}/{:08X}", (lsn >> 32) as u32, lsn as u32)
}

pub fn write_fixture(data_dir: &Path) -> Fixture {
    let wal_dir = data_dir.join("pg_wal");
    fs::create_dir_all(&wal_dir).expect("create pg_wal");
    let mut s1 = WalSeg::new(1);
    let lsn1 = s1.append(0, 0x30, 0, &main_data_body(&42u32.to_ne_bytes()));

    let image: Vec<u8> = (0..BLCKSZ - 200).map(|i| (i % 251) as u8).collect();
    let main: [u8; 6] = [24, 0, 2, 0, 0xAA, 0xBB];
    let body = block_body(
        &[
            BlockSpec {
                block_id: 0,
                fork: 0,
                rlocator: (1663, 5, 16384),
                blkno: 42,
                data: b"blockdata",
                image: None,
            },
            BlockSpec {
                block_id: 2,
                fork: 1,
                rlocator: (1663, 5, 16385),
                blkno: 7,
                data: b"",
                image: Some((&image, 100, 200, 0)),
            },
        ],
        &main,
    );
    let lsn2 = s1.append(20, 0x00, 7, &body);

    let main3: [u8; 5] = [8, 0, 1, 0, 0x7F];
    let lsn3 = s1.append(20, 0x00, 9, &main_data_body(&main3));
    let lsn4 = s1.append(200, 0x10, 11, &[]);
    let big = vec![0xCDu8; 9000];
    let lsn5 = s1.append(0, 0xB0, 12, &main_data_body(&big));
    let end1 = s1.end_lsn();
    fs::write(wal_dir.join(seg_file_name(1, 1)), s1.bytes()).expect("write seg1");

    let mut s2 = WalSeg::new(2);
    let lsn_seg2 = s2.append(0, 0x30, 0, &main_data_body(&99u32.to_ne_bytes()));
    let end_seg2 = s2.end_lsn();
    fs::write(wal_dir.join(seg_file_name(1, 2)), s2.bytes()).expect("write seg2");

    let mut fp_page = Vec::with_capacity(BLCKSZ);
    fp_page.extend_from_slice(&image[..100]);
    fp_page.extend(std::iter::repeat_n(0u8, 200));
    fp_page.extend_from_slice(&image[100..]);
    let fp_filename = format!(
        "{:08X}-{:08X}-{:08X}.1663.5.16385.7_fsm",
        1u32,
        (lsn2 >> 32) as u32,
        lsn2 as u32
    );

    Fixture {
        wal_dir,
        lsn1,
        lsn2,
        lsn3,
        lsn4,
        lsn5,
        end1,
        lsn_seg2,
        end_seg2,
        fp_page,
        fp_filename,
    }
}
