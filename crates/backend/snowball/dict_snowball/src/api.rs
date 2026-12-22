use core::ffi::c_int;
use core::mem::size_of;

use crate::mem::{palloc0, pfree};
use crate::types::{symbol, SN_env};
use crate::utilities::{create_s, lose_s, replace_s};

/// # Safety
/// Allocates a new Snowball environment; caller owns the returned pointer and
/// must release it with [`SN_close_env`] (or return null on failure).
#[allow(clippy::blocks_in_conditions, non_snake_case)]
pub unsafe fn SN_create_env(S_size: c_int, I_size: c_int) -> *mut SN_env {
    if S_size < 0 || I_size < 0 {
        return core::ptr::null_mut();
    }
    let z: *mut SN_env = palloc0(size_of::<SN_env>()) as *mut SN_env;
    if z.is_null() {
        return core::ptr::null_mut();
    }

    // SAFETY: `z` is a freshly zeroed, uniquely owned `SN_env`. Partial
    // initialization is reclaimed by `SN_close_env`, whose zeroed pointer
    // fields are null and therefore safe to skip/free.
    unsafe {
        (*z).p = create_s();
        if (*z).p.is_null() {
            SN_close_env(z, S_size);
            return core::ptr::null_mut();
        }
        if S_size != 0 {
            (*z).S = palloc0((S_size as usize).wrapping_mul(size_of::<*mut symbol>()))
                as *mut *mut symbol;
            if (*z).S.is_null() {
                SN_close_env(z, S_size);
                return core::ptr::null_mut();
            }
            let mut i: c_int = 0;
            while i < S_size {
                *(*z).S.offset(i as isize) = create_s();
                if (*(*z).S.offset(i as isize)).is_null() {
                    SN_close_env(z, S_size);
                    return core::ptr::null_mut();
                }
                i += 1;
            }
        }
        if I_size != 0 {
            (*z).I = palloc0((I_size as usize).wrapping_mul(size_of::<c_int>())) as *mut c_int;
            if (*z).I.is_null() {
                SN_close_env(z, S_size);
                return core::ptr::null_mut();
            }
        }
    }

    z
}

/// # Safety
/// `z` must be null or a live environment returned by [`SN_create_env`] with
/// `S_size` matching the value passed there; the environment is freed and
/// must not be used again.
#[allow(non_snake_case)]
pub unsafe fn SN_close_env(z: *mut SN_env, S_size: c_int) {
    if z.is_null() {
        return;
    }
    // SAFETY: `z` and its buffers were allocated by this module and are
    // released exactly once here.
    unsafe {
        if !(*z).S.is_null() {
            let mut i: c_int = 0;
            while i < S_size {
                lose_s(*(*z).S.offset(i as isize));
                i += 1;
            }
            pfree((*z).S as *mut core::ffi::c_void);
        }
        pfree((*z).I as *mut core::ffi::c_void);
        if !(*z).p.is_null() {
            lose_s((*z).p);
        }
        pfree(z as *mut core::ffi::c_void);
    }
}

/// # Safety
/// `z` must be a live environment returned by [`SN_create_env`]; `s` must
/// point to `size` readable symbols when `size > 0`.
#[allow(non_snake_case)]
pub unsafe fn SN_set_current(z: *mut SN_env, size: c_int, s: *const symbol) -> c_int {
    // SAFETY: caller supplies a live environment and readable input buffer.
    unsafe {
        let err = replace_s(z, 0, (*z).l, size, s, core::ptr::null_mut());
        (*z).c = 0;
        err
    }
}
