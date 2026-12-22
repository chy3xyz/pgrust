//! `ops::setop`'s raw half in exec, where the family's unsafe code lives: the image words a recursive UNION's IR offers its generation object,
//! the generation object's cell and `Head::op` (generation.rs keeps its state and operations), and the walks over a
//! finished set side's breaker region (proto.rs, skip.rs): a plain record's count, an owned table's records, each
//! record's key and count words.
#![allow(unsafe_code)]
use gravity_abi::breaker::{
    HashAgg, Owned, OwnerTop, RecordLayout, HASHAGG_HDR, LAYOUT_IMPLICIT_COUNT, OWNERTOP_HDR,
    TABLE_AGG, TABLE_OWNED,
};
use gravity_abi::Ctx;
use gravity_kernels::ops::setop::entries as abi;
use gravity_kernels::ops::shared::object::entries as abi8;

use super::proto::MIN_REGION;

/// The `1 + n` words at `img` (the IR's stack slot: the image's KeyHash, then its `n` words), `None` for a null address or
/// no image word.
/// # Safety
/// `img`, when not null, addresses `1 + n` readable words for the call (kernels ops/setop/raw.rs `GenSeen`).
pub(crate) fn image<'a>(img: *const u64, n: u64) -> Option<&'a [u64]> {
    if img.is_null() || n == 0 {
        return None;
    }
    // SAFETY: the caller's: `1 + n` readable words at `img`.
    Some(crate::raw::slice_of(img, 1 + n as usize))
}

/// setop_rec-0043: a generation cell's held word (`GEN_HELD`), which the union's IR reads at its end (ops/setop/generation.rs
/// `GenLive::reopen` clears it when the union's CTE is re-armed).
pub(crate) struct HeldWord(*mut u64);

impl HeldWord {
    /// The held word of `cell`, a generation cell `lay` laid, whose heap block the caller keeps beside this word to the
    /// execution's end.
    pub(crate) fn of(cell: &mut [u64]) -> HeldWord {
        HeldWord(core::ptr::from_mut(
            &mut cell[gravity_kernels::ops::setop::entries::GEN_HELD / 8],
        ))
    }

    /// The word zeroed, outside every call of the object (the caller holds the object's state borrowed).
    pub(crate) fn clear(&self) {
        // SAFETY: `of`'s: the word is in a cell block alive to the execution's end; no call of the object reads it now
        crate::raw::write(self.0, 0);
    }
}

impl HeldWord {
    /// The word set to `v`, inside the object's own call (`gen_op`: the IR reads it after the call returns).
    pub(crate) fn set(&self, v: u64) {
        // SAFETY: `of`'s / `gen_op`'s: the word is in a cell block alive to the execution's end
        crate::raw::write(self.0, v);
    }
}

/// A generation object's cell (generation.rs `WORDS` words: the head, the held word zero, then `rt`, the state's address,
/// last), kept by the caller beside the state to the execution's end.
pub(crate) fn lay_cell(rt: u64) -> Box<[u64]> {
    use super::generation::WORDS;
    let mut cell = vec![0u64; WORDS].into_boxed_slice(); // alloc: Exec
                                                         // SAFETY: `cell` is WORDS words: the cell (its head written here, the held word zero), then the state's address.
    let c = cell.as_mut_ptr();
    crate::raw::write(
        c.cast::<abi::GenCell>(),
        abi::GenCell {
            head: abi8::Head {
                magic: abi::GEN_MAGIC,
                op: gen_op,
            },
            held: 0,
        },
    );
    crate::raw::write(c.wrapping_add(WORDS - 1), rt);
    cell
}

