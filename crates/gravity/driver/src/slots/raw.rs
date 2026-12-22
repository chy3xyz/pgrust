//! `slots`' unsafe steps (rule R6, the module's raw home): a worker slot's Send / Sync promise, the writes into its
//! bound ctx (rewind, set_claim), its partial read as bytes (state) and the partial's reopen on the worker's thread.
#![allow(unsafe_code)]

use gravity_abi::MorselRange;

use super::WorkerSlot;
use crate::mem::grow::WorkerHome;
use crate::node::Inner;

unsafe impl Send for WorkerSlot {}
unsafe impl Sync for WorkerSlot {}

impl WorkerSlot {
    pub(crate) fn rewind(&mut self, out_rows: u32) {
        let a = self.arena.handle();
        a.reset_to(self.claim_mark);
        self.inner.out.cap = out_rows as i64;
        self.inner.out.count = 0;
        // the window restarts at `pinned`; a slot released to the depot drops its pins
        self.inner.chunk_next = self.inner.pinned;
        let h = self.inner.ctx_mut();
        h.arena_cur = gravity_abi::word(self.inner.scratch);
        h.arena_end = gravity_abi::word(self.inner.scratch_end);
        h.resume = gravity_abi::ctx::RESUME_NONE;
    }

    pub(crate) fn set_claim(&mut self, claim: MorselRange) {
        if let Some(b) = self.binding.as_mut() {
            b.claim = claim;
        }
        self.inner.ctx_mut().claim = claim;
    }

    /// This section's partial (empty for a pipeline that produces nothing).
    pub fn state(&self) -> &[u8] {
        crate::mem::region::region_slice(self.state_ptr, self.state_bytes as usize)
    }
}

impl WorkerHome {
    /// Option c': worker `slot`'s share buffer when its partial is that buffer (a `Budget::Pool` side's reservation lives
    /// there), for `grow::region_commit` on the worker's own thread; `None` for a program-constant partial or none.
    /// Safe on a [`WorkerHome`]: the checked newtype's owner/section invariant (live slot, one claiming
    /// thread at a time) bounds the only accessed field (`share_buf`, compared with `state_ptr`).
    pub(crate) fn share_buf<'a>(self) -> Option<&'a mut crate::node::RegionBuf> {
        let slot = self.get_mut();
        let share = &mut slot.share_buf;
        (!share.is_empty() && slot.state_ptr == share.as_mut_ptr()).then_some(share)
    }
}

/// D2894: worker `slot`'s partial grown IN PLACE within its share's reservation (a breaker's floor, or a set operation
/// side's: `grow::grow_in_place`, W first, then pool bytes; `spills`: no wait, the caller spills on a refusal), at most
/// `grow::in_place_cap` under its ceiling `ceil` (0 = none), the limit at offset 8 re-armed, `Partials.own` unchanged.
/// `None` when the partial is no reservation the need fits, or the need passes the ceiling's cap (the caller reopens, or
/// takes its ceiling road), `Some(None)` when the draw is refused (nothing changed).
/// Safe on a [`WorkerHome`]: the claim's slot invariant binds `slot` live and exclusively to this thread.
pub(crate) fn grow_partial_in_place(
    slot: WorkerHome,
    n: &mut Inner,
    need: u64,
    head: u64,
    tail: u64,
    spills: bool,
    ceil: u64,
) -> Option<Option<*mut u8>> {
    let (base, len) = (slot.get().state_ptr, slot.get().state_bytes as u64);
    let buf = slot.share_buf()?;
    if !buf.is_reserved() || base.is_null() {
        return None;
    }
    let want = head.saturating_add(tail).saturating_add(need);
    let cap = crate::mem::grow::in_place_cap(buf.reserve() as u64, ceil);
    if ceil != 0 && want > cap {
        return None;
    }
    let new = crate::mem::grow::grown_len(len, need, head, tail)?.min(cap.max(want));
    let worker = n.w_only;
    if !crate::mem::grow::grow_in_place(
        buf,
        base,
        len,
        new,
        tail,
        Some(&mut n.w),
        n.stmt.get(),
        worker,
        spills,
    )? {
        return Some(None);
    }
    crate::mem::region::arm_region(base, new as u32);
    slot.get_mut().state_bytes = new as u32;
    n.set_partial_own(base);
    n.grew.note(len, new);
    Some(Some(base))
}

