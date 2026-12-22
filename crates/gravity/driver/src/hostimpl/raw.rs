//! `hostimpl`'s unsafe half (rule R6, the module's raw home): its host entries, the audited
//! [`BoundCtx`] host-context view, and the raw-pointer steps they take, moved verbatim from
//! mod.rs (private ones pub(super)); it imports them back.
#![allow(unsafe_code)]

use core::ptr::NonNull;

use super::*;
use gravity_abi::PtrWord;

use crate::mem::region::{header_mut, header_ref, slice_at, slice_at_mut};

/// A checked host-bound `Ctx` view.
///
/// Every `host!` entry, every `Inner::ctx` while a node is bound, and every `Node`/`Open` ctx
/// helper that constructs this view holds the same invariants from `node::image::build_image`,
/// `bind::program_block` and `bind::sites`:
///
/// - `ctx` is a non-null, aligned `Ctx` in the Node's arena image, live for the call;
/// - `ctx.program` points at the `ProgramBlock` in the same live `Inner`;
/// - the block's `env` is the non-null `*mut Inner` that owns the block, live for the call;
/// - `ctx.sites` points at the program's site array whose length the caller checks before an
///   indexed site access (all existing callers validate the index against `descs`/program sites).
///
/// Construction is confined to this audited boundary. Accessors are safe because the view's
/// contract binds those pointers to the owning Node/Inner lifetime; they do not widen a raw
/// pointer's reach beyond that contract.
#[derive(Clone, Copy)]
pub(crate) struct BoundCtx {
    ctx: NonNull<Ctx>,
}

impl BoundCtx {
    /// View `ctx` at a host entry or a ctx-owner call site that holds the [`Binding`] contract.
    #[inline]
    pub(crate) fn at_host(ctx: *mut Ctx) -> BoundCtx {
        debug_assert!(!ctx.is_null(), "a bound host ctx is non-null");
        BoundCtx {
            ctx: NonNull::new(ctx).unwrap_or_else(NonNull::dangling),
        }
    }

    #[inline]
    pub(crate) fn raw(self) -> *mut Ctx {
        self.ctx.as_ptr()
    }

    /// The bound ctx, shared.
    #[inline]
    pub(crate) fn ctx<'a>(self) -> &'a Ctx {
        header_ref::<Ctx>(self.ctx.as_ptr() as *const u8)
    }

    /// The bound ctx, mutably: only on the thread that owns the current host call / node call.
    #[inline]
    pub(crate) fn ctx_mut<'a>(self) -> &'a mut Ctx {
        header_mut::<Ctx>(self.ctx.as_ptr() as *mut u8)
    }

    /// The bound program block (`ctx.program`), live with the ctx.
    #[inline]
    pub(crate) fn block<'a>(self) -> &'a gravity_abi::program::ProgramBlock {
        let p = self.ctx().program.ptr();
        debug_assert!(!p.is_null(), "a bound ctx names its program block");
        header_ref::<gravity_abi::program::ProgramBlock>(p as *const u8)
    }

    /// The block's live `Inner` pointer (`block.env`), as raw provenance.
    #[inline]
    pub(crate) fn env_ptr(self) -> *mut u8 {
        let p = self.block().env.ptr();
        debug_assert!(!p.is_null(), "a bound block names its live env");
        p
    }

    /// The bound ctx's abort byte (`Ctx::cancel`), when the statement lent one: a live abort-class
    /// byte for the call, read by `cancelpoll::scoped_seen` and the kernel's cancel loops.
    #[inline]
    pub(crate) fn cancel_ref<'a>(self) -> Option<&'a core::sync::atomic::AtomicU8> {
        let p = self.ctx().cancel.ptr() as *const core::sync::atomic::AtomicU8;
        if p.is_null() {
            return None;
        }
        Some(header_ref::<core::sync::atomic::AtomicU8>(p as *const u8))
    }

    /// The bound ctx's `Out` block (`ctx.out` points at the image's `Inner::out`).
    #[inline]
    pub(crate) fn out<'a>(self) -> &'a mut gravity_abi::ctx::Out {
        let p = self.ctx().out.ptr();
        debug_assert!(!p.is_null(), "a bound ctx names its out block");
        header_mut::<gravity_abi::ctx::Out>(p as *mut u8)
    }

    /// The live `Inner` the bound block names.
    #[inline]
    pub(crate) fn inner<'a>(self) -> &'a mut Inner {
        inner(self.env_ptr())
    }

    /// Site `i` of this bound ctx, after the caller validated `i` against the program's sites.
    #[inline]
    pub(crate) fn site<'a>(self, i: usize) -> &'a mut gravity_abi::Site {
        let s = self.ctx().sites.ptr().wrapping_add(i);
        debug_assert!(!s.is_null());
        header_mut::<gravity_abi::Site>(s as *mut u8)
    }

    /// Site `i` of this bound ctx, read-only.
    #[inline]
    pub(crate) fn site_ref<'a>(self, i: usize) -> &'a gravity_abi::Site {
        &*self.site(i)
    }
}

/// The live `Inner` behind a bound block's `env` word (`bind::program_block` laid it from the
/// image's own box). Safe wrapper for the audited env-pointer invariant; callers pass only the
/// `env` of a bound `ctx`/`Site`.
#[inline]
pub(crate) fn inner<'a>(env: *mut u8) -> &'a mut Inner {
    debug_assert!(!env.is_null(), "a bound block env is non-null");
    header_mut::<Inner>(env)
}