/// The object's `Head::op` (generation.rs `op`): its held word and its state read from the cell, the image words read for
/// `OP_GEN_SEEN`.
/// # Safety
/// `h` is a live object's cell (the host checked its magic), laid by `lay_cell` for this execution over `WORDS` words whose
/// last holds the address of its `GenRt`.
unsafe fn gen_op(h: *mut abi8::Head, ctx: *mut Ctx, code: u64, a: u64, b: u64) -> i64 {
    use super::generation::{op, GenRt, WORDS};
    // SAFETY: the caller's: the cell's held word, then its state's address, laid by `lay_cell` for this execution.
    let (held_word, rt) = (
        HeldWord(h.cast::<u8>().wrapping_add(abi::GEN_HELD).cast::<u64>()),
        crate::raw::ref_at(
            crate::raw::read(h.cast::<u64>().wrapping_add(WORDS - 1)) as *const GenRt
        ),
    );
    // SAFETY: the IR's `1 + b` words at `a` (kernels raw.rs `GenSeen`, typesem userfp.rs `UserCollideProbe`): the KeyHash,
    // then the image.
    let img = if code == abi::OP_GEN_SEEN || code == abi::OP_GEN_HAS {
        image(a as *const u64, b)
    } else {
        None
    };
    // The seen set's growth billed to the execution `ctx` runs (none without one: a unit test's call)
    // SAFETY: a non-null `ctx` is the bound context the IR's host call passes.
    let mut overdraw = |bytes: u64| {
        (!ctx.is_null())
            .then(|| unsafe { gravity_driver::hostimpl::arena::object_overdraw(ctx, bytes) })
    };
    // CONVERT wave 2 (site 2): the set's bytes on the ledger, to the slot this pipeline produces into, else the statement
    op(rt, &held_word, code, img, b, &mut overdraw, &|| {
        gravity_fn::arena::OpArena::slot_owner_kind(ctx)
    })
}

/// A plain side's row count over its breaker region `r`: its one record's sentinel at byte `sent`, 0 when no record was
/// laid out; `None` when the bytes are not a record table.
pub(crate) fn region_count(r: &[u8], sent: usize) -> Option<i64> {
    if r.len() < HASHAGG_HDR.max(MIN_REGION) {
        return Some(0);
    }
    // SAFETY: a finished plain breaker region (a record table of one): its kind byte, then its header and record
    if crate::raw::table_kind(r.as_ptr()) != TABLE_AGG {
        let t = crate::raw::ref_at(r.as_ptr().cast::<HashAgg>());
        // a region no row reached: zeroed, never laid out (the record host lays it out at the side's first row)
        return (t.cap == 0 && r.iter().all(|&b| b == 0)).then_some(0);
    }
    let t = crate::raw::ref_at(r.as_ptr().cast::<HashAgg>());
    if t.len == 0 {
        return Some(0);
    }
    let n = crate::raw::read_unaligned(t.record(0).as_ptr().wrapping_add(sent).cast::<i64>());
    // an implicit sentinel is the rows + 1 (`Rec::open` marks the record used with 1; abi's merge takes the 1 off too)
    Some(if t.layout.flags & LAYOUT_IMPLICIT_COUNT != 0 {
        (n - 1).max(0)
    } else {
        n
    })
}

/// A record of a finished owned table (`owned_each`): its address, live while its slot's region stays laid out (the
/// after-pipeline hooks read and write it before the emit that reads the slot runs).
#[derive(Clone, Copy)]
pub(crate) struct Record(*mut u8);

impl Record {
    /// The record's key (`key_into`) under layout `lay`, `n` keys over `w` image words, written over `out` (`key_len` words).
    pub(crate) fn key_into(self, lay: &RecordLayout, n: usize, w: usize, out: &mut [u64]) {
        // SAFETY: `owned_each`'s record of the side's layout, which holds at least `w` key words (proto.rs checks
        // `nkeys() >= w` before it reads one)
        key_into(self.0, lay, n, w, out);
    }

    /// The i64 count at byte `off` (a `Count` slot's offset in the record's layout).
    pub(crate) fn count(self, off: usize) -> i64 {
        // SAFETY: as `key`: a live record; `off` is a Count slot of its layout
        crate::raw::read_unaligned(self.0.wrapping_add(off).cast::<i64>())
    }

    /// The i64 count at byte `off` set to `v` (only the copy protocol writes its copy slot, before the emit reads it).
    pub(crate) fn set_count(self, off: usize, v: i64) {
        // SAFETY: as `count`
        crate::raw::write_unaligned(self.0.wrapping_add(off).cast::<i64>(), v);
    }
}

