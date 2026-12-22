//! `source`'s unsafe steps (rule R6, the module's raw home): the window's lane array written and read through the
//! site's pointer, a cursor's selection / offset-lane / lane reads, the bound node's sources by ctx, and the blank site.
#![allow(unsafe_code)]

use gravity_abi::site::Site;
use gravity_abi::PtrWord;

use crate::mem::region::{slice_at, slice_at_mut};
use gravity_abi::{Datum, Lane, ScanPos};

use super::{Cursor, Source, Window};

impl Window<'_> {
    /// Publish lane `k` (growing `nlanes` to cover it).
    #[inline]
    pub fn set(&mut self, k: usize, l: Lane) {
        let cap = self.s.lanes_cap as usize;
        let slot = (k as u16).max(self.s.nlanes) as usize;
        let lanes = slice_at_mut(self.s.lanes.ptr(), cap.max(slot + 1));
        lanes[k] = l;
        if k as u16 >= self.s.nlanes {
            self.s.nlanes = k as u16 + 1;
        }
    }

    pub fn lanes(&self) -> &[Lane] {
        slice_at(self.s.lanes.ptr(), self.s.nlanes as usize)
    }

    pub fn lanes_mut(&mut self) -> &mut [Lane] {
        slice_at_mut(self.s.lanes.ptr(), self.s.nlanes as usize)
    }

    /// CONVERT wave 2 (R2): the ledger owner and kind of the breaker slot the pipeline driving this window PRODUCES into
    /// (the site env's `Inner::feed_owner`, set at the leader's pipeline open and at a worker's section bind): the owner of
    /// what a source holds for that pipeline. `None` for a pipeline that ends in a sink (its source's bytes are the
    /// statement's: `stmt_owner`), a slot with no owner, or a site with no env (the row protocol's blank site, a rig).
    pub fn op_owner(&self) -> Option<(memledger::Owner, memledger::Kind)> {
        let env = self.s.env.ptr() as *const crate::node::Inner;
        crate::node::inner_ref_at(env).and_then(|n| n.feed_owner)
    }

    /// CONVERT wave 2 (R3): the statement's (or the portal's) ledger owner and release, as the site's Node captured it at its
    /// bind (`Node::apply`; a worker's copy at its section bind); `None` with no env or outside a statement.
    pub fn stmt_owner(&self) -> Option<(memledger::Owner, memledger::Release)> {
        let env = self.s.env.ptr() as *const crate::node::Inner;
        crate::node::inner_ref_at(env).and_then(|n| n.stmt_owner)
    }
}

unsafe impl Send for Cursor {}

impl Cursor {
    /// The window row behind iteration index `j`.
    #[inline]
    pub fn index(&self, j: u32) -> usize {
        if self.sel.is_null() {
            j as usize
        } else {
            slice_at(self.sel, j as usize + 1)[j as usize] as usize
        }
    }

    /// The row's position: the base itself when it is a row's (`POS_ROW`), else the base's block
    /// at the offset lane's entry or `off + i + 1`.
    pub fn pos_of(&self, i: usize) -> ScanPos {
        let b = self.base.pos;
        if b.is_row() {
            return b;
        }
        let off = if self.offset_lane >= 0 {
            slice_at(
                self.lanes[self.offset_lane as usize].ptr.ptr() as *const u16,
                i + 1,
            )[i]
        } else {
            b.off + i as u16 + 1
        };
        ScanPos::new(b.rel, b.block, off)
    }

    /// Serve iteration index `row` into the row buffers and advance.
    #[inline]
    pub fn serve(&mut self, values: &mut [Datum], isnull: &mut [u8]) {
        let i = self.index(self.row);
        for (k, (v, n)) in values.iter_mut().zip(isnull.iter_mut()).enumerate() {
            let l = &self.lanes[k];
            unsafe {
                *v = l.datum(i);
                *n = !l.is_valid(i) as u8;
            }
        }
        self.pos = self.pos_of(i);
        self.row += 1;
    }
}

/// Site `site`'s source on a bound ctx view, shared; `None` for a site with no source.
/// Crate-internal safe form for callers that already hold a bound ctx contract; no external
/// mutable aliasing is live while the result is used.
pub(crate) fn site_source_on<'a>(
    ctx: *mut gravity_abi::Ctx,
    site: usize,
) -> Option<&'a (dyn Source + 'static)> {
    crate::hostimpl::inner_of(ctx).sources.get(site)?.as_deref()
}

/// Site `site`'s source on a bound ctx view, mutably (the claim/leader owns the node between calls).
pub(crate) fn site_source_mut_on<'a>(
    ctx: *mut gravity_abi::Ctx,
    site: usize,
) -> Option<&'a mut (dyn Source + 'static)> {
    crate::hostimpl::inner_of(ctx)
        .sources
        .get_mut(site)?
        .as_deref_mut()
}

/// Site `site`'s source on `ctx` (the node its program was bound with), shared; `None` for a site with no source.
/// # Safety
/// `ctx` is bound, and nothing writes that source while the result is live.
pub unsafe fn site_source<'a>(
    ctx: *mut gravity_abi::Ctx,
    site: usize,
) -> Option<&'a (dyn Source + 'static)> {
    site_source_on(ctx, site)
}

/// `site_source` for the table open's offer (`entry_runs_offer`), on the claim's own thread.
/// # Safety
/// `ctx` is the bound ctx of the running claim, and no other reference to that source is live while the result is.
pub unsafe fn site_source_mut<'a>(
    ctx: *mut gravity_abi::Ctx,
    site: usize,
) -> Option<&'a mut (dyn Source + 'static)> {
    site_source_mut_on(ctx, site)
}

/// A stack `Site` for the row protocol's default `next()`: only `lanes` is set.
pub fn blank_site(lanes: *mut Lane) -> Site {
    // SAFETY: every field of `Site` is a pointer, an integer or `Option<fn>`, all valid zeroed.
    let mut s: Site = unsafe { core::mem::zeroed() };
    s.lanes = gravity_abi::word(lanes);
    s
}
