//! W223: read-only snapshot of the process-wide warm page pool, its allocator choice and the idle-tail switch/counters.
//! No allocation, no syscall, no pool mutation: atomic loads only. `write_memctx_pool` writes the bounded `pgrust: memctx`
//! block into a caller's `core::fmt::Write`, so tests and the SQL view read the exact same fields.

use crate::Tag;

/// One coherent-enough read-only snapshot (`stats()`'s counters are not sampled atomically with each other).
#[derive(Clone, Copy, Debug, Default)]
pub struct PoolAccounting {
    /// `Stats::default()` when the pool is off.
    pub stats: crate::Stats,
    /// This binary has the `global` (`PoolAlloc`) feature compiled in.
    pub global_build: bool,
    /// `PoolAlloc` serves the process (Hearth; false under the mimalloc hatch or without the feature).
    pub pool_allocates: bool,
    /// The pool's reservation is initialized and on.
    pub pool_on: bool,
    /// This process's per-architecture default when `PGRUST_ALLOCATOR` names no allocator.
    pub hearth_default: bool,
    /// `PGRUST_ALLOCATOR` as set.
    pub allocator_env: Option<&'static str>,
    /// `PGRUST_ALLOCATOR` when it names neither hearth/pagepool nor mimalloc.
    pub allocator_env_unknown: Option<&'static str>,
    /// Resident pool bytes net of metadata from the last present sweep (`None` until one published).
    pub resident_bytes: Option<usize>,
    /// The metadata bytes that sweep counted (`None` until one published).
    pub resident_meta_bytes: Option<usize>,
    /// Age in ms of the last present sweep.
    pub resident_age_ms: Option<u64>,
    /// Linux Hearth build default for `PGRUST_POOL_IDLE_TAIL` (on unless explicitly turned off).
    pub idle_tail_default: bool,
    /// The idle-tail switch as read by the pool (false without Hearth).
    pub idle_tail_switch: bool,
    /// Effective now: pool on and the switch on.
    pub idle_tail_active: bool,
    pub idle_tail_runs: u64,
    pub idle_tail_bytes: u64,
    pub idle_tail_defers: u64,
    pub idle_tail_splits: u64,
    pub idle_tail_cuts: u64,
    pub idle_tail_ns: u64,
    pub idle_tail_max_ns: u64,
    pub idle_tail_stops: u64,
    pub idle_tail_hist: [u64; 16],
}

/// The default of `PGRUST_POOL_IDLE_TAIL` on a Linux Hearth build (explicit `0`/`false`/`off` opts out).
pub fn idle_tail_default() -> bool {
    crate::GLOBAL_BUILD && cfg!(all(target_os = "linux", not(target_family = "wasm")))
}

/// The idle-tail release is effective now: Hearth serves, the pool is on, and the switch reads on.
pub fn idle_tail_active() -> bool {
    crate::pool_allocates() && crate::on() && crate::idle_tail_counts().0
}