/// Every record of owned table region `r` (at least `MIN_REGION` bytes, finished: `agg_gather`'s runs-form walk, each
/// owner's directory of (offset, count) runs of `size` records) handed to `f` in that walk's order, no list made (CONVERT
/// wave 2: the list was an allocator Vec of a pointer per group); their number, or `None` when the region is not an owned
/// table (`f` never called). A count alone is the walk with a no-op `f`: the directories read, no record touched.
pub(crate) fn owned_each(r: &mut [u8], size: usize, mut f: impl FnMut(Record)) -> Option<usize> {
    let own = r.as_mut_ptr();
    // SAFETY: a finished breaker region of at least `MIN_REGION` bytes; its kind byte says whether it is an owned table.
    if crate::raw::table_kind(own) != TABLE_OWNED {
        return None;
    }
    // SAFETY: an owned table the owner phase finished: each owner's directory of (offset, count) runs of `size` records.
    let o = crate::raw::ref_at(own.cast::<Owned>());
    let mut n = 0;
    for j in 0..o.nowners as usize {
        let owner_base = o.owner(j);
        let h = crate::raw::ref_at(owner_base.cast::<OwnerTop>());
        let dir = owner_base.wrapping_add(OWNERTOP_HDR).cast::<u32>();
        for g in 0..h.worst as usize {
            let (off, m) = (
                crate::raw::read(dir.wrapping_add(2 * g)) as usize,
                crate::raw::read(dir.wrapping_add(2 * g + 1)) as usize,
            );
            (0..m).for_each(|k| f(Record(owner_base.wrapping_add(off + k * size))));
            n += m;
        }
    }
    Some(n)
}

/// Whether finished region `r` (at least `MIN_REGION` bytes) is an owned table none of whose owners' directories counts a
/// record (skip.rs: an empty left group).
pub(crate) fn owned_empty(r: &mut [u8]) -> bool {
    let own = r.as_mut_ptr();
    // SAFETY: as `owned_each`: a finished region's kind byte, then an owned table's directories
    if crate::raw::table_kind(own) != TABLE_OWNED {
        return false;
    }
    let o = crate::raw::ref_at(own.cast::<Owned>());
    (0..o.nowners as usize).all(|j| {
        let owner_base = o.owner(j);
        let h = crate::raw::ref_at(owner_base.cast::<OwnerTop>());
        let dir = owner_base.wrapping_add(OWNERTOP_HDR).cast::<u32>();
        (0..h.worst as usize).all(|g| crate::raw::read(dir.wrapping_add(2 * g + 1)) == 0)
    })
}

/// A record's key: its image words (`w` of them; a NULL key's words are zero, as `emit_image` writes them) and the NULL
/// flags of its `n` keys, from the flags words at word index `w` on when the record has them (D1168: past the words, not
/// past `n`: a key may be two words; CAP-28: one flags word per 64 keys, key i's bit `breaker::flag_at(i)`), each word
/// masked to its keys' bits. A record without flags reads zero words, so its keys compare as a nullable side's non-NULL.
///
/// # Safety
/// `rec` is a record of layout `lay` with at least `w` key words; `out` holds `key_len(n, w)` words.
pub(crate) fn key_into(rec: *const u8, lay: &RecordLayout, n: usize, w: usize, out: &mut [u64]) {
    for (i, o) in out[..w].iter_mut().enumerate() {
        *o = crate::raw::read_unaligned(rec.wrapping_add(lay.key_off(i)).cast::<u64>());
    }
    for (f, o) in out[w..key_len(n, w)].iter_mut().enumerate() {
        let flags = if lay.nkeys() > w + f {
            crate::raw::read_unaligned(rec.wrapping_add(lay.key_off(w + f)).cast::<u64>())
        } else {
            0
        };
        let bits = n.saturating_sub(64 * f);
        *o = flags
            & if bits >= 64 {
                u64::MAX
            } else {
                (1u64 << bits) - 1
            };
    }
}

/// The words of a key `key_into` writes: `w` image words, then the flags words of `n` keys (at least one).
pub(crate) fn key_len(n: usize, w: usize) -> usize {
    w + gravity_abi::breaker::flag_words(n).max(1)
}

/// `key_into`'s key as a vector (the tests' reading).
///
/// # Safety
/// As `key_into`.
#[cfg(test)]
pub(crate) unsafe fn key(rec: *const u8, lay: &RecordLayout, n: usize, w: usize) -> Vec<u64> {
    let mut k = vec![0u64; key_len(n, w)]; // alloc: Cold
    key_into(rec, lay, n, w, &mut k);
    k
}