/// D254: worker `slot`'s partial reopened on its own thread (`grow::region_grow`): the new buffer drawn from its W, then reserved
/// past it (`chunk_region`), the limit at offset 8 re-armed, `Partials.own` and the slot's state moved to it (what the section's
/// merge reads); the old buffer kept in `retired` until the leader settles it.
/// Safe on a [`WorkerHome`] with `n` its bound `inner` on the claiming thread; the rest of `slot` is touched by field.
pub(crate) fn grow_partial(
    slot: WorkerHome,
    n: &mut Inner,
    need: u64,
    head: u64,
    tail: u64,
) -> crate::Result<*mut u8> {
    let (old, len) = (slot.get().state_ptr, slot.get().state_bytes as u64);
    if old.is_null() {
        return Err(crate::Error::host(
            "gravity: region_grow on a worker with no partial region",
        ));
    }
    // D2894: a partial in its share's reservation (a breaker's floor) grows in place
    match grow_partial_in_place(slot, n, need, head, tail, false, 0) {
        Some(Some(base)) => return Ok(base),
        Some(None) => {
            let pool = &crate::mem::grant::POOL;
            return Err(crate::Error::OutOfMemory {
                bytes: head.saturating_add(tail).saturating_add(need),
                held: pool.held(),
                capacity: pool.capacity(),
                why: None,
            });
        }
        None => {}
    }
    let new = crate::mem::grow::grown_len(len, need, head, tail).ok_or_else(|| {
        crate::mem::grow::max_region(head.saturating_add(tail).saturating_add(need))
    })?;
    let stmt = n.stmt.get();
    let (mut buf, base) = crate::mem::grow::reopen(
        old,
        len as usize,
        head as usize,
        tail as usize,
        new as usize,
        &mut n.w,
        stmt,
        n.w_only,
    )?;
    if let Some(o) = n.op_owner {
        buf.own_by(o); // LEDGER2 step 5: the reopened partial is its slot owner's, as the one it replaces
    }
    Ok(adopt_partial(slot, n, old, len, new, buf, base))
}

/// `grow_partial` under the worker's ceiling (`grow::region_grow_capped`): its partial reopened at `new` (`grow::capped_len`),
/// the bytes past W the pool's room now (no wait); `None` when the pool has none (nothing changed: the worker spills).
/// Safe on a [`WorkerHome`] with `n` its bound `inner` on the claiming thread.
pub(crate) fn grow_partial_to(
    slot: WorkerHome,
    n: &mut Inner,
    new: u64,
    head: u64,
    tail: u64,
) -> crate::Result<Option<*mut u8>> {
    let (old, len) = (slot.get().state_ptr, slot.get().state_bytes as u64);
    if old.is_null() {
        return Err(crate::Error::host(
            "gravity: region_grow on a worker with no partial region",
        ));
    }
    let stmt = n.stmt.get();
    let Some((mut buf, base)) = crate::mem::grow::reopen_road(
        old,
        len as usize,
        head as usize,
        tail as usize,
        new as usize,
        &mut n.w,
        stmt,
        n.w_only,
        true,
    )?
    else {
        return Ok(None);
    };
    if let Some(o) = n.op_owner {
        buf.own_by(o); // LEDGER2 step 5: as grow_partial's
    }
    Ok(Some(adopt_partial(slot, n, old, len, new, buf, base)))
}

/// The reopened partial `buf` (`base`, `new` bytes) in place of the old one at `old` (`len` bytes): the limit at offset 8
/// re-armed, `Partials.own` and the slot's state moved to it, the old buffer kept in `retired` until the leader settles it.
/// Safe on a [`WorkerHome`] with `n` its bound `inner` on the claiming thread.
fn adopt_partial(
    slot: WorkerHome,
    n: &mut Inner,
    old: *mut u8,
    len: u64,
    new: u64,
    buf: crate::node::RegionBuf,
    base: *mut u8,
) -> *mut u8 {
    crate::mem::region::arm_region(base, new as u32);
    n.mapped_fresh(buf.len() as u64);
    let slot = slot.get_mut();
    let in_share = {
        let share = &slot.share_buf;
        !share.is_empty()
            && old >= share.as_ptr() as *mut u8
            && old < (share.as_ptr() as *mut u8).wrapping_add(share.len())
    };
    let held = if in_share {
        &mut slot.share_buf
    } else {
        &mut slot.fixed_buf
    };
    let retired = core::mem::replace(held, buf);
    slot.retired.push(retired); // alloc: Exec
    slot.state_ptr = base;
    slot.state_bytes = new as u32;
    n.set_partial_own(base);
    n.grew.note(len, new);
    base
}
