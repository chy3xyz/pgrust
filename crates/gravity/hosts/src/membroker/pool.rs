//! W223: process-wide Hearth page-pool observability in SQL (`pgrust_memory_pool()` / view). Always read-only; the pool
//! off (mimalloc serving or a build without `PoolAlloc`) reports zeros and off rows. The rows come from
//! `pagepool::accounting()`; scripts/memory-broker-views.sql declares the same columns, in order.

use datum::Datum;
use types_error::PgResult;
use types_fmgr::{varlena_result, FmgrInfo, FunctionCallInfoBaseData as Fcinfo};

/// The row's columns (scripts/memory-broker-views.sql declares the same, in order): kind, name, value, source, note.
pub const POOL_COLS: usize = 5;

/// A value as the view shows it (`None` renders SQL NULL).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Val {
    N(u64),
    S(&'static str),
}

/// One accounting row.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Row {
    pub kind: &'static str,
    pub name: &'static str,
    pub value: Option<Val>,
    pub source: &'static str,
    pub note: &'static str,
}

fn row(
    out: &mut dyn FnMut(Row),
    kind: &'static str,
    name: &'static str,
    value: Option<Val>,
    source: &'static str,
    note: &'static str,
) {
    out(Row {
        kind,
        name,
        value,
        source,
        note,
    });
}

fn bit(v: bool) -> Option<Val> {
    Some(Val::N(u64::from(v)))
}

fn bytes(v: usize) -> Option<Val> {
    Some(Val::N(v as u64))
}

fn count(v: u64) -> Option<Val> {
    Some(Val::N(v))
}

