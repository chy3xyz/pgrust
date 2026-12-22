//! Typed atomic storage for the process-wide hook function pointers (`set_*` / probe statics).
//!
//! The hooks are installed once and read from concurrent threads, so they live in atomics. A
//! raw `AtomicPtr<()>` loses the function signature: every load has to `transmute` the pointer back,
//! relying on a comment at each site that the stored callback really has that signature. [`AtomicFn`]
//! keeps the signature in the static's type and is constructible only with a value of that exact
//! `fn` type, so a mismatched setter cannot compile and loads return the typed callback.

use core::marker::PhantomData;
use core::sync::atomic::{AtomicPtr, Ordering};

mod sealed {
    pub trait Sealed {}
}

/// Function pointer types accepted by [`AtomicFn`]. Sealed in this module: only the concrete
/// `fn(...)` signatures listed by the `impl_fn_ptr!` invocation below implement it.
pub(crate) trait FnPtr: sealed::Sealed + Copy {
    /// The pointer bits stored in the atomic.
    fn into_raw(self) -> *mut ();
}

macro_rules! impl_fn_ptr {
    ($($sig:ty),+ $(,)?) => {$(
        impl sealed::Sealed for $sig {}
        impl FnPtr for $sig {
            #[inline]
            fn into_raw(self) -> *mut () {
                self as *mut ()
            }
        }
    )+};
}

// Every hook signature used by mcx (kept in one list so the sealed set is auditable).
impl_fn_ptr!(
    fn(),
    fn(bool),
    fn(u8),
    fn(&str),
    fn(&str, usize),
    fn(usize, i32),
    fn(*const u8) -> bool,
    fn(bool) -> bool,
    fn(bool) -> u64,
    fn(bool, bool, u64) -> u32,
    fn(u64, bool) -> u64,
    fn(&mut dyn FnMut(u32, u64)),
    fn() -> bool,
    fn() -> usize,
    fn() -> u32,
    fn() -> u64,
    fn() -> (u64, u64),
    fn() -> (u64, u64, u64, u64),
    fn() -> (u64, u64, u64, u64, u64),
    fn() -> Option<usize>,
    fn() -> crate::FreeRuns,
    fn() -> crate::CacheCut,
    fn() -> [[u64; 4]; 5],
    fn() -> [Option<u64>; crate::governor::reconcile::TERMS],
    fn(crate::RootWeak),
    fn(crate::SessionCleanupPhase, crate::SessionCleanup),
);

/// An atomic `Option<F>` for a sealed function-pointer type `F`.
///
/// Invariant: the inner pointer is either null or the bits of an `F` value passed to
/// [`AtomicFn::store`] / [`AtomicFn::compare_exchange`]. The only non-null-to-`F` conversion is
/// [`from_raw`], guarded by the sealed trait and a compile-time pointer-size check.
pub(crate) struct AtomicFn<F: FnPtr> {
    raw: AtomicPtr<()>,
    _marker: PhantomData<fn() -> F>,
}

impl<F: FnPtr> AtomicFn<F> {
    pub(crate) const fn new() -> Self {
        AtomicFn {
            raw: AtomicPtr::new(core::ptr::null_mut()),
            _marker: PhantomData,
        }
    }

    #[inline]
    pub(crate) fn store(&self, f: F, order: Ordering) {
        self.raw.store(f.into_raw(), order);
    }

    #[cfg(test)]
    #[inline]
    pub(crate) fn clear(&self, order: Ordering) {
        self.raw.store(core::ptr::null_mut(), order);
    }

    #[inline]
    pub(crate) fn load(&self, order: Ordering) -> Option<F> {
        let p = self.raw.load(order);
        if p.is_null() {
            None
        } else {
            // SAFETY: only `store`/`compare_exchange` publish non-null values, always via
            // `FnPtr::into_raw` from a value of this exact sealed `F`.
            Some(unsafe { from_raw::<F>(p) })
        }
    }

    pub(crate) fn compare_exchange(
        &self,
        current: Option<F>,
        new: F,
        success: Ordering,
        failure: Ordering,
    ) -> Result<(), Option<F>> {
        let cur = current.map_or(core::ptr::null_mut(), FnPtr::into_raw);
        match self
            .raw
            .compare_exchange(cur, new.into_raw(), success, failure)
        {
            Ok(_) => Ok(()),
            Err(actual) if actual.is_null() => Err(None),
            Err(actual) => {
                // SAFETY: the non-null value in the atomic was published by `store`/`compare_exchange`
                // as this same sealed `F`.
                Err(Some(unsafe { from_raw::<F>(actual) }))
            }
        }
    }
}

#[inline]
unsafe fn from_raw<F: FnPtr>(raw: *mut ()) -> F {
    const {
        assert!(core::mem::size_of::<F>() == core::mem::size_of::<*mut ()>());
        assert!(core::mem::align_of::<F>() == core::mem::align_of::<*mut ()>());
    }
    // SAFETY: `F` is one of the sealed `fn(...)` signatures, hence pointer-sized and aligned as
    // `*mut ()`; `raw` carries the bits of a live `F` value produced by `FnPtr::into_raw`.
    unsafe { core::mem::transmute_copy::<*mut (), F>(&raw) }
}

#[cfg(test)]
mod tests {
    use super::*;
    use core::sync::atomic::Ordering::{AcqRel, Acquire, Relaxed, Release};

    fn zero() -> u64 {
        0
    }

    fn seven() -> u64 {
        7
    }

    #[test]
    fn typed_hook_is_empty_until_stored_and_round_trips() {
        let slot: AtomicFn<fn() -> u64> = AtomicFn::new();
        assert!(slot.load(Acquire).is_none());
        slot.store(zero, Release);
        assert_eq!(slot.load(Acquire).map(|f| f()), Some(0));
        slot.store(seven, Release);
        assert_eq!(slot.load(Acquire).map(|f| f()), Some(7));
        assert_eq!(slot.load(Relaxed).map(|f| f()), Some(7));
    }

    #[test]
    fn compare_exchange_reports_current_and_preserves_value() {
        let slot: AtomicFn<fn() -> u64> = AtomicFn::new();
        assert!(slot.compare_exchange(None, zero, AcqRel, Acquire).is_ok());
        assert_eq!(
            slot.compare_exchange(None, seven, AcqRel, Acquire)
                .err()
                .flatten()
                .map(|f| f()),
            Some(0)
        );
        assert_eq!(
            slot.compare_exchange(Some(seven), zero, AcqRel, Acquire)
                .err()
                .flatten()
                .map(|f| f()),
            Some(0)
        );
        assert_eq!(slot.load(Acquire).map(|f| f()), Some(0));
        assert!(slot
            .compare_exchange(Some(zero), seven, AcqRel, Acquire)
            .is_ok());
        assert_eq!(slot.load(Acquire).map(|f| f()), Some(7));
        slot.clear(Release);
        assert!(slot.load(Acquire).is_none());
    }
}
