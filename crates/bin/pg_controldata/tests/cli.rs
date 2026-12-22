//! pg_controldata CLI tests against synthetic `global/pg_control` fixtures.
//! Expected output lines/warnings follow the PostgreSQL 18.6 C reference
//! (`crates/postgres-18.6-reference/src/bin/pg_controldata/pg_controldata.c`).

use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::atomic::{AtomicUsize, Ordering};

use controldata_utils::{
    crc_of_image, ControlFileData, CATALOG_VERSION_NO, DB_SHUTDOWNED, MOCK_AUTH_NONCE_LEN,
    OFFSETOF_CRC, PG_CONTROL_FILE_SIZE, PG_CONTROL_VERSION, SIZEOF_CONTROL_FILE_DATA,
};
use types_core::FullTransactionId;

static NEXT_ID: AtomicUsize = AtomicUsize::new(0);

struct TempDir {
    path: PathBuf,
}

impl TempDir {
    fn new(label: &str) -> Self {
        let id = NEXT_ID.fetch_add(1, Ordering::Relaxed);
        let path = std::env::temp_dir().join(format!(
            "pg_controldata_{label}_{}_{}",
            std::process::id(),
            id
        ));
        let _ = std::fs::remove_dir_all(&path);
        std::fs::create_dir_all(path.join("global")).expect("create temp datadir");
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
    env!("CARGO_BIN_EXE_pg_controldata")
}

fn sample_control_file() -> ControlFileData {
    let mut cf = ControlFileData::ZEROED;
    cf.system_identifier = 0x1122_3344_5566_7788;
    cf.pg_control_version = PG_CONTROL_VERSION;
    cf.catalog_version_no = CATALOG_VERSION_NO;
    cf.state = DB_SHUTDOWNED;
    cf.time = 0;
    cf.checkPoint = 0x0000_0002_ABCD_EF01;
    cf.checkPointCopy.redo = 0x0000_0001_0000_0028;
    cf.checkPointCopy.ThisTimeLineID = 7;
    cf.checkPointCopy.PrevTimeLineID = 3;
    cf.checkPointCopy.fullPageWrites = true;
    cf.checkPointCopy.wal_level = 2;
    cf.checkPointCopy.nextXid = FullTransactionId::from_epoch_and_xid(5, 1234);
    cf.checkPointCopy.nextOid = 2345;
    cf.checkPointCopy.nextMulti = 42;
    cf.checkPointCopy.nextMultiOffset = 77;
    cf.checkPointCopy.oldestXid = 100;
    cf.checkPointCopy.oldestXidDB = 5;
    cf.checkPointCopy.oldestMulti = 43;
    cf.checkPointCopy.oldestMultiDB = 6;
    cf.checkPointCopy.time = 100;
    cf.checkPointCopy.oldestCommitTsXid = 111;
    cf.checkPointCopy.newestCommitTsXid = 222;
    cf.checkPointCopy.oldestActiveXid = 333;
    cf.unloggedLSN = 0x0000_0000_0000_03E8;
    cf.minRecoveryPoint = 0x0000_0003_0000_0004;
    cf.minRecoveryPointTLI = 2;
    cf.backupStartPoint = 0x0000_0000_0000_0010;
    cf.backupEndPoint = 0x0000_0000_0000_0020;
    cf.backupEndRequired = true;
    cf.wal_level = 2;
    cf.wal_log_hints = true;
    cf.MaxConnections = 100;
    cf.max_worker_processes = 8;
    cf.max_wal_senders = 10;
    cf.max_prepared_xacts = 0;
    cf.max_locks_per_xact = 64;
    cf.track_commit_timestamp = true;
    cf.maxAlign = 8;
    cf.blcksz = 8192;
    cf.relseg_size = 131072;
    cf.xlog_blcksz = 8192;
    cf.xlog_seg_size = 16 * 1024 * 1024;
    cf.nameDataLen = 64;
    cf.indexMaxKeys = 32;
    cf.toast_max_chunk_size = 1996;
    cf.loblksize = 2048;
    cf.float8ByVal = true;
    cf.data_checksum_version = 1;
    cf.default_char_signedness = true;
    for (i, b) in cf.mock_authentication_nonce.iter_mut().enumerate() {
        *b = i as u8;
    }
    assert_eq!(MOCK_AUTH_NONCE_LEN, 32);
    cf
}

fn control_file_image(cf: &ControlFileData) -> Vec<u8> {
    let mut image = cf.to_disk_bytes().to_vec();
    assert_eq!(image.len(), SIZEOF_CONTROL_FILE_DATA);
    let crc = crc_of_image(&image);
    image[OFFSETOF_CRC..OFFSETOF_CRC + 4].copy_from_slice(&crc.to_ne_bytes());
    image
}

fn write_control_file(dir: &TempDir, image: &[u8]) {
    let mut file = vec![0u8; PG_CONTROL_FILE_SIZE.max(image.len())];
    file[..image.len()].copy_from_slice(image);
    std::fs::write(dir.path().join("global/pg_control"), file).expect("write pg_control");
}

fn write_valid_fixture(dir: &TempDir) {
    let cf = sample_control_file();
    let image = control_file_image(&cf);
    write_control_file(dir, &image);
}

fn write_marker(dir: &TempDir, content: &str) {
    std::fs::write(dir.path().join("PGRUST_FORMAT"), content).expect("write marker");
}

const CANONICAL_MARKER: &str = "marker_version=1\n\
pgrust_format_version=1\n\
pg_compat_version=18.6\n\
pg_control_version=1800\n\
catalog_version_no=202506291\n\
xlog_page_magic=0xD118\n\
pgrc_format_version=1\n";

fn expected_output(marker_line: Option<&str>) -> String {
    let mut s = String::from(
        "pg_control version number:            1800\n\
Catalog version number:               202506291\n\
Database system identifier:           1234605616436508552\n\
Database cluster state:               shut down\n\
pg_control last modified:             Thu Jan  1 00:00:00 1970\n\
Latest checkpoint location:           2/ABCDEF01\n\
Latest checkpoint's REDO location:    1/28\n\
Latest checkpoint's REDO WAL file:    000000070000000100000000\n\
Latest checkpoint's TimeLineID:       7\n\
Latest checkpoint's PrevTimeLineID:   3\n\
Latest checkpoint's full_page_writes: on\n\
Latest checkpoint's NextXID:          5:1234\n\
Latest checkpoint's NextOID:          2345\n\
Latest checkpoint's NextMultiXactId:  42\n\
Latest checkpoint's NextMultiOffset:  77\n\
Latest checkpoint's oldestXID:        100\n\
Latest checkpoint's oldestXID's DB:   5\n\
Latest checkpoint's oldestActiveXID:  333\n\
Latest checkpoint's oldestMultiXid:   43\n\
Latest checkpoint's oldestMulti's DB: 6\n\
Latest checkpoint's oldestCommitTsXid:111\n\
Latest checkpoint's newestCommitTsXid:222\n\
Time of latest checkpoint:            Thu Jan  1 00:01:40 1970\n\
Fake LSN counter for unlogged rels:   0/3E8\n\
Minimum recovery ending location:     3/4\n\
Min recovery ending loc's timeline:   2\n\
Backup start location:                0/10\n\
Backup end location:                  0/20\n\
End-of-backup record required:        yes\n\
wal_level setting:                    logical\n\
wal_log_hints setting:                on\n\
max_connections setting:              100\n\
max_worker_processes setting:         8\n\
max_wal_senders setting:              10\n\
max_prepared_xacts setting:           0\n\
max_locks_per_xact setting:           64\n\
track_commit_timestamp setting:       on\n\
Maximum data alignment:               8\n\
Database block size:                  8192\n\
Blocks per segment of large relation: 131072\n\
WAL block size:                       8192\n\
Bytes per WAL segment:                16777216\n\
Maximum length of identifiers:        64\n\
Maximum columns in an index:          32\n\
Maximum size of a TOAST chunk:        1996\n\
Size of a large-object chunk:         2048\n\
Date/time type storage:               64-bit integers\n\
Float8 argument passing:              by value\n\
Data page checksum version:           1\n\
Default char data signedness:         signed\n\
Mock authentication nonce:            000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f\n",
    );
    if let Some(line) = marker_line {
        s.push_str(line);
        s.push('\n');
    }
    s
}

fn run(args: &[&str]) -> (String, String, i32) {
    run_with(args, None, &[])
}

fn run_with(args: &[&str], pgdata: Option<&str>, envs: &[(&str, &str)]) -> (String, String, i32) {
    let mut cmd = Command::new(bin());
    cmd.args(args)
        .env_remove("PGDATA")
        .env("TZ", "UTC")
        .env("LC_ALL", "C");
    if let Some(d) = pgdata {
        cmd.env("PGDATA", d);
    }
    for (k, v) in envs {
        cmd.env(k, v);
    }
    let out = cmd.output().expect("run pg_controldata");
    (
        String::from_utf8_lossy(&out.stdout).into_owned(),
        String::from_utf8_lossy(&out.stderr).into_owned(),
        out.status.code().expect("exit code"),
    )
}

#[test]
fn valid_fixture_matches_pg18_output() {
    let dir = TempDir::new("valid");
    write_valid_fixture(&dir);
    let (stdout, stderr, code) = run(&[dir.path_str()]);
    assert_eq!(code, 0, "{stderr}");
    assert_eq!(stderr, "");
    assert_eq!(stdout, expected_output(None));
}

#[test]
fn datadir_option_and_pgdata_forms_equivalent() {
    let dir = TempDir::new("forms");
    write_valid_fixture(&dir);
    let expected = expected_output(None);
    let path = dir.path_str();
    for args in [
        vec![path],
        vec!["-D", path],
        vec![&format!("-D{path}")],
        vec!["--pgdata", path],
        vec![&format!("--pgdata={path}")],
        vec!["--", path],
    ] {
        let args_ref: Vec<&str> = args.iter().map(|s| s.as_ref()).collect();
        let (stdout, stderr, code) = run(&args_ref);
        assert_eq!(code, 0, "{args:?}: {stderr}");
        assert_eq!(stderr, "", "{args:?}");
        assert_eq!(stdout, expected, "{args:?}");
    }
    let (stdout, stderr, code) = run_with(&[], Some(path), &[]);
    assert_eq!(code, 0, "{stderr}");
    assert_eq!(stdout, expected);
    assert_eq!(stderr, "");
}

#[test]
fn help_and_version_follow_c_early_options() {
    let help_expected = r#"pg_controldata displays control information of a PostgreSQL database cluster.

Usage:
  pg_controldata [OPTION] [DATADIR]

Options:
 [-D, --pgdata=]DATADIR  data directory
  -V, --version          output version information, then exit
  -?, --help             show this help, then exit

If no data directory (DATADIR) is specified, the environment variable PGDATA
is used.

Report bugs to <pgsql-bugs@lists.postgresql.org>.
PostgreSQL home page: <https://www.postgresql.org/>
"#;
    for flag in ["--help", "-?"] {
        let (stdout, stderr, code) = run(&[flag, "ignored"]);
        assert_eq!(code, 0);
        assert_eq!(stderr, "");
        assert_eq!(stdout, help_expected);
    }
    for flag in ["--version", "-V"] {
        let (stdout, stderr, code) = run(&[flag, "ignored"]);
        assert_eq!(code, 0);
        assert_eq!(stderr, "");
        assert_eq!(stdout, "pg_controldata (PostgreSQL) 18.6 (pgrust)\n");
    }
}

#[test]
fn missing_and_extra_arguments_fail_like_c() {
    let (stdout, stderr, code) = run_with(&[], None, &[]);
    assert_eq!(code, 1);
    assert_eq!(stdout, "");
    assert_eq!(
        stderr,
        "pg_controldata: error: no data directory specified\n\
         pg_controldata: hint: Try \"pg_controldata --help\" for more information.\n"
    );

    let (_, stderr, code) = run(&["/a", "/b"]);
    assert_eq!(code, 1);
    assert_eq!(
        stderr,
        "pg_controldata: error: too many command-line arguments (first is \"/b\")\n\
         pg_controldata: hint: Try \"pg_controldata --help\" for more information.\n"
    );

    let (_, stderr, code) = run(&["-D", "/a", "/b"]);
    assert_eq!(code, 1);
    assert_eq!(
        stderr,
        "pg_controldata: error: too many command-line arguments (first is \"/b\")\n\
         pg_controldata: hint: Try \"pg_controldata --help\" for more information.\n"
    );
}

#[test]
fn bad_options_fail_with_hint() {
    for args in [vec!["-x"], vec!["--bogus"], vec!["foo", "--bogus"]] {
        let (stdout, stderr, code) = run(&args);
        assert_eq!(code, 1, "{args:?}");
        assert_eq!(stdout, "", "{args:?}");
        assert!(stderr.ends_with(
            "pg_controldata: hint: Try \"pg_controldata --help\" for more information.\n"
        ));
        assert!(
            stderr.contains("invalid option -- 'x'")
                || stderr.contains("unrecognized option '--bogus'"),
            "{args:?}: {stderr}"
        );
    }
    let (_, stderr, code) = run(&["-D"]);
    assert_eq!(code, 1);
    assert!(stderr.starts_with("pg_controldata: option requires an argument -- 'D'\n"));
    let (_, stderr, code) = run(&["--pgdata"]);
    assert_eq!(code, 1);
    assert!(stderr.starts_with("pg_controldata: option '--pgdata' requires an argument\n"));
}

#[test]
fn nonexistent_datadir_is_open_error() {
    let (stdout, stderr, code) = run(&["/nonexistent/w103"]);
    assert_eq!(code, 1);
    assert_eq!(stdout, "");
    assert_eq!(
        stderr,
        "pg_controldata: error: could not open file \"/nonexistent/w103/global/pg_control\" \
         for reading: No such file or directory\n"
    );
}

#[test]
fn truncated_control_file_is_read_error() {
    let dir = TempDir::new("trunc");
    std::fs::write(dir.path().join("global/pg_control"), [0u8; 100]).unwrap();
    let path = format!("{}/global/pg_control", dir.path_str());
    let (stdout, stderr, code) = run(&[dir.path_str()]);
    assert_eq!(code, 1);
    assert_eq!(stdout, "");
    assert_eq!(
        stderr,
        format!("pg_controldata: error: could not read file \"{path}\": read 100 of 296\n")
    );
}

#[test]
fn corrupted_crc_warns_but_still_prints() {
    let dir = TempDir::new("crc");
    let cf = sample_control_file();
    let mut image = control_file_image(&cf);
    image[0] ^= 0xFF;
    write_control_file(&dir, &image);
    let (stdout, stderr, code) = run(&[dir.path_str()]);
    assert_eq!(code, 0);
    assert_eq!(
        stderr,
        "pg_controldata: warning: calculated CRC checksum does not match value stored in control file\n\
         pg_controldata: detail: Either the control file is corrupt, or it has a different layout than this program is expecting.  The results below are untrustworthy.\n"
    );
    assert!(stdout.starts_with("pg_control version number:            1800\n"));
    assert!(stdout.contains("Database system identifier:           "));
    assert!(stdout.contains("Latest checkpoint's REDO WAL file:    000000070000000100000000\n"));
}

#[test]
fn zeroed_control_file_matches_pg18_warnings() {
    let dir = TempDir::new("zeroed");
    std::fs::write(
        dir.path().join("global/pg_control"),
        vec![0u8; PG_CONTROL_FILE_SIZE],
    )
    .unwrap();
    let (stdout, stderr, code) = run(&[dir.path_str()]);
    assert_eq!(code, 0);
    assert_eq!(
        stderr,
        "pg_controldata: warning: calculated CRC checksum does not match value stored in control file\n\
         pg_controldata: detail: Either the control file is corrupt, or it has a different layout than this program is expecting.  The results below are untrustworthy.\n\
         pg_controldata: warning: invalid WAL segment size in control file (0 bytes)\n\
         pg_controldata: detail: The WAL segment size must be a power of two between 1 MB and 1 GB.\n\
         pg_controldata: detail: The file is corrupt and the results below are untrustworthy.\n"
    );
    assert!(stdout.contains("pg_control version number:            0\n"));
    assert!(stdout.contains("Database cluster state:               starting up\n"));
    assert!(stdout.contains("Latest checkpoint's REDO WAL file:    ???\n"));
    assert!(stdout.contains("Mock authentication nonce:            "));
}

#[test]
fn invalid_wal_segment_size_warns_singular_and_plural() {
    let dir = TempDir::new("badseg");
    let mut cf = sample_control_file();
    cf.xlog_seg_size = 1_000_000;
    let image = control_file_image(&cf);
    write_control_file(&dir, &image);
    let (stdout, stderr, code) = run(&[dir.path_str()]);
    assert_eq!(code, 0);
    assert_eq!(
        stderr,
        "pg_controldata: warning: invalid WAL segment size in control file (1000000 bytes)\n\
         pg_controldata: detail: The WAL segment size must be a power of two between 1 MB and 1 GB.\n\
         pg_controldata: detail: The file is corrupt and the results below are untrustworthy.\n"
    );
    assert!(stdout.contains("Bytes per WAL segment:                1000000\n"));

    cf.xlog_seg_size = 1;
    let image = control_file_image(&cf);
    write_control_file(&dir, &image);
    let (_, stderr, code) = run(&[dir.path_str()]);
    assert_eq!(code, 0);
    assert!(stderr.starts_with(
        "pg_controldata: warning: invalid WAL segment size in control file (1 byte)\n"
    ));
}

#[test]
fn valid_pgrust_format_marker_is_reported() {
    let dir = TempDir::new("marker-valid");
    write_valid_fixture(&dir);
    write_marker(&dir, CANONICAL_MARKER);
    let (stdout, stderr, code) = run(&[dir.path_str()]);
    assert_eq!(code, 0, "{stderr}");
    assert_eq!(stderr, "");
    assert_eq!(
        stdout,
        expected_output(Some(
            "PGRUST_FORMAT marker:                 valid (marker_version=1 pgrust_format_version=1 pg_compat_version=18.6 pg_control_version=1800 catalog_version_no=202506291 xlog_page_magic=0xD118 pgrc_format_version=1)"
        ))
    );
}

#[test]
fn invalid_pgrust_format_marker_warns_and_reports_invalid() {
    let dir = TempDir::new("marker-invalid");
    write_valid_fixture(&dir);
    let marker = CANONICAL_MARKER.replace("pgrust_format_version=1", "pgrust_format_version=2");
    write_marker(&dir, &marker);
    let (stdout, stderr, code) = run(&[dir.path_str()]);
    assert_eq!(code, 0);
    let marker_path = dir.path().join("PGRUST_FORMAT");
    assert_eq!(
        stderr,
        format!(
            "pg_controldata: warning: invalid PGRUST_FORMAT marker ({}): \
             data directory uses newer pgrust_format_version 2 (this server supports 1)\n",
            marker_path.display()
        )
    );
    assert!(stdout.ends_with(
        "PGRUST_FORMAT marker:                 invalid (data directory uses newer pgrust_format_version 2 (this server supports 1))\n"
    ));
    /* The standard control-file output is still present before the marker line. */
    assert!(stdout.starts_with("pg_control version number:            1800\n"));
    assert_eq!(
        stdout.lines().count(),
        expected_output(None).lines().count() + 1
    );
}

#[test]
fn malformed_and_missing_marker_behavior() {
    let dir = TempDir::new("marker-malformed");
    write_valid_fixture(&dir);
    write_marker(&dir, "not a marker\n");
    let (stdout, stderr, code) = run(&[dir.path_str()]);
    assert_eq!(code, 0);
    assert!(stderr.contains("invalid PGRUST_FORMAT marker"));
    assert!(stderr.contains("malformed marker line 1"));
    assert!(stdout.contains("PGRUST_FORMAT marker:                 invalid (malformed marker line 1 (expected key=value))\n"));

    /* Missing marker: legacy baseline, exact PG-compatible output, no warning. */
    std::fs::remove_file(dir.path().join("PGRUST_FORMAT")).unwrap();
    let (stdout, stderr, code) = run(&[dir.path_str()]);
    assert_eq!(code, 0);
    assert_eq!(stderr, "");
    assert_eq!(stdout, expected_output(None));
}

#[test]
fn read_only_does_not_touch_datadir() {
    let dir = TempDir::new("readonly");
    write_valid_fixture(&dir);
    let marker_path = dir.path().join("PGRUST_FORMAT");
    let before = std::fs::metadata(dir.path().join("global/pg_control"))
        .unwrap()
        .modified()
        .unwrap();
    let (_, stderr, code) = run(&[dir.path_str()]);
    assert_eq!(code, 0, "{stderr}");
    assert!(
        !marker_path.exists(),
        "pg_controldata must not create marker"
    );
    let after = std::fs::metadata(dir.path().join("global/pg_control"))
        .unwrap()
        .modified()
        .unwrap();
    assert_eq!(before, after);
}
