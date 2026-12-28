//! S1 criterion 11 (everything visible in SQL): `pgrust_memory_settings()`'s rows (membroker/settings.rs). Every memory
//! policy knob is one row by construction, with its value now, its default and where the value came from; the memory
//! switches the environment sets read back through the code's own readers. A process of its own: the knobs and the
//! depot-fetch switch are process-wide.

use gravity_hosts::membroker::settings::{rows, Row, Val};
use mempolicy::consts::{apply, reset, Source, KNOBS, TEST_LOCK};

fn all() -> Vec<Row> {
    let mut out = Vec::new();
    rows(&mut |r| out.push(r));
    out
}

fn row<'a>(rows: &'a [Row], kind: &str, name: &str) -> &'a Row {
    rows.iter()
        .find(|r| r.kind == kind && r.name == name)
        .unwrap_or_else(|| panic!("no {kind} row {name}"))
}

#[test]
fn every_knob_is_one_row_with_its_value_default_and_source() {
    if !crate::test_filter_present() {
        return;
    }
    let _one = pgsync::lock(&TEST_LOCK);
    reset();
    let before = all();
    let knobs: Vec<&Row> = before.iter().filter(|r| r.kind == "knob").collect();
    assert_eq!(
        knobs.len(),
        KNOBS.len() + 1,
        "every PGRUST_MEMPOLICY key and trace"
    );
    for (k, r) in KNOBS.iter().zip(&knobs) {
        assert_eq!(
            (r.name, r.value, r.default, r.source, r.set_by),
            (
                k.name,
                Val::N(k.default),
                Val::N(k.default),
                "default",
                "PGRUST_MEMPOLICY"
            )
        );
        assert!(!r.doc.is_empty(), "{}", r.name);
    }
    assert_eq!(
        knobs.last().map(|r| (r.name, r.value)),
        Some(("trace", Val::N(0)))
    );
    assert_eq!(
        apply("cache_floor=1,ladder_log_ms=500"),
        Ok(mempolicy::consts::Applied {
            knobs: 2,
            trace: false
        })
    );
    let after = all();
    let floor = row(&after, "knob", "cache_floor");
    assert_eq!(
        (floor.value, floor.default, floor.source),
        (Val::N(1), Val::N(0), Source::Env.name())
    );
    let log = row(&after, "knob", "ladder_log_ms");
    assert_eq!(
        (log.value, log.default, log.source),
        (Val::N(500), Val::N(1000), "PGRUST_MEMPOLICY")
    );
    mempolicy::consts::set(mempolicy::consts::K::CacheFloor, 0);
    assert_eq!(row(&all(), "knob", "cache_floor").source, "set");
    reset();
    assert_eq!(row(&all(), "knob", "cache_floor").source, "default");
}

#[test]
fn the_memory_switches_read_back_through_their_readers_with_their_source() {
    if !crate::test_filter_present() {
        return;
    }
    let _one = pgsync::lock(&TEST_LOCK);
    let rows = all();
    let env: Vec<&Row> = rows.iter().filter(|r| r.kind == "env").collect();
    let names: Vec<&str> = env.iter().map(|r| r.name).collect();
    for n in [
        "depot_fetch",
        "cache_purge_now",
        "query_purge_bg",
        "reuse_before_release",
        "purge_pressure_only",
        "purge_pressure_bg",
        "make_room_log",
        "allocator",
        "pool_mcx",
        "pool_gravity",
        "pool_idle_tail",
        "pool_peak_release",
    ] {
        assert!(names.contains(&n), "no env row {n}: {names:?}");
    }
    let mut unique = names.clone();
    unique.sort_unstable();
    unique.dedup();
    assert_eq!(unique.len(), names.len(), "each switch once");
    for r in &env {
        assert!(
            r.set_by.starts_with("PGRUST_") && !r.doc.is_empty(),
            "{r:?}"
        );
        assert!(
            matches!(r.source, "default" | "environment" | "set"),
            "{r:?}"
        );
    }
    // D4709's off lever, set by the process: the value the server reads, its source 'set'
    let on = gravity_driver::slots::depot_fetch();
    assert_eq!(
        row(&rows, "env", "depot_fetch").value,
        Val::N(u64::from(on))
    );
    gravity_driver::slots::set_depot_fetch(false);
    let fetch = *row(&all(), "env", "depot_fetch");
    assert_eq!(
        (fetch.value, fetch.default, fetch.source, fetch.set_by),
        (Val::N(0), Val::N(1), "set", "PGRUST_GRAVITY_DEPOT_FETCH")
    );
    gravity_driver::slots::set_depot_fetch(on);
    let alloc = *row(&all(), "env", "allocator");
    assert!(
        matches!(alloc.value, Val::S("hearth" | "mimalloc")),
        "{alloc:?}"
    );
    let idle_tail = *row(&all(), "env", "pool_idle_tail");
    assert!(
        matches!(idle_tail.value, Val::N(0 | 1))
            && matches!(idle_tail.default, Val::N(0 | 1))
            && idle_tail.set_by == "PGRUST_POOL_IDLE_TAIL",
        "{idle_tail:?}"
    );
    let peak = *row(&all(), "env", "pool_peak_release");
    assert!(
        matches!(peak.value, Val::N(0 | 1)) && peak.default == Val::N(0),
        "{peak:?}"
    );
}

