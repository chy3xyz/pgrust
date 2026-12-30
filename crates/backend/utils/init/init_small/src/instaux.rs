//! The instance aux's auxiliary slot (one when enabled at start, else none) and the fence flag,
//! plus the small atomics the HA leader-lease monitor publishes for the data-plane write gate.

use std::sync::atomic::{AtomicBool, AtomicI32, AtomicI64, AtomicU64, AtomicU8, Ordering};

use types_error::{PgError, ERRCODE_CANNOT_CONNECT_NOW, ERROR};

static COUNT: AtomicI32 = AtomicI32::new(0);
static FENCED: AtomicBool = AtomicBool::new(false);

/// Why the HA data-plane gate refuses reads/writes on a primary.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u8)]
pub enum HaBlock {
    None = 0,
    Fenced = 1,
    LeaseMissing = 2,
    LeaseInvalid = 3,
    LeaseExpired = 4,
    LeaseTermStale = 5,
    LeaseRoleStandby = 6,
    LeaseWithinMargin = 7,
}

impl HaBlock {
    pub fn from_u8(v: u8) -> Self {
        match v {
            0 => HaBlock::None,
            1 => HaBlock::Fenced,
            2 => HaBlock::LeaseMissing,
            3 => HaBlock::LeaseInvalid,
            4 => HaBlock::LeaseExpired,
            5 => HaBlock::LeaseTermStale,
            6 => HaBlock::LeaseRoleStandby,
            7 => HaBlock::LeaseWithinMargin,
            _ => HaBlock::LeaseInvalid,
        }
    }

    pub fn label(self) -> &'static str {
        match self {
            HaBlock::None => "ok",
            HaBlock::Fenced => "fenced",
            HaBlock::LeaseMissing => "ha_lease_missing",
            HaBlock::LeaseInvalid => "ha_lease_invalid",
            HaBlock::LeaseExpired => "ha_lease_expired",
            HaBlock::LeaseTermStale => "ha_lease_term_stale",
            HaBlock::LeaseRoleStandby => "ha_lease_role_standby",
            HaBlock::LeaseWithinMargin => "ha_lease_within_margin",
        }
    }
}

static HA_CONFIGURED: AtomicBool = AtomicBool::new(false);
static HA_LOCAL_PRIMARY: AtomicBool = AtomicBool::new(false);
static HA_LEASE_VALID: AtomicBool = AtomicBool::new(false);
static HA_LEASE_PRIMARY_ROLE: AtomicBool = AtomicBool::new(false);
static HA_LEASE_BLOCK: AtomicU8 = AtomicU8::new(HaBlock::None as u8);
static HA_LEASE_DEADLINE_MS: AtomicI64 = AtomicI64::new(0);
static HA_LEASE_WALL_DEADLINE_MS: AtomicI64 = AtomicI64::new(0);
static HA_LEASE_TERM: AtomicU64 = AtomicU64::new(0);
static HA_LEASE_EPOCH: AtomicU64 = AtomicU64::new(0);

pub fn set_instance_aux_enabled(on: bool) {
    COUNT.store(on as i32, Ordering::Relaxed);
}

#[inline]
pub fn instance_aux_count() -> i32 {
    COUNT.load(Ordering::Relaxed)
}

pub fn set_fenced(on: bool) {
    FENCED.store(on, Ordering::Release);
}

#[inline]
pub fn fenced() -> bool {
    FENCED.load(Ordering::Acquire)
}

/// Whether HA leader-lease enforcement is configured (`pgrust.ha_lease_file` non-empty).
#[inline]
pub fn ha_configured() -> bool {
    HA_CONFIGURED.load(Ordering::Acquire)
}

/// Set at postmaster start when the lease GUC is non-empty. Turning it off clears the
/// published lease state so tests and non-HA paths are inert.
pub fn set_ha_configured(on: bool) {
    HA_CONFIGURED.store(on, Ordering::Release);
    if !on {
        HA_LOCAL_PRIMARY.store(false, Ordering::Release);
        HA_LEASE_VALID.store(false, Ordering::Release);
        HA_LEASE_PRIMARY_ROLE.store(false, Ordering::Release);
        HA_LEASE_BLOCK.store(HaBlock::None as u8, Ordering::Release);
        HA_LEASE_DEADLINE_MS.store(0, Ordering::Release);
        HA_LEASE_WALL_DEADLINE_MS.store(0, Ordering::Release);
        HA_LEASE_TERM.store(0, Ordering::Release);
        HA_LEASE_EPOCH.store(0, Ordering::Release);
    }
}

/// Whether the local server is a primary (PM_RUN) according to the postmaster state machine.
pub fn set_ha_local_primary(on: bool) {
    HA_LOCAL_PRIMARY.store(on, Ordering::Release);
}

#[inline]
pub fn ha_local_primary() -> bool {
    HA_LOCAL_PRIMARY.load(Ordering::Acquire)
}

