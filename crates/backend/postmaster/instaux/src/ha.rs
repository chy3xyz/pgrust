//! Built-in HA leader-lease reader, monitor state machine, and fencing policy.
//!
//! The external supervisor atomically writes a `pgrust-ha-lease-v1` key=value
//! file. The aux loop polls it every tick (<=100ms) and publishes a compact
//! lease view for the data-plane write gate in `init_small::instaux`. The
//! pure `Tracker` is unit-tested with explicit clocks and file contents.

use std::ffi::CString;

use init_small::instaux::HaBlock;
use pgsync::Mutex;

const SCHEMA: &str = "pgrust-ha-lease-v1";
const MAX_FILE_BYTES: usize = 64 * 1024;
const MAX_LEADER: usize = 128;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Role {
    Primary,
    Standby,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct Lease {
    pub term: u64,
    pub epoch: u64,
    pub role: Role,
    pub leader: String,
    pub renew_seq: u64,
    pub lease_ttl_ms: u64,
    pub lease_remaining_ms: u64,
    pub updated_unix_ms: i64,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) enum ReadError {
    Missing,
    Io(String),
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) enum Problem {
    Missing,
    Invalid(String),
    Expired,
    WithinMargin,
    TermStale { term: u64, stored: u64 },
}

impl Problem {
    pub(crate) fn describe(&self) -> String {
        match self {
            Problem::Missing => "file is missing".to_string(),
            Problem::Invalid(m) => format!("is invalid: {m}"),
            Problem::Expired => "expired".to_string(),
            Problem::WithinMargin => "remaining time is within the safety margin".to_string(),
            Problem::TermStale { term, stored } => {
                format!("term {term} is older than current term {stored}")
            }
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) enum Status {
    Valid { term: u64, epoch: u64, role: Role },
    Invalid(Problem),
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct LeaseStatus {
    pub valid: bool,
    pub block: &'static str,
    pub role: &'static str,
    pub term: u64,
    pub epoch: u64,
    pub remaining_ms: i64,
    pub wall_remaining_ms: i64,
}

fn parse_u64(field: &str, value: &str) -> Result<u64, String> {
    if value.is_empty() || !value.bytes().all(|b| b.is_ascii_digit()) {
        return Err(format!("{field} must be an unsigned integer"));
    }
    value
        .parse::<u64>()
        .map_err(|_| format!("{field} is out of range"))
}

fn parse_i64(field: &str, value: &str) -> Result<i64, String> {
    let digits = value.strip_prefix('-').unwrap_or(value);
    if digits.is_empty() || !digits.bytes().all(|b| b.is_ascii_digit()) {
        return Err(format!("{field} must be a signed integer"));
    }
    value
        .parse::<i64>()
        .map_err(|_| format!("{field} is out of range"))
}

fn leader_ok(leader: &str) -> bool {
    !leader.is_empty()
        && leader.len() <= MAX_LEADER
        && leader
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-'))
}

/// Strict, fail-closed parser for the supervisor-written lease schema.
pub(crate) fn parse_lease(bytes: &[u8]) -> Result<Lease, String> {
    if bytes.len() > MAX_FILE_BYTES {
        return Err("lease file is too large".into());
    }
    let text =
        std::str::from_utf8(bytes).map_err(|_| "lease file is not valid UTF-8".to_string())?;
    let mut body = text;
    if let Some(stripped) = body.strip_suffix('\n') {
        body = stripped;
    }
    if body.is_empty() {
        return Err("lease file is empty".into());
    }
    let mut fields: Vec<(&str, &str)> = Vec::new();
    for line in body.split('\n') {
        if line.is_empty() {
            return Err("lease file contains an empty line".into());
        }
        let Some((key, value)) = line.split_once('=') else {
            return Err(format!(
                "malformed lease line (expected key=value): {line:?}"
            ));
        };
        if key.is_empty() || value.is_empty() {
            return Err("lease line has an empty key or value".into());
        }
        if key.trim() != key || value.trim() != value {
            return Err(format!("lease field \"{key}\" has surrounding whitespace"));
        }
        if !matches!(
            key,
            "schema"
                | "term"
                | "epoch"
                | "role"
                | "leader"
                | "renew_seq"
                | "lease_ttl_ms"
                | "lease_remaining_ms"
                | "updated_unix_ms"
        ) {
            return Err(format!("unknown lease field \"{key}\""));
        }
        if fields.iter().any(|(seen, _)| *seen == key) {
            return Err(format!("duplicate lease field \"{key}\""));
        }
        fields.push((key, value));
    }
    let get = |wanted: &str| -> Result<&str, String> {
        fields
            .iter()
            .find(|(key, _)| *key == wanted)
            .map(|(_, value)| *value)
            .ok_or_else(|| format!("missing lease field \"{wanted}\""))
    };
    if get("schema")? != SCHEMA {
        return Err(format!("schema must be \"{SCHEMA}\""));
    }
    let term = parse_u64("term", get("term")?)?;
    if term == 0 {
        return Err("term must be >= 1".into());
    }
    let epoch = parse_u64("epoch", get("epoch")?)?;
    if epoch == 0 {
        return Err("epoch must be >= 1".into());
    }
    let role = match get("role")? {
        "primary" => Role::Primary,
        "standby" => Role::Standby,
        other => return Err(format!("role must be primary or standby, not \"{other}\"")),
    };
    let leader = get("leader")?;
    if !leader_ok(leader) {
        return Err("leader must match [A-Za-z0-9._-]{1,128}".into());
    }
    let renew_seq = parse_u64("renew_seq", get("renew_seq")?)?;
    let lease_ttl_ms = parse_u64("lease_ttl_ms", get("lease_ttl_ms")?)?;
    if lease_ttl_ms == 0 {
        return Err("lease_ttl_ms must be > 0".into());
    }
    if lease_ttl_ms > 3_600_000 {
        return Err("lease_ttl_ms must be <= 3600000".into());
    }
    let lease_remaining_ms = parse_u64("lease_remaining_ms", get("lease_remaining_ms")?)?;
    if lease_remaining_ms > lease_ttl_ms {
        return Err("lease_remaining_ms must be <= lease_ttl_ms".into());
    }
    let updated_unix_ms = parse_i64("updated_unix_ms", get("updated_unix_ms")?)?;
    if updated_unix_ms < 0 {
        return Err("updated_unix_ms must be >= 0".into());
    }
    Ok(Lease {
        term,
        epoch,
        role,
        leader: leader.to_string(),
        renew_seq,
        lease_ttl_ms,
        lease_remaining_ms,
        updated_unix_ms,
    })
}

/// Read the lease file fail-closed: refuse symlinks, non-regular files, and any
/// group/other permission bits (the supervisor writes atomically with mode 0600).
pub(crate) fn read_lease_file(path: &str) -> Result<Vec<u8>, ReadError> {
    let c = CString::new(path).map_err(|_| ReadError::Io("path contains a NUL byte".into()))?;
    let flags = libc::O_RDONLY | libc::O_CLOEXEC | libc::O_NOFOLLOW;
    let fd = vfs::open(&c, flags, 0);
    if fd < 0 {
        let errno = vfs::get_errno();
        if errno == libc::ENOENT {
            return Err(ReadError::Missing);
        }
        return Err(ReadError::Io(format!("open failed with errno {errno}")));
    }
    let mut info = vfs::FileInfo::zeroed();
    if vfs::fstat(fd, &mut info) != 0 {
        let errno = vfs::get_errno();
        vfs::close(fd);
        return Err(ReadError::Io(format!("fstat failed with errno {errno}")));
    }
    if !info.is_file() {
        vfs::close(fd);
        return Err(ReadError::Io("not a regular file".into()));
    }
    if info.mode & 0o077 != 0 {
        vfs::close(fd);
        return Err(ReadError::Io(format!(
            "file permissions {:04o} are not owner-only (expected 0600)",
            info.mode & 0o777
        )));
    }
    if info.size <= 0 || info.size as usize > MAX_FILE_BYTES {
        vfs::close(fd);
        return Err(ReadError::Io(format!(
            "invalid lease file size {}",
            info.size
        )));
    }
    let mut out = Vec::new();
    if out.try_reserve_exact(info.size as usize).is_err() {
        vfs::close(fd);
        return Err(ReadError::Io("could not allocate lease buffer".into()));
    }
    let mut off: i64 = 0;
    let mut chunk = [0u8; 8192];
    while off < info.size {
        let want = ((info.size - off) as usize).min(chunk.len());
        let n = vfs::pread(fd, &mut chunk[..want], off);
        if n <= 0 {
            vfs::close(fd);
            return Err(ReadError::Io("read failed".into()));
        }
        out.extend_from_slice(&chunk[..n as usize]);
        off += n as i64;
    }
    vfs::close(fd);
    Ok(out)
}

#[derive(Clone, Debug)]
enum Base {
    Valid,
    Problem(Problem),
}

/// Pure lease tracker: explicit monotonic clock and file bytes make expiry and
/// renewals deterministic in tests without sleeping.
#[derive(Clone, Debug)]
pub(crate) struct Tracker {
    margin_ms: i64,
    term: u64,
    epoch: u64,
    deadline_ms: i64,
    wall_deadline_ms: i64,
    last_content: Option<Lease>,
    base: Base,
}

impl Tracker {
    pub(crate) const fn new(margin_ms: i64) -> Self {
        Tracker {
            margin_ms,
            term: 0,
            epoch: 0,
            deadline_ms: 0,
            wall_deadline_ms: 0,
            last_content: None,
            base: Base::Problem(Problem::Missing),
        }
    }

    pub(crate) fn tracked_term(&self) -> Option<u64> {
        (self.term >= 1).then_some(self.term)
    }

    #[cfg(test)]
    pub(crate) fn tracked_epoch(&self) -> u64 {
        self.epoch
    }

    pub(crate) fn deadline_ms(&self) -> i64 {
        self.deadline_ms
    }

    pub(crate) fn wall_deadline_ms(&self) -> i64 {
        self.wall_deadline_ms
    }

    fn status_at(&self, now: i64, now_wall_ms: i64) -> Status {
        match &self.base {
            Base::Problem(p) => Status::Invalid(p.clone()),
            Base::Valid => {
                if self.deadline_ms <= 0
                    || now >= self.deadline_ms
                    || (self.wall_deadline_ms > 0 && now_wall_ms >= self.wall_deadline_ms)
                {
                    Status::Invalid(Problem::Expired)
                } else if self.term == 0 || self.last_content.is_none() {
                    Status::Invalid(Problem::Missing)
                } else if let Some(lease) = &self.last_content {
                    Status::Valid {
                        term: self.term,
                        epoch: self.epoch,
                        role: lease.role,
                    }
                } else {
                    Status::Invalid(Problem::Missing)
                }
            }
        }
    }

    pub(crate) fn poll(
        &mut self,
        now: i64,
        now_wall_ms: i64,
        read: Result<Vec<u8>, ReadError>,
    ) -> Status {
        let lease = match read {
            Ok(bytes) => match parse_lease(&bytes) {
                Ok(lease) => lease,
                Err(msg) => {
                    self.base = Base::Problem(Problem::Invalid(msg));
                    return self.status_at(now, now_wall_ms);
                }
            },
            Err(ReadError::Missing) => {
                self.base = Base::Problem(Problem::Missing);
                return self.status_at(now, now_wall_ms);
            }
            Err(ReadError::Io(msg)) => {
                self.base = Base::Problem(Problem::Invalid(msg));
                return self.status_at(now, now_wall_ms);
            }
        };
        let changed = self.last_content.as_ref() != Some(&lease);
        if changed {
            self.last_content = Some(lease.clone());
            if lease.term < self.term {
                self.base = Base::Problem(Problem::TermStale {
                    term: lease.term,
                    stored: self.term,
                });
                return self.status_at(now, now_wall_ms);
            }
            if lease.lease_remaining_ms <= self.margin_ms.max(0) as u64 {
                self.base = Base::Problem(Problem::WithinMargin);
                return self.status_at(now, now_wall_ms);
            }
            // Adopt the parsed term/epoch for diagnostics before the wall-clock
            // rejection so a stale primary lease reports its real term/epoch
            // in the fence reason/status; standby remaining=0 stays rejected
            // above without adopting a term.
            self.term = lease.term;
            self.epoch = lease.epoch;
            // Cross-restart / suspend freshness: `updated_unix_ms` is written by
            // the supervisor on this same host. Monotonic deadlines alone cannot
            // tell a freshly restarted process that an old lease file is stale,
            // so reject future timestamps and subtract wall-clock age from the
            // remaining lease before deriving the local monotonic deadline.
            if lease.updated_unix_ms > now_wall_ms.saturating_add(1_000) {
                self.base = Base::Problem(Problem::Invalid(
                    "updated_unix_ms is in the future".to_string(),
                ));
                return self.status_at(now, now_wall_ms);
            }
            let age_ms = now_wall_ms.saturating_sub(lease.updated_unix_ms).max(0);
            if age_ms >= lease.lease_remaining_ms as i64 {
                self.base = Base::Problem(Problem::Expired);
                return self.status_at(now, now_wall_ms);
            }
            let wall_remaining = (lease.lease_remaining_ms as i64).saturating_sub(age_ms);
            if wall_remaining <= self.margin_ms.max(0) {
                self.base = Base::Problem(Problem::WithinMargin);
                return self.status_at(now, now_wall_ms);
            }
            let usable = wall_remaining.saturating_sub(self.margin_ms.max(0));
            self.deadline_ms = now.saturating_add(usable);
            self.wall_deadline_ms = lease
                .updated_unix_ms
                .saturating_add(lease.lease_remaining_ms as i64)
                .saturating_sub(self.margin_ms.max(0));
            self.base = Base::Valid;
        } else {
            if lease.term < self.term {
                self.base = Base::Problem(Problem::TermStale {
                    term: lease.term,
                    stored: self.term,
                });
                return self.status_at(now, now_wall_ms);
            }
            if lease.lease_remaining_ms <= self.margin_ms.max(0) as u64 {
                self.base = Base::Problem(Problem::WithinMargin);
                return self.status_at(now, now_wall_ms);
            }
            if matches!(
                self.base,
                Base::Problem(Problem::Missing | Problem::Invalid(_))
            ) {
                // The exact last-seen content returned after a transient missing/invalid read:
                // it is not a renewal, so the existing deadline is not extended.
                self.base = Base::Valid;
            }
            // Wall clock expiry also catches a stopped/frozen monotonic clock
            // (e.g. VM suspend) without renewing the deadline.
            if matches!(self.base, Base::Valid)
                && self.wall_deadline_ms > 0
                && now_wall_ms >= self.wall_deadline_ms
            {
                self.base = Base::Problem(Problem::Expired);
            }
        }
        self.status_at(now, now_wall_ms)
    }

    pub(crate) fn current_status_at(&self, now: i64, now_wall_ms: i64) -> Status {
        self.status_at(now, now_wall_ms)
    }

    #[cfg(test)]
    pub(crate) fn current_status(&self, now: i64) -> Status {
        self.status_at(now, crate::shared::wall_ms())
    }
}

fn status_block(status: &Status) -> HaBlock {
    match status {
        Status::Valid {
            role: Role::Primary,
            ..
        } => HaBlock::None,
        Status::Valid {
            role: Role::Standby,
            ..
        } => HaBlock::LeaseRoleStandby,
        Status::Invalid(Problem::Missing) => HaBlock::LeaseMissing,
        Status::Invalid(Problem::Invalid(_)) => HaBlock::LeaseInvalid,
        Status::Invalid(Problem::Expired) => HaBlock::LeaseExpired,
        Status::Invalid(Problem::TermStale { .. }) => HaBlock::LeaseTermStale,
        Status::Invalid(Problem::WithinMargin) => HaBlock::LeaseWithinMargin,
    }
}

/// Whether the aux monitor should fence the local (primary) instance.
pub(crate) fn fence_reason(
    status: &Status,
    local_primary: bool,
    term: u64,
    epoch: u64,
) -> Option<String> {
    if !local_primary {
        return None;
    }
    match status {
        Status::Valid {
            role: Role::Primary,
            ..
        } => None,
        Status::Valid {
            role: Role::Standby,
            ..
        } => Some(format!(
            "HA lease role is standby while local instance is primary (term={term} epoch={epoch})"
        )),
        Status::Invalid(problem) => Some(format!(
            "HA lease {} (term={term} epoch={epoch})",
            problem.describe()
        )),
    }
}

struct Runtime {
    configured: bool,
    path: String,
    margin_ms: i64,
    tracker: Tracker,
}

impl Runtime {
    const fn new() -> Self {
        Runtime {
            configured: false,
            path: String::new(),
            margin_ms: 0,
            tracker: Tracker::new(0),
        }
    }
}

static MONITOR: Mutex<Runtime> = Mutex::new(Runtime::new());

fn publish(rt: &Runtime, status: &Status) {
    let block = status_block(status);
    let (valid, deadline, wall_deadline, primary_role, term, epoch) = match status {
        Status::Valid { term, epoch, role } => (
            true,
            rt.tracker.deadline_ms(),
            rt.tracker.wall_deadline_ms(),
            *role == Role::Primary,
            *term,
            *epoch,
        ),
        Status::Invalid(_) => (
            false,
            0,
            0,
            false,
            rt.tracker.term,
            rt.tracker.epoch,
        ),
    };
    init_small::instaux::publish_ha_lease(
        valid,
        deadline,
        wall_deadline,
        primary_role,
        term,
        epoch,
        block,
    );
}

pub(crate) fn init_from_gucs(path: &str, margin_ms: i64) -> Result<(), String> {
    if path.is_empty() || !path.starts_with('/') || path.contains('\0') {
        return Err(format!(
            "pgrust.ha_lease_file must be an absolute path, got \"{path}\""
        ));
    }
    let mut rt = pgsync::lock(&MONITOR);
    rt.configured = true;
    rt.path = path.to_string();
    rt.margin_ms = margin_ms;
    rt.tracker = Tracker::new(margin_ms);
    init_small::instaux::set_ha_configured(true);
    let now = crate::shared::now_ms();
    let read = read_lease_file(&rt.path);
    let status = rt.tracker.poll(now, crate::shared::wall_ms(), read);
    publish(&rt, &status);
    Ok(())
}

pub(crate) fn configured() -> bool {
    pgsync::lock(&MONITOR).configured
}

pub(crate) fn reported_term() -> Option<u64> {
    let rt = pgsync::lock(&MONITOR);
    if rt.configured {
        rt.tracker.tracked_term()
    } else {
        None
    }
}

/// Read-only diagnostic snapshot for `/v1/status` ext + `/metrics`; None when
/// HA is not configured. `remaining_ms` is the smaller of the local monotonic
/// and wall deadlines (until this node fences itself), clamped at 0.
pub(crate) fn status_snapshot() -> Option<LeaseStatus> {
    let rt = pgsync::lock(&MONITOR);
    if !rt.configured {
        return None;
    }
    let now = crate::shared::now_ms();
    let now_wall = crate::shared::wall_ms();
    let status = rt.tracker.current_status_at(now, now_wall);
    let block = status_block(&status).label();
    let (valid, role, remaining_ms, wall_remaining_ms) = match &status {
        Status::Valid { role, .. } => {
            let mono_left = rt.tracker.deadline_ms().saturating_sub(now).max(0);
            let wall_left = rt
                .tracker
                .wall_deadline_ms()
                .saturating_sub(now_wall)
                .max(0);
            let remaining = mono_left.min(wall_left);
            (
                true,
                match role {
                    Role::Primary => "primary",
                    Role::Standby => "standby",
                },
                remaining,
                wall_left,
            )
        }
        Status::Invalid(_) => (false, "none", 0, 0),
    };
    Some(LeaseStatus {
        valid,
        block,
        role,
        term: rt.tracker.term,
        epoch: rt.tracker.epoch,
        remaining_ms,
        wall_remaining_ms,
    })
}

/// Poll once for the aux loop. Returns a fence reason when a local primary has
/// an invalid/expired/stale/standby lease.
pub(crate) fn tick(now: i64, local_primary: bool) -> Option<String> {
    let mut rt = pgsync::lock(&MONITOR);
    if !rt.configured {
        return None;
    }
    let read = read_lease_file(&rt.path);
    let status = rt.tracker.poll(now, crate::shared::wall_ms(), read);
    publish(&rt, &status);
    let term = rt.tracker.term;
    let epoch = rt.tracker.epoch;
    fence_reason(&status, local_primary, term, epoch)
}

/// Refresh the lease file for an admission decision and validate promotion.
pub(crate) fn promote_check(expected_term: Option<u64>) -> Result<(), String> {
    let mut rt = pgsync::lock(&MONITOR);
    if !rt.configured {
        return Ok(());
    }
    let now = crate::shared::now_ms();
    let read = read_lease_file(&rt.path);
    let status = rt.tracker.poll(now, crate::shared::wall_ms(), read);
    publish(&rt, &status);
    let term = rt.tracker.term;
    let epoch = rt.tracker.epoch;
    match status {
        Status::Valid {
            term: lease_term,
            role: Role::Primary,
            ..
        } => {
            if let Some(expected) = expected_term {
                if lease_term != expected {
                    return Err(format!(
                        "HA lease term {lease_term} does not match expected_term {expected}"
                    ));
                }
            }
            Ok(())
        }
        Status::Valid {
            term: lease_term,
            role: Role::Standby,
            ..
        } => Err(format!(
            "HA lease role is standby, not primary (term {lease_term} epoch {epoch})"
        )),
        Status::Invalid(problem) => Err(format!(
            "HA lease {} (term={term} epoch={epoch})",
            problem.describe()
        )),
    }
}

/// Current status for tests/unit assertions without mutating the monitor.
#[cfg(test)]
pub(crate) fn current_status(now: i64) -> Option<Status> {
    let rt = pgsync::lock(&MONITOR);
    if rt.configured {
        Some(rt.tracker.current_status(now))
    } else {
        None
    }
}

#[cfg(test)]
pub(crate) fn reset_for_tests() {
    let mut rt = pgsync::lock(&MONITOR);
    rt.configured = false;
    rt.path.clear();
    rt.margin_ms = 0;
    rt.tracker = Tracker::new(0);
    init_small::instaux::set_ha_configured(false);
}