/// A bounded textual value for `PGRUST_ALLOCATOR` (no allocation; 64 chars at most).
fn bound(s: &'static str) -> &'static str {
    match s.char_indices().nth(64) {
        Some((i, _)) => &s[..i],
        None => s,
    }
}

/// `allocator_env` as the SQL view shows it: the value bounded to 64 chars, or `unset`.
pub fn allocator_env_value(env: Option<&'static str>) -> &'static str {
    match env {
        Some(s) => bound(s),
        None => "unset",
    }
}

/// `allocator_env_unknown` as the SQL view shows it: the value bounded to 64 chars, or `none`.
pub fn allocator_env_unknown_value(env: Option<&'static str>) -> &'static str {
    match env {
        Some(s) => bound(s),
        None => "none",
    }
}

/// Read the process-wide pool accounting snapshot. Safe to call any time, including with the pool off.
pub fn accounting() -> PoolAccounting {
    let global_build = crate::GLOBAL_BUILD;
    let pool_allocates = crate::pool_allocates();
    let pool_on = crate::on();
    let stats = crate::stats();
    let (raw_switch, idle_tail_runs, idle_tail_bytes, idle_tail_defers, idle_tail_splits) =
        if pool_allocates {
            crate::idle_tail_counts()
        } else {
            (false, 0, 0, 0, 0)
        };
    let (idle_tail_cuts, idle_tail_ns, idle_tail_max_ns, idle_tail_stops, idle_tail_hist) =
        if pool_allocates {
            crate::idle_tail_times()
        } else {
            (0, 0, 0, 0, [0; 16])
        };
    let idle_tail_switch = pool_allocates && raw_switch;
    let idle_tail_active = pool_on && idle_tail_switch;
    let resident_meta_bytes = crate::meta_present();
    let resident_bytes =
        crate::present().map(|p: usize| p.saturating_sub(resident_meta_bytes.unwrap_or(0)));
    PoolAccounting {
        stats,
        global_build,
        pool_allocates,
        pool_on,
        hearth_default: crate::hearth_default(),
        allocator_env: crate::allocator_env(),
        allocator_env_unknown: crate::allocator_env_unknown(),
        resident_bytes,
        resident_meta_bytes,
        resident_age_ms: crate::present_age_ms(),
        idle_tail_default: idle_tail_default(),
        idle_tail_switch,
        idle_tail_active,
        idle_tail_runs,
        idle_tail_bytes,
        idle_tail_defers,
        idle_tail_splits,
        idle_tail_cuts,
        idle_tail_ns,
        idle_tail_max_ns,
        idle_tail_stops,
        idle_tail_hist,
    }
}

fn bit(v: bool) -> u8 {
    u8::from(v)
}

/// Write the environment value escaped to one line token (whitespace/control -> `_`, at most 64 chars + `...`).
fn write_env(
    out: &mut dyn core::fmt::Write,
    env: Option<&str>,
    missing: &str,
) -> core::fmt::Result {
    match env {
        None => out.write_str(missing),
        Some(s) => {
            for (n, ch) in s.chars().enumerate() {
                if n == 64 {
                    return out.write_str("...");
                }
                let c = if ch.is_control() || ch.is_whitespace() {
                    '_'
                } else {
                    ch
                };
                out.write_char(c)?;
            }
            Ok(())
        }
    }
}

/// Append the bounded `pgrust: memctx` pool block (four lines, no leading `memctx: `) to `out`.
pub fn write_memctx_pool(out: &mut dyn core::fmt::Write, a: &PoolAccounting) -> core::fmt::Result {
    write!(
        out,
        "pool allocator={} allocator_env=",
        if a.pool_allocates {
            "hearth"
        } else {
            "mimalloc"
        }
    )?;
    write_env(out, a.allocator_env, "unset")?;
    write!(out, " allocator_env_unknown=")?;
    write_env(out, a.allocator_env_unknown, "none")?;
    write!(
        out,
        " hearth_default={} pool_allocates={} pool_on={} claimed={} warm_free={} lazy_committed={} in_use_total={} resident=",
        bit(a.hearth_default),
        bit(a.pool_allocates),
        bit(a.pool_on),
        a.stats.claimed,
        a.stats.warm_free(),
        a.stats.lazy_committed,
        a.stats.in_use_total()
    )?;
    match a.resident_bytes {
        Some(n) => write!(out, "{n}")?,
        None => out.write_str("na")?,
    }
    out.write_str(" resident_age_ms=")?;
    match a.resident_age_ms {
        Some(n) => write!(out, "{n}")?,
        None => out.write_str("na")?,
    }
    writeln!(out)?;
    writeln!(
        out,
        "pool warm_zero={} warm_dirty={} central={} shelved={} dead={} stranded={} parked={} waste={}",
        a.stats.warm_zero,
        a.stats.warm_dirty,
        a.stats.central,
        a.stats.shelved,
        a.stats.dead,
        a.stats.stranded,
        a.stats.parked,
        a.stats.waste
    )?;
    out.write_str("pool in_use")?;
    for t in Tag::ALL {
        write!(out, " {}={}", t.name(), a.stats.in_use[t.0 as usize])?;
    }
    writeln!(out)?;
    write!(
        out,
        "pool idle_tail default={} switch={} active={} cuts={} runs={} bytes={} defers={} splits={} stops={} ns={} max_ns={} hist=",
        bit(a.idle_tail_default),
        bit(a.idle_tail_switch),
        bit(a.idle_tail_active),
        a.idle_tail_cuts,
        a.idle_tail_runs,
        a.idle_tail_bytes,
        a.idle_tail_defers,
        a.idle_tail_splits,
        a.idle_tail_stops,
        a.idle_tail_ns,
        a.idle_tail_max_ns
    )?;
    for (i, v) in a.idle_tail_hist.iter().enumerate() {
        if i > 0 {
            out.write_str(",")?;
        }
        write!(out, "{v}")?;
    }
    writeln!(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn tag_names_cover_every_tag_once() {
        assert_eq!(Tag::ALL.len(), Tag::COUNT);
        for (i, t) in Tag::ALL.iter().enumerate() {
            assert_eq!(t.0 as usize, i);
            assert!(t.name() != "unknown", "tag {i} has no name");
        }
        let mut names: Vec<&str> = Tag::ALL.iter().map(|t| t.name()).collect();
        names.sort_unstable();
        names.dedup();
        assert_eq!(names.len(), Tag::COUNT);
        assert_eq!(Tag::MCX.name(), "mcx");
        assert_eq!(Tag::HEAP.name(), "heap");
        assert_eq!(Tag::CACHE.name(), "cache");
    }

    #[test]
    fn idle_tail_default_matches_build_and_platform() {
        assert_eq!(
            idle_tail_default(),
            crate::GLOBAL_BUILD && cfg!(target_os = "linux")
        );
    }

    #[test]
    fn env_values_are_bounded_without_allocation() {
        assert_eq!(allocator_env_value(None), "unset");
        assert_eq!(allocator_env_unknown_value(None), "none");
        assert_eq!(allocator_env_value(Some("hearth")), "hearth");
        assert_eq!(allocator_env_unknown_value(Some("jemalloc")), "jemalloc");
        let long = "x".repeat(80);
        let leaked: &'static str = Box::leak(long.into_boxed_str());
        assert_eq!(allocator_env_value(Some(leaked)).len(), 64);
    }

    #[test]
    fn memctx_lines_report_pool_off_as_zeros_and_off() {
        let a = PoolAccounting::default();
        let mut out = String::new();
        assert!(write_memctx_pool(&mut out, &a).is_ok());
        assert!(
            out.contains("pool allocator=mimalloc allocator_env=unset allocator_env_unknown=none")
        );
        assert!(out.contains(
            "hearth_default=0 pool_allocates=0 pool_on=0 claimed=0 warm_free=0 lazy_committed=0 in_use_total=0 resident=na resident_age_ms=na"
        ));
        assert!(out.contains(
            "pool warm_zero=0 warm_dirty=0 central=0 shelved=0 dead=0 stranded=0 parked=0 waste=0"
        ));
        assert!(out.contains("pool in_use other=0 mcx=0 region=0"));
        assert!(out.contains(
            "pool idle_tail default=0 switch=0 active=0 cuts=0 runs=0 bytes=0 defers=0 splits=0 stops=0 ns=0 max_ns=0 hist=0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0"
        ));
        assert_eq!(out.lines().count(), 4);
    }

    #[test]
    fn memctx_lines_report_pool_on_values_and_escape_env() {
        let st = crate::Stats {
            claimed: 4096,
            warm_zero: 512,
            warm_dirty: 1024,
            central: 256,
            shelved: 128,
            dead: 64,
            stranded: 32,
            parked: 8,
            waste: 16,
            lazy_committed: 2048,
            in_use: {
                let mut in_use = [0usize; Tag::COUNT];
                in_use[Tag::MCX.0 as usize] = 1234;
                in_use[Tag::HEAP.0 as usize] = 5678;
                in_use
            },
            ..crate::Stats::default()
        };
        let a = PoolAccounting {
            stats: st,
            global_build: true,
            pool_allocates: true,
            pool_on: true,
            hearth_default: true,
            allocator_env: Some("hearth\nx"),
            allocator_env_unknown: Some("unknown value"),
            resident_bytes: Some(8192),
            resident_meta_bytes: Some(64),
            resident_age_ms: Some(77),
            idle_tail_default: true,
            idle_tail_switch: true,
            idle_tail_active: true,
            idle_tail_runs: 3,
            idle_tail_bytes: 4096,
            idle_tail_defers: 1,
            idle_tail_splits: 2,
            idle_tail_cuts: 4,
            idle_tail_ns: 500_000,
            idle_tail_max_ns: 400_000,
            idle_tail_stops: 1,
            idle_tail_hist: [1, 2, 3, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0],
        };
        let mut out = String::new();
        assert!(write_memctx_pool(&mut out, &a).is_ok());
        assert!(out.contains(
            "pool allocator=hearth allocator_env=hearth_x allocator_env_unknown=unknown_value hearth_default=1 pool_allocates=1 pool_on=1 claimed=4096 warm_free=1984 lazy_committed=2048 in_use_total=6912 resident=8192 resident_age_ms=77"
        ));
        assert!(out.contains(
            "pool warm_zero=512 warm_dirty=1024 central=256 shelved=128 dead=64 stranded=32 parked=8 waste=16"
        ));
        assert!(out.contains("mcx=1234"));
        assert!(out.contains("heap=5678"));
        assert!(out.contains(
            "pool idle_tail default=1 switch=1 active=1 cuts=4 runs=3 bytes=4096 defers=1 splits=2 stops=1 ns=500000 max_ns=400000 hist=1,2,3,0,0,0,0,0,0,0,0,0,0,0,0,0"
        ));
        assert_eq!(out.lines().count(), 4);
    }
}
