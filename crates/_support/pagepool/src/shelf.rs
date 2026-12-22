//! A per-thread cache of free blocks and short runs, with no atomics. Local to a thread but not owned by it: any thread
//! frees onto its own shelf. Past `shelf_max` (or a key's count cap) half the key's list goes to the central lists as one
//! batch; at thread exit (`Shelf`'s Rust TLS `Drop`) the whole shelf does. A late allocation after that teardown (e.g. a
//! later pthread-key destructor) falls back to the central lists and the shared stats slot without touching the shelf.

use crate::central::{self, Batch, Key, NONE, SIZES};
use crate::reserve::zones;
use crate::sync::{tls as thread_local, AtomicU32, Ordering::*};
use crate::{stats, CLASSES};
use core::cell::Cell;

const SK: usize = CLASSES * SIZES;

struct Shelf {
    heads: [Cell<u32>; SK],
    counts: [Cell<u32>; SK],
    bytes: Cell<usize>,
    slot: Cell<u32>,
}

thread_local! {
    static SHELF: Shelf = const {
        Shelf { heads: [const { Cell::new(NONE) }; SK], counts: [const { Cell::new(0) }; SK], bytes: Cell::new(0), slot: Cell::new(0) }
    };
}

static CAPS: crate::Line<[AtomicU32; SIZES]> = crate::Line([const { AtomicU32::new(2) }; SIZES]);
static SHELF_MAX: crate::Line<core::sync::atomic::AtomicUsize> =
    crate::Line(core::sync::atomic::AtomicUsize::new(0));

pub(crate) fn init() {
    let max = zones().cfg.shelf_max;
    SHELF_MAX.store(max, Relaxed);
    for (s, cap) in CAPS.iter().enumerate() {
        let n = max / 8 / central::slot_bytes(s as u8);
        cap.store(n.clamp(2, 512) as u32, Relaxed);
    }
}

/// This thread's stats slot (taken, and the exit destructor armed, at the first call). After `Shelf::drop`
/// (a late allocation during TLS teardown) it falls back to the shared slot.
#[inline]
pub(crate) fn slot_index() -> usize {
    SHELF
        .try_with(|s| {
            let v = s.slot.get();
            if v != 0 {
                return v as usize - 1;
            }
            let i = stats::take_slot();
            s.slot.set(i as u32 + 1);
            i
        })
        .unwrap_or(stats::SHARED_SLOT)
}

/// A shelf hit for a take: pop `k`'s top block and count `bytes` from shelved to `tag` in use, in one TLS access.
#[inline(always)]
pub(crate) fn pop_use(k: Key, tag: crate::Tag) -> Option<usize> {
    let i = k.index();
    let bytes = central::slot_bytes(k.size);
    let hit = SHELF
        .try_with(|s| {
            let h = s.heads[i].get();
            if h == NONE {
                return None;
            }
            let p = central::addr_of_idx(h);
            s.heads[i].set(central::link_next(p));
            s.counts[i].set(s.counts[i].get() - 1);
            s.bytes.set(s.bytes.get() - bytes);
            let slot = match s.slot.get() {
                0 => {
                    let i = stats::take_slot();
                    s.slot.set(i as u32 + 1);
                    i
                }
                v => v as usize - 1,
            };
            Some((p, slot))
        })
        .ok()
        .flatten();
    let (p, slot) = hit?;
    stats::shelf_move(slot, tag, bytes as isize);
    Some(p)
}

/// A give onto this thread's shelf: count `k`'s bytes from `tag` in use to shelved and push, in one TLS access; past
/// the caps half the list goes to central. If the shelf's TLS is gone (late destructor), push straight to central.
#[inline(always)]
pub(crate) fn push_free(k: Key, tag: crate::Tag, p: usize) {
    let i = k.index();
    let bytes = central::slot_bytes(k.size);
    let spill = SHELF.try_with(|s| {
        let slot = match s.slot.get() {
            0 => {
                let i = stats::take_slot();
                s.slot.set(i as u32 + 1);
                i
            }
            v => v as usize - 1,
        };
        stats::shelf_move(slot, tag, -(bytes as isize));
        central::set_link_next(p, s.heads[i].get());
        s.heads[i].set(central::idx_of(p));
        let n = s.counts[i].get() + 1;
        s.counts[i].set(n);
        let b = s.bytes.get() + bytes;
        s.bytes.set(b);
        (n > CAPS[k.size as usize].load(Relaxed) || b > SHELF_MAX.load(Relaxed)).then_some(k)
    });
    match spill {
        Ok(Some(k)) => spill_half(k),
        Ok(None) => {}
        Err(_) => {
            stats::in_use_shared(tag, -(bytes as isize));
            central::set_link_next(p, NONE);
            central::push_capped(
                k,
                Batch {
                    head: central::idx_of(p),
                    n: 1,
                    bytes: bytes as u32,
                    zero: false,
                },
            );
        }
    }
}

