//! Minimal pg_waldump: renders every record in a pg_wal directory through the
//! landed xlogreader + the rmgr table's rm_identify/rm_desc, one line per
//! record in pg_waldump's exact format. Differential oracle harness:
//! scripts/waldesc-diff.sh diffs this against real pg_waldump 18.3.

#![allow(non_snake_case)]
#![allow(non_upper_case_globals)]

use std::io::Write;

use stringinfo::StringInfo;
use types_core::{TimeLineID, XLogRecPtr, XLogSegNo};
use types_error::PgResult;
use xlogreader::{XLogReaderRoutine, XLogReaderState, XLogSegmentRoutine};
use xlogreader_seams::{XLogReaderState as ReaderView, XLOG_BLCKSZ};

struct WalDirSource {
    dir: String,
    segsize: u64,
    tli: TimeLineID,
    file: i32,
    open_segno: XLogSegNo,
}

impl WalDirSource {
    fn seg_file_name(&self, segno: XLogSegNo) -> String {
        let per_id = 0x1_0000_0000u64 / self.segsize;
        format!(
            "{:08X}{:08X}{:08X}",
            self.tli,
            segno / per_id,
            segno % per_id
        )
    }

    fn close_file(&mut self) {
        if self.file >= 0 {
            // SAFETY: fd owned by this source.
            unsafe { libc::close(self.file) };
            self.file = -1;
        }
    }
}

impl XLogSegmentRoutine for WalDirSource {
    fn segment_open(
        &mut self,
        _v: &mut ReaderView,
        _next_seg_no: XLogSegNo,
        _tli: &mut TimeLineID,
    ) -> PgResult<()> {
        unreachable!("waldesc opens files in page_read");
    }
    fn segment_close(&mut self, v: &mut ReaderView) {
        self.close_file();
        v.seg.ws_file = -1;
    }
}

impl XLogReaderRoutine for WalDirSource {
    fn page_read(
        &mut self,
        v: &mut ReaderView,
        target_page_ptr: XLogRecPtr,
        _req_len: i32,
        _target_rec_ptr: XLogRecPtr,
        cur_page: &mut [u8],
    ) -> PgResult<i32> {
        let segno = target_page_ptr / self.segsize;
        if self.file >= 0 && segno != self.open_segno {
            self.close_file();
        }
        if self.file < 0 {
            let path = format!("{}/{}", self.dir, self.seg_file_name(segno));
            let cpath = std::ffi::CString::new(path).unwrap();
            // SAFETY: NUL-terminated path, O_RDONLY.
            let fd = unsafe { libc::open(cpath.as_ptr(), libc::O_RDONLY) };
            if fd < 0 {
                return Ok(xlogreader::XLREAD_FAIL);
            }
            self.file = fd;
            self.open_segno = segno;
        }
        let off = (target_page_ptr % self.segsize) as libc::off_t;
        // SAFETY: cur_page is the reader's XLOG_BLCKSZ buffer.
        let r = unsafe {
            libc::pread(
                self.file,
                cur_page.as_mut_ptr() as *mut libc::c_void,
                XLOG_BLCKSZ,
                off,
            )
        };
        if r != XLOG_BLCKSZ as isize {
            return Ok(xlogreader::XLREAD_FAIL);
        }
        v.seg.ws_tli = self.tli;
        Ok(XLOG_BLCKSZ as i32)
    }
}

fn save_fpws(reader: &mut XLogReaderState<'_>, savepath: &str) {
    const FORK_NAMES: [&str; 4] = ["main", "fsm", "vm", "init"];
    for block_id in 0..=reader.XLogRecMaxBlockId().max(-1) {
        let block_id = block_id as u8;
        if !reader.XLogRecHasBlockRef(block_id) || !reader.XLogRecHasBlockImage(block_id) {
            continue;
        }
        let mut page = [0u8; types_core::BLCKSZ];
        if !reader.RestoreBlockImage(block_id, &mut page) {
            eprintln!("waldesc: {}", reader.errormsg_buf_raw().unwrap_or_default());
            std::process::exit(1);
        }
        let (rnode, fork, blk, _) = reader
            .XLogRecGetBlockTagExtended(block_id)
            .expect("block tag");
        let Some(forkname) = FORK_NAMES.get(fork as i32 as usize) else {
            eprintln!("waldesc: invalid fork number: {}", fork as i32 as u32);
            std::process::exit(1);
        };
        let lsn = reader.v.ReadRecPtr;
        let filename = format!(
            "{savepath}/{:08X}-{:08X}-{:08X}.{}.{}.{}.{}_{forkname}",
            reader.v.seg.ws_tli,
            (lsn >> 32) as u32,
            lsn as u32,
            rnode.spcOid,
            rnode.dbOid,
            rnode.relNumber,
            blk,
        );
        if let Err(e) = std::fs::write(&filename, page) {
            eprintln!("waldesc: could not write file \"{filename}\": {e}");
            std::process::exit(1);
        }
    }
}