/// Every row of `pgrust_memory_pool()`, in stable kind/name order: `allocator`, `pool`, `warm`, `resident`, `in_use`
/// (one per pool tag), `idle_tail`, then W237's `stack` (process-wide thread stack mapped/resident from
/// `/proc/self/smaps`; NULL and source `unavailable` off Linux) and `retained` (allocator-retained decomposition with
/// explicit live source and Hearth free-present lower bound; NULL where the platform/probe cannot measure).
pub fn rows(out: &mut dyn FnMut(Row)) {
    let a = pagepool::accounting();
    let st = &a.stats;
    let allocator = if a.pool_allocates {
        "hearth"
    } else {
        "mimalloc"
    };
    row(
        out,
        "allocator",
        "allocator",
        Some(Val::S(allocator)),
        "runtime",
        "the allocator serving this process: hearth (the page pool) or mimalloc",
    );
    row(
        out,
        "allocator",
        "allocator_env",
        Some(Val::S(pagepool::allocator_env_value(a.allocator_env))),
        "environment",
        "PGRUST_ALLOCATOR as set (bounded to 64 chars), unset when absent",
    );
    row(
        out,
        "allocator",
        "allocator_env_unknown",
        Some(Val::S(pagepool::allocator_env_unknown_value(
            a.allocator_env_unknown,
        ))),
        "environment",
        "PGRUST_ALLOCATOR when it names neither hearth/pagepool nor mimalloc; none when absent",
    );
    row(
        out,
        "allocator",
        "hearth_default",
        bit(a.hearth_default),
        "build",
        "per-architecture default when PGRUST_ALLOCATOR names none (hearth on Linux aarch64/x86_64)",
    );
    row(
        out,
        "allocator",
        "global_build",
        bit(a.global_build),
        "build",
        "this binary has pagepool-global (PoolAlloc) compiled in",
    );
    row(
        out,
        "pool",
        "allocates",
        bit(a.pool_allocates),
        "runtime",
        "PoolAlloc serves the process (Hearth; false under the mimalloc hatch or without the feature)",
    );
    row(
        out,
        "pool",
        "on",
        bit(a.pool_on),
        "runtime",
        "the pool reservation is initialized and on",
    );
    row(
        out,
        "pool",
        "claimed",
        bytes(st.claimed),
        "counter",
        "RAM claimed from the OS by the pool and not yet released",
    );
    row(
        out,
        "pool",
        "warm_free",
        bytes(st.warm_free()),
        "counter",
        "free bytes kept warm: zero + dirty + central + shelved + dead (see warm rows)",
    );
    row(
        out,
        "pool",
        "lazy_committed",
        bytes(st.lazy_committed),
        "counter",
        "committed bytes of live lazy spans",
    );
    row(
        out,
        "pool",
        "in_use_total",
        bytes(st.in_use_total()),
        "counter",
        "live bytes in use across all tags (see in_use rows)",
    );
    row(
        out,
        "pool",
        "moved_vmas",
        bytes(st.moved_vmas),
        "counter",
        "pool superpages moved into the frame zone and not yet back",
    );
    row(
        out,
        "pool",
        "warm_target",
        bytes(st.warm_target),
        "counter",
        "the claimer's current warm target bytes",
    );
    row(
        out,
        "warm",
        "zero",
        bytes(st.warm_zero),
        "counter",
        "whole free superpages prefaulted zero",
    );
    row(
        out,
        "warm",
        "dirty",
        bytes(st.warm_dirty),
        "counter",
        "whole free superpages dirty (includes warm lazy spans' pages)",
    );
    row(
        out,
        "warm",
        "central",
        bytes(st.central),
        "counter",
        "free blocks and runs on the central lists",
    );
    row(
        out,
        "warm",
        "shelved",
        bytes(st.shelved),
        "counter",
        "free blocks and runs on thread shelves",
    );
    row(
        out,
        "warm",
        "dead",
        bytes(st.dead),
        "counter",
        "dead ranges inside live blocks, not yet released",
    );
    row(
        out,
        "warm",
        "stranded",
        bytes(st.stranded),
        "counter",
        "free runs in superpages not wholly free, and free blocks parked in them",
    );
    row(
        out,
        "warm",
        "parked",
        bytes(st.parked),
        "counter",
        "part of stranded: free blocks parked in runs not wholly free",
    );
    row(
        out,
        "warm",
        "waste",
        bytes(st.waste),
        "counter",
        "unused tail bytes inside blocks runs",
    );
    match a.resident_bytes {
        Some(v) => row(
            out,
            "resident",
            "bytes",
            bytes(v),
            "present sweep",
            "resident pool bytes (present less metadata) from the last purger sweep",
        ),
        None => row(
            out,
            "resident",
            "bytes",
            None,
            "present sweep",
            "NULL until the pool is on and has published a present sweep",
        ),
    }
    match a.resident_age_ms {
        Some(v) => row(
            out,
            "resident",
            "age_ms",
            count(v),
            "present sweep",
            "age in ms of the last published present sweep",
        ),
        None => row(
            out,
            "resident",
            "age_ms",
            None,
            "present sweep",
            "NULL until the pool has published a present sweep",
        ),
    }
    for t in pagepool::Tag::ALL {
        row(
            out,
            "in_use",
            t.name(),
            bytes(st.in_use[t.0 as usize]),
            "counter",
            "live pool bytes held by this tag",
        );
    }
    row(
        out,
        "idle_tail",
        "default",
        bit(a.idle_tail_default),
        "build",
        "Linux Hearth default for PGRUST_POOL_IDLE_TAIL (on unless explicit 0/false/off); off elsewhere",
    );
    row(
        out,
        "idle_tail",
        "switch",
        bit(a.idle_tail_switch),
        "runtime",
        "PGRUST_POOL_IDLE_TAIL as read by the pool; false without Hearth",
    );
    row(
        out,
        "idle_tail",
        "active",
        bit(a.idle_tail_active),
        "runtime",
        "idle-tail release effective now: pool on and switch on",
    );
    row(
        out,
        "idle_tail",
        "cuts",
        count(a.idle_tail_cuts),
        "counter",
        "idle tail-cut passes",
    );
    row(
        out,
        "idle_tail",
        "runs",
        count(a.idle_tail_runs),
        "counter",
        "small runs whose tail pages idle cuts gave back",
    );
    row(
        out,
        "idle_tail",
        "bytes",
        count(a.idle_tail_bytes),
        "counter",
        "resident bytes returned to the OS by idle tail cuts",
    );
    row(
        out,
        "idle_tail",
        "defers",
        count(a.idle_tail_defers),
        "counter",
        "idle cuts deferred while the purger splits a huge folio",
    );
    row(
        out,
        "idle_tail",
        "splits",
        count(a.idle_tail_splits),
        "counter",
        "purger splits made for idle tail cuts",
    );
    row(
        out,
        "idle_tail",
        "stops",
        count(a.idle_tail_stops),
        "counter",
        "idle cuts stopped at their time budget with runs left",
    );
    row(
        out,
        "idle_tail",
        "ns",
        count(a.idle_tail_ns),
        "counter",
        "total ns spent in idle tail cuts",
    );
    row(
        out,
        "idle_tail",
        "max_ns",
        count(a.idle_tail_max_ns),
        "counter",
        "longest single idle tail cut in ns",
    );
    // W237: process-wide thread stack accounting (all OS threads, main + pthread stacks).
    let stacks = pagegive::thread_stacks();
    let ssrc = if stacks.is_some() {
        "proc smaps"
    } else {
        "unavailable"
    };
    row(
        out,
        "stack",
        "regions",
        stacks.and_then(|s| count(s.regions as u64)),
        ssrc,
        "stack regions measured (main [stack] plus pthread stacks); signal-altstack-sized guarded chunks excluded",
    );
    row(
        out,
        "stack",
        "mapped_bytes",
        stacks.and_then(|s| bytes(s.mapped_bytes)),
        ssrc,
        "virtual stack mapping bytes excluding guard VMAs (not resident memory)",
    );
    row(
        out,
        "stack",
        "resident_bytes",
        stacks.and_then(|s| bytes(s.resident_bytes)),
        ssrc,
        "resident Rss bytes of the measured stack mappings (the process memory charge; also pgrust_memory_reconcile term thread_stacks)",
    );
    row(
        out,
        "stack",
        "main_mapped_bytes",
        stacks.and_then(|s| bytes(s.main_mapped_bytes)),
        ssrc,
        "main thread [stack] mapped bytes",
    );
    row(
        out,
        "stack",
        "main_resident_bytes",
        stacks.and_then(|s| bytes(s.main_resident_bytes)),
        ssrc,
        "main thread [stack] resident Rss bytes",
    );
    row(
        out,
        "stack",
        "largest_mapped_bytes",
        stacks.and_then(|s| bytes(s.largest_mapped_bytes)),
        ssrc,
        "largest measured stack mapping bytes (usually a backend thread reservation)",
    );
    row(
        out,
        "stack",
        "largest_resident_bytes",
        stacks.and_then(|s| bytes(s.largest_resident_bytes)),
        ssrc,
        "largest measured stack resident Rss bytes",
    );
    row(
        out,
        "stack",
        "locked_bytes",
        stacks.and_then(|s| bytes(s.locked_bytes)),
        ssrc,
        "mlocked stack bytes (pgrust pins one low page per pinned backend thread)",
    );
    // W237: allocator-retained decomposition (the reconcile/accounts term's inputs and honest limits).
    let ar = memruntime::allocator_accounting();
    let asrc = if ar.retained.is_some() {
        "measured"
    } else {
        "unavailable"
    };
    row(
        out,
        "retained",
        "allocator",
        Some(Val::S(ar.allocator)),
        "runtime",
        "allocator serving this process (hearth or mimalloc)",
    );
    row(
        out,
        "retained",
        "allocator_resident",
        ar.allocator_resident.and_then(bytes),
        asrc,
        "allocator resident bytes: mimalloc named-mapping present pages plus Hearth pool present bytes",
    );
    row(
        out,
        "retained",
        "mimalloc_resident",
        ar.mimalloc_resident.and_then(bytes),
        asrc,
        "allocator resident term: named [anon:mimalloc] mappings, or pgrust arena committed-slice fallback under mimalloc when VMA naming is unavailable (may be small under Hearth)",
    );
    row(
        out,
        "retained",
        "pool_present",
        ar.pool_present.and_then(bytes),
        asrc,
        "Hearth pool present bytes from the same fresh sweep (0 when the pool is off)",
    );
    row(
        out,
        "retained",
        "pool_present_free",
        ar.pool_present_free.and_then(bytes),
        if ar.pool_present_free.is_some() {
            "present sweep"
        } else {
            "unavailable"
        },
        "measured lower bound: Hearth present bytes in runs holding no live block (excludes shelves/central/small-tier free slots)",
    );
    row(
        out,
        "retained",
        "resident_source",
        Some(Val::S(ar.resident_source)),
        "runtime",
        "source of allocator_resident: named_mappings (+hearth_present), allocarena_committed_slices fallback when VMA naming is unavailable under mimalloc, hearth_pool_present, or unavailable",
    );
    row(
        out,
        "retained",
        "allocator_live",
        ar.allocator_live.and_then(bytes),
        if ar.allocator_live.is_some() {
            "allocator count"
        } else {
            "unavailable"
        },
        "global allocator live blocks (counted only when PGRUST_ALLOC_COUNT=1 armed the wrapper; NULL means not armed)",
    );
    row(
        out,
        "retained",
        "live",
        Some(Val::N(ar.live_used)),
        asrc,
        "live bytes used in the retained formula: allocator count less given-back pages, or door-1 accounts heap when the count is off",
    );
    row(
        out,
        "retained",
        "live_source",
        Some(Val::S(ar.live_source)),
        "runtime",
        "where live came from: allocator_count (PGRUST_ALLOC_COUNT=1) or accounts_door1 (account ledger fallback)",
    );
    row(
        out,
        "retained",
        "accounts_heap",
        Some(Val::N(ar.accounts_heap)),
        "accounts",
        "door-1 account heap bytes (account_bytes - mapped_bytes summed over accounts)",
    );
    row(
        out,
        "retained",
        "not_resident_heap",
        Some(Val::N(ar.not_resident_heap)),
        "residency pass",
        "door-1 account heap bytes the residency pass found not resident",
    );
    row(
        out,
        "retained",
        "given_back",
        Some(Val::N(ar.given_back)),
        "give-back",
        "pages given back to the kernel that the allocator count still held live",
    );
    row(
        out,
        "retained",
        "retained",
        ar.retained.map(Val::N),
        asrc,
        "allocator lets resident minus live plus not-resident heap, floored at 0: free pages the allocator/pool keeps",
    );
    row(
        out,
        "retained",
        "method",
        Some(Val::S("resident_minus_live_plus_not_resident")),
        "accounting",
        "definition used for retained; Hearth pool_present_free is the directly measured free lower bound",
    );
}