/// Publish the lease monitor's current view for the data-plane gate.
pub fn publish_ha_lease(
    valid: bool,
    deadline_ms: i64,
    wall_deadline_ms: i64,
    primary_role: bool,
    term: u64,
    epoch: u64,
    block: HaBlock,
) {
    HA_LEASE_VALID.store(valid, Ordering::Release);
    HA_LEASE_PRIMARY_ROLE.store(primary_role, Ordering::Release);
    HA_LEASE_DEADLINE_MS.store(deadline_ms, Ordering::Release);
    HA_LEASE_WALL_DEADLINE_MS.store(wall_deadline_ms, Ordering::Release);
    HA_LEASE_TERM.store(term, Ordering::Release);
    HA_LEASE_EPOCH.store(epoch, Ordering::Release);
    HA_LEASE_BLOCK.store(block as u8, Ordering::Release);
}

pub fn ha_lease_term() -> u64 {
    HA_LEASE_TERM.load(Ordering::Acquire)
}

pub fn ha_lease_epoch() -> u64 {
    HA_LEASE_EPOCH.load(Ordering::Acquire)
}

fn ha_primary_block_at(now: i64, now_wall_ms: i64) -> HaBlock {
    if !ha_configured() {
        return HaBlock::None;
    }
    let block = HaBlock::from_u8(HA_LEASE_BLOCK.load(Ordering::Acquire));
    if block != HaBlock::None {
        return block;
    }
    if !HA_LEASE_VALID.load(Ordering::Acquire) {
        return HaBlock::LeaseInvalid;
    }
    if !HA_LEASE_PRIMARY_ROLE.load(Ordering::Acquire) {
        return HaBlock::LeaseRoleStandby;
    }
    let deadline = HA_LEASE_DEADLINE_MS.load(Ordering::Acquire);
    if deadline <= 0 || now >= deadline {
        return HaBlock::LeaseExpired;
    }
    let wall_deadline = HA_LEASE_WALL_DEADLINE_MS.load(Ordering::Acquire);
    if wall_deadline > 0 && now_wall_ms >= wall_deadline {
        return HaBlock::LeaseExpired;
    }
    HaBlock::None
}

fn current_wall_ms() -> i64 {
    pg_clock::wall_us().div_euclid(1_000)
}

/// The primary lease block evaluated against the current monotonic and wall
/// clocks. Used by connection admission in PM_RUN and by the
/// transaction/statement write gate so a frozen monotonic clock / VM suspend
/// cannot stretch a lease past its wall deadline between aux ticks.
pub fn ha_primary_lease_block() -> HaBlock {
    ha_primary_block_at(pg_clock::mono_ms(), current_wall_ms())
}

fn ha_block_message(block: HaBlock, term: u64) -> String {
    let suffix = if term > 0 {
        format!(" (term {term})")
    } else {
        String::new()
    };
    match block {
        HaBlock::None => String::new(),
        HaBlock::Fenced => format!("the database system is fenced{suffix}"),
        HaBlock::LeaseMissing => format!("the database system is fenced: HA lease file is missing{suffix}"),
        HaBlock::LeaseInvalid => format!("the database system is fenced: HA lease is invalid{suffix}"),
        HaBlock::LeaseExpired => format!("the database system is fenced: HA lease expired{suffix}"),
        HaBlock::LeaseTermStale => format!("the database system is fenced: HA lease term is superseded{suffix}"),
        HaBlock::LeaseRoleStandby => format!("the database system is fenced: HA lease role is standby while local instance is primary{suffix}"),
        HaBlock::LeaseWithinMargin => format!("the database system is fenced: HA lease remaining time is within the safety margin{suffix}"),
    }
}

fn ha_error(block: HaBlock) -> Box<PgError> {
    let term = HA_LEASE_TERM.load(Ordering::Acquire);
    Box::new(
        PgError::new(ERROR, ha_block_message(block, term))
            .with_sqlstate(ERRCODE_CANNOT_CONNECT_NOW),
    )
}

/// Data-plane write gate: when HA is configured, a globally fenced server or a local
/// primary whose lease is missing/invalid/expired/within-margin/wrong-role/superseded
/// returns a typed error; standbys and non-HA servers return `None`.
pub fn ha_write_gate_error() -> Option<Box<PgError>> {
    if !ha_configured() {
        return None;
    }
    if fenced() {
        return Some(ha_error(HaBlock::Fenced));
    }
    if !ha_local_primary() {
        return None;
    }
    let block = ha_primary_block_at(pg_clock::mono_ms(), current_wall_ms());
    if block == HaBlock::None {
        None
    } else {
        Some(ha_error(block))
    }
}

#[cfg(test)]
pub(crate) fn ha_test_reset() {
    set_fenced(false);
    set_ha_configured(false);
}