fn main() {
    let mut args = std::env::args().skip(1).peekable();
    let save_fullpage = args
        .next_if(|a| a.starts_with("--save-fullpage="))
        .map(|a| a["--save-fullpage=".len()..].to_string());
    let dir = args.next().unwrap_or_else(|| {
        eprintln!("usage: waldesc [--save-fullpage=DIR] <pg_wal_dir> [first_segment_file]");
        std::process::exit(2);
    });
    if let Some(path) = &save_fullpage {
        if let Err(e) = std::fs::create_dir_all(path) {
            eprintln!("waldesc: could not create directory \"{path}\": {e}");
            std::process::exit(1);
        }
    }

    let first_seg = match args.next() {
        Some(s) => s,
        None => {
            let mut segs: Vec<String> = std::fs::read_dir(&dir)
                .expect("read pg_wal dir")
                .filter_map(|e| e.ok())
                .map(|e| e.file_name().to_string_lossy().into_owned())
                .filter(|n| n.len() == 24 && n.chars().all(|c| c.is_ascii_hexdigit()))
                .collect();
            segs.sort();
            segs.into_iter().next().unwrap_or_else(|| {
                eprintln!("waldesc: no WAL segment files in {dir}");
                std::process::exit(2);
            })
        }
    };

    let segsize = std::fs::metadata(format!("{dir}/{first_seg}"))
        .expect("stat first segment")
        .len();
    let tli = u32::from_str_radix(&first_seg[..8], 16).expect("segment name tli");
    let log = u64::from_str_radix(&first_seg[8..16], 16).expect("segment name log");
    let seg = u64::from_str_radix(&first_seg[16..24], 16).expect("segment name seg");
    let per_id = 0x1_0000_0000u64 / segsize;
    let start_segno = log * per_id + seg;

    relpath::init_seams();
    waldesc::install_frontend_timestamptz();

    let ctx = Box::leak(Box::new(mcx::MemoryContext::new("waldesc")));
    let mcx = ctx.mcx();

    let mut src = WalDirSource {
        dir: dir.to_string(),
        segsize,
        tli,
        file: -1,
        open_segno: 0,
    };
    let mut reader = XLogReaderState::allocate(mcx, segsize as i32).expect("allocate reader");

    let start = reader
        .XLogFindNextRecord(&mut src, start_segno * segsize)
        .expect("find first record");
    reader.XLogBeginRead(start);

    let stdout = std::io::stdout();
    let mut out = std::io::BufWriter::new(stdout.lock());
    let mut buf = StringInfo::new_in(mcx).expect("stringinfo");

    loop {
        match reader.XLogReadRecord(&mut src) {
            Ok(Some(_)) => {}
            Ok(None) => {
                if let Some(msg) = reader.errormsg() {
                    let lsn = reader.v.ReadRecPtr;
                    eprintln!(
                        "waldesc: error in WAL record at {:X}/{:X}: {msg}",
                        (lsn >> 32) as u32,
                        lsn as u32
                    );
                }
                break;
            }
            Err(e) => {
                eprintln!("waldesc: read error: {e:?}");
                break;
            }
        }

        buf.reset();
        let outcome = waldesc::format_record(&reader, &mut buf, false);
        if let Some(e) = outcome.rm_desc_error {
            let lsn = reader.v.ReadRecPtr;
            eprintln!(
                "waldesc: rm_desc failed at {:X}/{:X}: {e:?}",
                (lsn >> 32) as u32,
                lsn as u32
            );
        }
        if let Some(e) = outcome.append_error {
            let lsn = reader.v.ReadRecPtr;
            eprintln!(
                "waldesc: output formatting failed at {:X}/{:X}: {e:?}",
                (lsn >> 32) as u32,
                lsn as u32
            );
        }
        if let Some(e) = outcome.block_ref_error {
            let lsn = reader.v.ReadRecPtr;
            eprintln!(
                "waldesc: block ref info failed at {:X}/{:X}: {e:?}",
                (lsn >> 32) as u32,
                lsn as u32
            );
        }
        let _ = out.write_all(buf.as_bytes());

        if let Some(path) = &save_fullpage {
            save_fpws(&mut reader, path);
        }
    }
    let _ = out.flush();
}