/// A text value written straight into the result context.
fn text<'m>(mcx: mcx::Mcx<'m>, s: &[u8]) -> Datum {
    let mut img: mcx::PgVec<'_, u8> = mcx::PgVec::new_in(mcx);
    img.extend_from_slice(&[0u8; datum::VARHDRSZ]);
    img.extend_from_slice(s);
    varlena_result(datum::Varlena::from_image(img))
}

/// A number's decimal digits, no allocation.
fn digits(mut n: u64, b: &mut [u8; 20]) -> &[u8] {
    let mut i = b.len();
    loop {
        i -= 1;
        b[i] = b'0' + (n % 10) as u8;
        n /= 10;
        if n == 0 {
            return &b[i..];
        }
    }
}

/// `pgrust_memory_pool()`: one row per accounting term (kind, name, value, source, note); scripts/memory-broker-views.sql
/// declares the view of the same name. Read now; changes nothing; with the pool off rows report zeros/off and resident
/// bytes/age are NULL.
pub fn fc_pgrust_memory_pool(
    flinfo: Option<&mut FmgrInfo>,
    fcinfo: &mut Fcinfo,
) -> PgResult<Datum> {
    let Some(flinfo) = flinfo else {
        return Err(Box::new(types_error::PgError::error(
            "pgrust_memory_pool: resolved FmgrInfo required",
        )));
    };
    let mcx = super::raw::result_mcx(fcinfo);
    let mut srf = funcapi::InitMaterializedSRF(mcx, flinfo, fcinfo, 0)?;
    if srf.tupdesc.natts as usize != POOL_COLS {
        return Err(Box::new(types_error::PgError::error("the memory views' installed declaration is another build's: run scripts/memory-broker-views.sql again").with_sqlstate(types_error::ERRCODE_DATATYPE_MISMATCH)));
        // alloc: Cold
    }
    let mut failed = None;
    rows(&mut |r| {
        if failed.is_some() {
            return;
        }
        let value = match r.value {
            Some(Val::N(n)) => text(mcx, digits(n, &mut [0u8; 20])),
            Some(Val::S(s)) => text(mcx, s.as_bytes()),
            None => Datum::from_i64(0),
        };
        let values = [
            text(mcx, r.kind.as_bytes()),
            text(mcx, r.name.as_bytes()),
            value,
            text(mcx, r.source.as_bytes()),
            text(mcx, r.note.as_bytes()),
        ];
        let mut nulls = [false; POOL_COLS];
        nulls[2] = r.value.is_none();
        if let Err(e) = srf.putvalues(&values, &nulls) {
            failed = Some(e);
        }
    });
    match failed {
        Some(e) => Err(e),
        None => Ok(srf.finish(fcinfo)),
    }
}