/// # Safety — `ctx` is bound.
#[inline]
pub(crate) fn inner_of<'a>(ctx: *mut Ctx) -> &'a mut Inner {
    BoundCtx::at_host(ctx).inner()
}

/// D1744: the `Inner` a bound `ctx`'s block was bound with, raw: the provenance the hosts write it
/// through (the driver's own reads across a program or host call take it so, `Inner::settle_call`).
/// The caller passes a bound ctx (`host!` contract or a bound node/slot ctx).
#[inline]
pub(crate) fn env_of(ctx: *mut Ctx) -> *mut Inner {
    BoundCtx::at_host(ctx).env_ptr() as *mut Inner
}

/// D314: a host call's body under the one landing pad (`gravity_abi::status::unwind::pad`): an
/// unwind out of the host (a PostgreSQL ERROR raised by unwinding, a thread exit, a bug's panic)
/// is parked, the call fails with a host error (`failed` gets its status), and
/// `gravity_program::Code::call` resumes the unwind the moment the program returns.
/// The caller passes `env` from a bound block (`BoundCtx::env_ptr` / `inner_of(...)`).
#[inline(always)]
pub(crate) fn guarded<T>(
    env: *mut u8,
    body: impl FnOnce() -> T,
    failed: impl FnOnce(i64) -> T,
) -> T {
    // C9: every host entry is a step (the probe's label: the host entry and its source or host
    // type) polled at its entry and its exit. A set abort bit is seen, never a skipped body: a
    // release must run; the kernel stops at its next check
    let mut step = cancelpoll::step(core::any::type_name_of_val(&body));
    let _ = step.tick();
    let r = match gravity_abi::status::unwind::pad(body) {
        Some(v) => v,
        None => failed(unwound(env)),
    };
    let _ = step.tick();
    r
}

/// As `guarded`; caller passes the `env` of a bound block.
#[cold]
#[inline(never)]
pub(super) fn unwound(env: *mut u8) -> i64 {
    fail(
        inner(env),
        Error::host("gravity: a host call unwound (resumed past the program)"),
    )
}

/// Write `N` `u64` host-argument result words at `addr` (the IR's hosted result slot for
/// `arena_slot_owner`, aligned and live for the call). Shared audited boundary for the host-arg
/// result writes.
#[inline]
pub(crate) fn write_words<const N: usize>(addr: u64, words: [u64; N]) {
    if addr == 0 || N == 0 {
        return;
    }
    slice_at_mut(addr as usize as *mut u64, N).copy_from_slice(&words);
}

/// A view of `len` `u32` host-argument words at `addr` (a spill-run shape header and its slot
/// offsets). Null/zero length is `&[]`. Shared audited boundary: host entries pass the IR
/// argument address whose layout the caller's bounds checks cover (`SPILL_RUN_SHAPE` validates
/// `nvar` before reading slots).
#[inline]
pub(crate) fn host_u32_slice<'a>(addr: u64, len: usize) -> &'a [u32] {
    slice_at(addr as usize as *const u32, len)
}

/// Read `N` `u64` host-argument words at `addr`/// Read `N` `u64` host-argument words at `addr` (the IR's hosted address arguments: aligned live
/// words for this host call). Shared audited boundary for the spill/merge/grow argument arrays:
/// the host ABI's layout (`gravity_abi::program::*`) fixes `[u64; N]` at `addr` for the call and
/// every caller is one of those host entries.
#[inline]
pub(crate) fn read_words<const N: usize>(addr: u64) -> [u64; N] {
    if addr == 0 || N == 0 {
        return [0; N];
    }
    let mut out = [0; N];
    out.copy_from_slice(slice_at(addr as usize as *const u64, N));
    out
}

/// The worker-side trap host shared by `dml`, `sink` and `source`: a bound ctx's failure answer.
/// Callers are `host!` entries bound with a live ctx; the safe helper centralizes the one
/// `inner_of` dereference for the four trap entries instead of each host spelling an unsafe fn.
pub(crate) fn unsupported_on_worker(ctx: *mut Ctx) -> i64 {
    let n = inner_of(ctx);
    super::fail(
        n,
        Error::Unsupported(gravity_abi::status::UNSUPPORTED_ON_WORKER),
    )
}

#[cfg(test)]
mod host_arg_helpers_tests {
    use super::{host_u32_slice, read_words, write_words};

    #[test]
    fn host_word_helpers_read_write_and_guard_null() {
        assert_eq!(read_words::<3>(0), [0; 3]);
        assert!(host_u32_slice(0, 4).is_empty());
        write_words::<3>(0, [1, 2, 3]);

        let mut words = [0u64; 4];
        let addr = words.as_mut_ptr() as usize as u64;
        write_words::<4>(addr, [7, 8, 9, 10]);
        assert_eq!(words, [7, 8, 9, 10]);
        assert_eq!(read_words::<4>(addr), [7, 8, 9, 10]);

        let mut u32s = [1u32, 2, 3, 4];
        let uaddr = u32s.as_mut_ptr() as usize as u64;
        assert_eq!(host_u32_slice(uaddr, 4), &u32s);
        assert_eq!(host_u32_slice(uaddr, 0), &[] as &[u32]);
    }
}