/// A central batch onto `k`'s empty shelf list, its first block out (that block's count is the caller's). If the
/// shelf's TLS is gone, the rest goes straight back to central instead.
pub(crate) fn refill(k: Key, b: Batch) -> usize {
    let s_bytes = b.bytes as usize;
    let first = central::addr_of_idx(b.head);
    let rest = central::link_next(first);
    if b.n > 1 {
        let stored = SHELF
            .try_with(|s| {
                let i = k.index();
                debug_assert_eq!(s.heads[i].get(), NONE);
                s.heads[i].set(rest);
                s.counts[i].set(b.n - 1);
                s.bytes.set(s.bytes.get() + (b.n as usize - 1) * s_bytes);
            })
            .is_ok();
        if stored {
            stats::shelved(((b.n as usize - 1) * s_bytes) as isize);
        } else {
            central::push_capped(
                k,
                Batch {
                    head: rest,
                    n: b.n - 1,
                    bytes: b.bytes,
                    zero: b.zero,
                },
            );
        }
    }
    first
}

fn detach(s: &Shelf, k: Key, n: u32) -> Option<Batch> {
    let i = k.index();
    let head = s.heads[i].get();
    if head == NONE || n == 0 {
        return None;
    }
    let mut last = central::addr_of_idx(head);
    for _ in 1..n {
        last = central::addr_of_idx(central::link_next(last));
    }
    s.heads[i].set(central::link_next(last));
    central::set_link_next(last, NONE);
    s.counts[i].set(s.counts[i].get() - n);
    let bytes = central::slot_bytes(k.size);
    s.bytes.set(s.bytes.get() - n as usize * bytes);
    Some(Batch {
        head,
        n,
        bytes: bytes as u32,
        zero: false,
    })
}

fn spill_half(k: Key) {
    let b = SHELF.with(|s| {
        let n = s.counts[k.index()].get();
        detach(s, k, n.div_ceil(2))
    });
    if let Some(b) = b {
        stats::shelved(-((b.n as usize * b.bytes as usize) as isize));
        central::push_capped(k, b);
    }
}

/// Give this thread's whole shelf to the central lists (idle, release_retained, thread exit).
pub fn flush_shelf() {
    if !crate::on() {
        return;
    }
    flush_where(None);
}

fn flush_where_in(s: &Shelf, class: Option<crate::Class>, slot: u32) {
    let slot_idx = slot.checked_sub(1).map(|i| i as usize);
    for i in 0..SK {
        let k = Key::from_index(i);
        if class.is_some_and(|c| k.class != c) {
            continue;
        }
        let b = detach(s, k, s.counts[i].get());
        if let Some(b) = b {
            if let Some(slot) = slot_idx {
                stats::shelved_at(slot, -((b.n as usize * b.bytes as usize) as isize));
            }
            central::push_capped(k, b);
        }
    }
}

pub(crate) fn flush_where(class: Option<crate::Class>) {
    let _ = SHELF.try_with(|s| flush_where_in(s, class, s.slot.get()));
}

impl Drop for Shelf {
    fn drop(&mut self) {
        let slot = self.slot.replace(0);
        flush_where_in(self, None, slot);
        if slot != 0 {
            stats::give_slot(slot as usize - 1);
        }
    }
}

/// The purger's "shelves, come home" flag (one relaxed load).
#[inline]
pub fn low_warm() -> bool {
    crate::state::low()
}

#[cfg_attr(any(target_family = "wasm", miri), allow(dead_code))]
pub(crate) fn mine() -> usize {
    SHELF.try_with(|s| s.bytes.get()).unwrap_or(0)
}
