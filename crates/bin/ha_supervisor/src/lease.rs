//! `pgrust-ha-lease-v1` lease state file contract: parsing, validation and
//! atomic mode-0600 publication (temp + fsync + rename + parent fsync).

use std::collections::BTreeMap;
use std::fs::{self, File, OpenOptions};
use std::io::Write;
use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

use crate::config::{validate_lease_state_path, Config};

pub const LEASE_SCHEMA: &str = "pgrust-ha-lease-v1";

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum LeaseRole {
    Primary,
    Standby,
}

impl LeaseRole {
    pub fn as_str(self) -> &'static str {
        match self {
            LeaseRole::Primary => "primary",
            LeaseRole::Standby => "standby",
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct LeaseState {
    pub term: u64,
    pub epoch: u64,
    pub role: LeaseRole,
    pub leader: String,
    pub renew_seq: u64,
    pub lease_ttl_ms: u64,
    pub lease_remaining_ms: u64,
    pub updated_unix_ms: i64,
}

pub fn validate_node_id(id: &str) -> Result<(), String> {
    if id.is_empty() || id.len() > 128 {
        return Err("node id must be 1..=128 bytes".into());
    }
    if id == "." || id == ".." {
        return Err("node id must not be . or ..".into());
    }
    if !id
        .chars()
        .all(|c| c.is_ascii_alphanumeric() || matches!(c, '.' | '_' | '-'))
    {
        return Err("node id may only contain [A-Za-z0-9._-]".into());
    }
    Ok(())
}

impl LeaseState {
    pub fn validate(&self) -> Result<(), String> {
        if self.term < 1 {
            return Err("lease state term must be >= 1".into());
        }
        if self.epoch < 1 {
            return Err("lease state epoch must be >= 1".into());
        }
        validate_node_id(&self.leader)?;
        if self.lease_ttl_ms == 0 {
            return Err("lease state lease_ttl_ms must be > 0".into());
        }
        if self.lease_remaining_ms > self.lease_ttl_ms {
            return Err("lease state lease_remaining_ms must be <= lease_ttl_ms".into());
        }
        match self.role {
            LeaseRole::Primary => {
                if self.lease_remaining_ms == 0 {
                    return Err("lease state primary role requires lease_remaining_ms > 0".into());
                }
            }
            LeaseRole::Standby => {
                if self.lease_remaining_ms != 0 {
                    return Err("lease state standby role requires lease_remaining_ms == 0".into());
                }
            }
        }
        Ok(())
    }

    pub fn render(&self) -> Result<String, String> {
        self.validate()?;
        Ok(format!(
            "schema={LEASE_SCHEMA}\nterm={}\nepoch={}\nrole={}\nleader={}\nrenew_seq={}\nlease_ttl_ms={}\nlease_remaining_ms={}\nupdated_unix_ms={}\n",
            self.term,
            self.epoch,
            self.role.as_str(),
            self.leader,
            self.renew_seq,
            self.lease_ttl_ms,
            self.lease_remaining_ms,
            self.updated_unix_ms
        ))
    }
}

pub fn parse_lease_state(text: &str) -> Result<LeaseState, String> {
    if text.len() > 16 * 1024 {
        return Err("lease state file too large".into());
    }
    let mut fields: BTreeMap<&str, &str> = BTreeMap::new();
    for line in text.lines() {
        if line.is_empty() {
            continue;
        }
        let Some((key, value)) = line.split_once('=') else {
            return Err("lease state line lacks '='".into());
        };
        if fields.insert(key, value).is_some() {
            return Err(format!("duplicate lease state field \"{key}\""));
        }
    }
    let expected = [
        "schema",
        "term",
        "epoch",
        "role",
        "leader",
        "renew_seq",
        "lease_ttl_ms",
        "lease_remaining_ms",
        "updated_unix_ms",
    ];
    for key in expected {
        if !fields.contains_key(key) {
            return Err(format!("missing lease state field \"{key}\""));
        }
    }
    if fields.len() != expected.len() {
        return Err("unknown field in lease state".into());
    }
    if fields.get("schema").copied() != Some(LEASE_SCHEMA) {
        return Err("lease state schema must be pgrust-ha-lease-v1".into());
    }
    let parse_u = |key: &str| -> Result<u64, String> {
        let raw = fields.get(key).copied().unwrap_or("");
        raw.parse::<u64>()
            .map_err(|_| format!("invalid lease state {key}"))
    };
    let term = parse_u("term")?;
    let epoch = parse_u("epoch")?;
    let renew_seq = parse_u("renew_seq")?;
    let lease_ttl_ms = parse_u("lease_ttl_ms")?;
    let lease_remaining_ms = parse_u("lease_remaining_ms")?;
    let updated_unix_ms = fields
        .get("updated_unix_ms")
        .copied()
        .unwrap_or("")
        .parse::<i64>()
        .map_err(|_| "invalid lease state updated_unix_ms".to_string())?;
    let role = match fields.get("role").copied().unwrap_or("") {
        "primary" => LeaseRole::Primary,
        "standby" => LeaseRole::Standby,
        _ => return Err("lease state role must be primary or standby".into()),
    };
    let leader = fields.get("leader").copied().unwrap_or("").to_string();
    let state = LeaseState {
        term,
        epoch,
        role,
        leader,
        renew_seq,
        lease_ttl_ms,
        lease_remaining_ms,
        updated_unix_ms,
    };
    state.validate()?;
    Ok(state)
}

pub fn now_unix_ms() -> i64 {
    match SystemTime::now().duration_since(UNIX_EPOCH) {
        Ok(d) => i64::try_from(d.as_millis()).unwrap_or(i64::MAX),
        Err(e) => -i64::try_from(e.duration().as_millis()).unwrap_or(i64::MAX),
    }
}

#[derive(Debug)]
pub struct LeaseStateWriter {
    path: PathBuf,
    ttl_ms: u64,
    renew_seq: u64,
}

impl LeaseStateWriter {
    pub fn new(path: &str, ttl_ms: u64) -> Result<Self, String> {
        validate_lease_state_path(path, false)?;
        let mut renew_seq = 0u64;
        if let Ok(text) = fs::read_to_string(path) {
            if let Ok(old) = parse_lease_state(&text) {
                renew_seq = old.renew_seq;
            }
        }
        Ok(LeaseStateWriter {
            path: PathBuf::from(path),
            ttl_ms,
            renew_seq,
        })
    }

    pub fn ttl_ms(&self) -> u64 {
        self.ttl_ms
    }

    pub fn current_renew_seq(&self) -> u64 {
        self.renew_seq
    }

    pub fn write(
        &mut self,
        role: LeaseRole,
        term: u64,
        epoch: u64,
        leader: &str,
        remaining_ms: u64,
    ) -> Result<LeaseState, String> {
        let remaining = match role {
            LeaseRole::Standby => 0,
            LeaseRole::Primary => remaining_ms.min(self.ttl_ms),
        };
        self.renew_seq = self.renew_seq.saturating_add(1);
        let state = LeaseState {
            term,
            epoch,
            role,
            leader: leader.to_string(),
            renew_seq: self.renew_seq,
            lease_ttl_ms: self.ttl_ms,
            lease_remaining_ms: remaining,
            updated_unix_ms: now_unix_ms(),
        };
        let rendered = state.render()?;
        write_atomic(&self.path, rendered.as_bytes(), state.renew_seq)?;
        Ok(state)
    }

    pub fn write_standby(
        &mut self,
        term: u64,
        epoch: u64,
        leader: &str,
    ) -> Result<LeaseState, String> {
        self.write(LeaseRole::Standby, term.max(1), epoch.max(1), leader, 0)
    }

    pub fn write_primary(
        &mut self,
        term: u64,
        epoch: u64,
        leader: &str,
        remaining_ms: u64,
    ) -> Result<LeaseState, String> {
        let remaining = remaining_ms.max(1);
        self.write(
            LeaseRole::Primary,
            term.max(1),
            epoch.max(1),
            leader,
            remaining,
        )
    }
}

fn validate_parent_and_target(path: &Path) -> Result<PathBuf, String> {
    let parent = path
        .parent()
        .ok_or_else(|| "lease state file has no parent directory".to_string())?;
    let parent_meta = fs::symlink_metadata(parent)
        .map_err(|e| format!("lease state parent \"{}\": {e}", parent.display()))?;
    if parent_meta.file_type().is_symlink() {
        return Err("lease state parent directory must not be a symlink".into());
    }
    if !parent_meta.file_type().is_dir() {
        return Err("lease state parent is not a directory".into());
    }
    match fs::symlink_metadata(path) {
        Ok(meta) => {
            if meta.file_type().is_symlink() {
                return Err("lease state file must not be a symlink".into());
            }
            if !meta.file_type().is_file() {
                return Err("lease state file must be a regular file".into());
            }
        }
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
        Err(e) => return Err(format!("lease state file: {e}")),
    }
    Ok(parent.to_path_buf())
}

fn write_atomic(path: &Path, data: &[u8], seq: u64) -> Result<(), String> {
    let parent = validate_parent_and_target(path)?;
    let file_name = path
        .file_name()
        .and_then(|s| s.to_str())
        .ok_or_else(|| "lease state file name is not valid UTF-8".to_string())?;
    let pid = std::process::id();
    let mut temp_path = None;
    let mut file = None;
    for attempt in 0u32..8 {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| d.subsec_nanos())
            .unwrap_or(0);
        let candidate = parent.join(format!(".{file_name}.tmp.{pid}.{seq}.{attempt}.{nanos}"));
        let mut opts = OpenOptions::new();
        opts.write(true)
            .create_new(true)
            .mode(0o600)
            .custom_flags(libc::O_NOFOLLOW | libc::O_CLOEXEC);
        match opts.open(&candidate) {
            Ok(f) => {
                temp_path = Some(candidate);
                file = Some(f);
                break;
            }
            Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => continue,
            Err(e) => return Err(format!("create lease state temp file: {e}")),
        }
    }
    let (Some(temp_path), Some(mut file)) = (temp_path, file) else {
        return Err("could not create a unique lease state temp file".into());
    };
    let write_res = (|| -> Result<(), String> {
        file.write_all(data)
            .map_err(|e| format!("write lease state: {e}"))?;
        file.sync_all()
            .map_err(|e| format!("fsync lease state: {e}"))?;
        file.set_permissions(fs::Permissions::from_mode(0o600))
            .map_err(|e| format!("chmod lease state: {e}"))?;
        drop(file);
        fs::rename(&temp_path, path).map_err(|e| format!("rename lease state: {e}"))?;
        let dir = File::open(&parent).map_err(|e| format!("open lease state parent: {e}"))?;
        dir.sync_all()
            .map_err(|e| format!("fsync lease state parent: {e}"))?;
        Ok(())
    })();
    if write_res.is_err() {
        let _ = fs::remove_file(&temp_path);
    }
    write_res?;
    let meta = fs::symlink_metadata(path).map_err(|e| format!("stat lease state: {e}"))?;
    if meta.file_type().is_symlink() || !meta.file_type().is_file() {
        return Err("lease state target is no longer a regular file".into());
    }
    let mode = meta.permissions().mode() & 0o777;
    if mode != 0o600 {
        return Err(format!("lease state mode is {:04o}, expected 0600", mode));
    }
    Ok(())
}

pub fn lease_state_from_config(cfg: &Config) -> Result<LeaseStateWriter, String> {
    LeaseStateWriter::new(&cfg.lease_state_file, cfg.ttl_ms())
}