#[test]
fn pool_accounting_rows_cover_allocator_pool_warm_in_use_and_idle_tail() {
    if !crate::test_filter_present() {
        return;
    }
    use gravity_hosts::membroker::pool::{rows as pool_rows, Row, Val as PoolVal, POOL_COLS};
    let mut out = Vec::new();
    pool_rows(&mut |r| out.push(r));
    assert_eq!(POOL_COLS, 5);
    let mut keys: Vec<(&str, &str)> = out.iter().map(|r| (r.kind, r.name)).collect();
    let total = keys.len();
    keys.sort_unstable();
    keys.dedup();
    assert_eq!(keys.len(), total, "each kind/name row once");
    let get = |kind: &str, name: &str| -> Option<Row> {
        out.iter()
            .find(|r| r.kind == kind && r.name == name)
            .copied()
    };
    for (kind, name) in [
        ("allocator", "allocator"),
        ("allocator", "allocator_env"),
        ("allocator", "allocator_env_unknown"),
        ("allocator", "hearth_default"),
        ("allocator", "global_build"),
        ("pool", "allocates"),
        ("pool", "on"),
        ("pool", "claimed"),
        ("pool", "warm_free"),
        ("pool", "lazy_committed"),
        ("pool", "in_use_total"),
        ("warm", "zero"),
        ("warm", "dirty"),
        ("warm", "central"),
        ("warm", "shelved"),
        ("warm", "dead"),
        ("warm", "stranded"),
        ("warm", "parked"),
        ("warm", "waste"),
        ("resident", "bytes"),
        ("resident", "age_ms"),
        ("idle_tail", "default"),
        ("idle_tail", "switch"),
        ("idle_tail", "active"),
        ("idle_tail", "cuts"),
        ("idle_tail", "runs"),
        ("idle_tail", "bytes"),
        ("idle_tail", "defers"),
        ("idle_tail", "splits"),
        ("idle_tail", "stops"),
        ("idle_tail", "ns"),
        ("idle_tail", "max_ns"),
        ("stack", "regions"),
        ("stack", "mapped_bytes"),
        ("stack", "resident_bytes"),
        ("stack", "main_mapped_bytes"),
        ("stack", "main_resident_bytes"),
        ("stack", "largest_mapped_bytes"),
        ("stack", "largest_resident_bytes"),
        ("stack", "locked_bytes"),
        ("retained", "allocator"),
        ("retained", "allocator_resident"),
        ("retained", "mimalloc_resident"),
        ("retained", "pool_present"),
        ("retained", "pool_present_free"),
        ("retained", "resident_source"),
        ("retained", "allocator_live"),
        ("retained", "live"),
        ("retained", "live_source"),
        ("retained", "accounts_heap"),
        ("retained", "not_resident_heap"),
        ("retained", "given_back"),
        ("retained", "retained"),
        ("retained", "method"),
    ] {
        assert!(get(kind, name).is_some(), "missing {kind}.{name}");
    }
    assert_eq!(
        out.iter().filter(|r| r.kind == "in_use").count(),
        pagepool::Tag::COUNT,
        "one row for every pool tag"
    );
    for t in pagepool::Tag::ALL {
        assert!(
            get("in_use", t.name()).is_some(),
            "missing in_use.{}",
            t.name()
        );
    }
    let num = |r: Row| match r.value {
        Some(PoolVal::N(n)) => Some(n),
        Some(PoolVal::S(_)) => None,
        None => None,
    };
    let alloc = get("allocator", "allocator");
    assert!(
        matches!(
            alloc.and_then(|r| r.value),
            Some(PoolVal::S("hearth" | "mimalloc"))
        ),
        "allocator choice is hearth or mimalloc"
    );
    let pool_on = get("pool", "on").and_then(num);
    assert!(matches!(pool_on, Some(0 | 1)), "pool on is 0/1");
    // W237: stack and retained rows are honest: NULL values when unavailable, never fabricated.
    assert!(
        matches!(
            get("retained", "live_source").and_then(|r| r.value),
            Some(PoolVal::S("allocator_count" | "accounts_door1"))
        ),
        "live source named"
    );
    assert_eq!(
        get("retained", "method").and_then(|r| r.value),
        Some(PoolVal::S("resident_minus_live_plus_not_resident"))
    );
    let stack_regions = get("stack", "regions").and_then(|r| r.value);
    let stack_resident = get("stack", "resident_bytes");
    match stack_regions {
        Some(PoolVal::N(n)) => {
            assert!(n >= 1, "at least the main stack is measured");
            assert!(matches!(
                stack_resident.and_then(|r| r.value),
                Some(PoolVal::N(_))
            ));
        }
        None => assert!(
            stack_resident.is_some_and(|r| r.source == "unavailable" && r.value.is_none()),
            "unavailable stack rows carry NULL values and source unavailable"
        ),
        other => panic!("unexpected stack regions value: {other:?}"),
    }
    if pool_on == Some(0) {
        for name in ["claimed", "warm_free", "lazy_committed", "in_use_total"] {
            assert_eq!(
                get("pool", name).and_then(num),
                Some(0),
                "pool off: pool.{name} is zero"
            );
        }
        assert_eq!(
            get("idle_tail", "active").and_then(num),
            Some(0),
            "pool off: idle tail inactive"
        );
        assert!(get("resident", "bytes").is_some_and(|r| r.value.is_none()));
        assert!(get("resident", "age_ms").is_some_and(|r| r.value.is_none()));
    }
}
