use core::ffi::{c_int, c_uchar, c_void};
use core::mem::size_of;

use crate::mem::{palloc, pfree, repalloc};
use crate::types::{among, symbol, SN_env};

pub const HEAD: usize = 2usize.wrapping_mul(size_of::<c_int>());
pub const CREATE_SIZE: c_int = 1;

/// Compare two equal-length symbol slices lexicographically as byte values.
///
/// This is safe because both operands are ordinary Rust slices; callers only
/// construct them from validated Snowball string/table spans.
#[inline]
fn sym_cmp(a: &[symbol], b: &[symbol]) -> c_int {
    for (&x, &y) in a.iter().zip(b) {
        let d = x as c_int - y as c_int;
        if d != 0 {
            return d;
        }
    }
    0
}

/// Allocate a Snowball string buffer of the default size.
///
/// The returned buffer is owned by the Snowball runtime and must be released
/// with [`lose_s`]. Returns null on allocation failure.
pub fn create_s() -> *mut symbol {
    let mem: *mut c_void =
        palloc(HEAD.wrapping_add(((CREATE_SIZE + 1) as usize).wrapping_mul(size_of::<symbol>())));
    if mem.is_null() {
        return core::ptr::null_mut();
    }
    // SAFETY: `palloc` returned `HEAD + (CREATE_SIZE + 1) * sizeof(symbol)`
    // bytes; the returned pointer is `HEAD` bytes in, so the two capacity /
    // length ints immediately before it are in bounds and aligned.
    unsafe {
        let p = (mem as *mut core::ffi::c_char).add(HEAD) as *mut symbol;
        *(p as *mut c_int).offset(-2) = CREATE_SIZE;
        *(p as *mut c_int).offset(-1) = 0;
        p
    }
}

/// # Safety
/// `p` must be null or a live Snowball string buffer returned by
/// [`create_s`], `slice_to`, `assign_to`, or `increase_size`, and it must not
/// be used again after this call.
pub unsafe fn lose_s(p: *mut symbol) {
    if p.is_null() {
        return;
    }
    pfree((p as *mut core::ffi::c_char).sub(HEAD) as *mut c_void);
}

/// # Safety
/// `p` must point to at least `limit` readable symbols.
pub unsafe fn skip_utf8(p: *const symbol, mut c: c_int, limit: c_int, mut n: c_int) -> c_int {
    let mut b: c_int;
    if n < 0 {
        return -1;
    }
    while n > 0 {
        if c >= limit {
            return -1;
        }
        let fresh = c;
        c += 1;
        b = *p.offset(fresh as isize) as c_int;
        if b >= 0xc0 {
            while c < limit {
                b = *p.offset(c as isize) as c_int;
                if !(0x80..0xc0).contains(&b) {
                    break;
                }
                c += 1;
            }
        }
        n -= 1;
    }
    c
}

/// # Safety
/// `p` must point to at least `limit` readable symbols.
pub unsafe fn skip_b_utf8(p: *const symbol, mut c: c_int, limit: c_int, mut n: c_int) -> c_int {
    let mut b: c_int;
    if n < 0 {
        return -1;
    }
    while n > 0 {
        if c <= limit {
            return -1;
        }
        c -= 1;
        b = *p.offset(c as isize) as c_int;
        if b >= 0x80 {
            while c > limit {
                b = *p.offset(c as isize) as c_int;
                if b >= 0xc0 {
                    break;
                }
                c -= 1;
            }
        }
        n -= 1;
    }
    c
}

/// Decode one UTF-8 code point starting at `c` from the bounded symbol slice
/// `p`, with `l` the logical string length. Returns `(width, codepoint)`;
/// width 0 means `c` is at the end of the string.
fn get_utf8(p: &[symbol], mut c: c_int, l: c_int) -> (c_int, c_int) {
    if c >= l {
        return (0, 0);
    }
    let b0: c_int = p[c as usize] as c_int;
    c += 1;
    if b0 < 0xc0 || c == l {
        return (1, b0);
    }
    let b1: c_int = p[c as usize] as c_int & 0x3f;
    c += 1;
    if b0 < 0xe0 || c == l {
        return (2, (b0 & 0x1f) << 6 | b1);
    }
    let b2: c_int = p[c as usize] as c_int & 0x3f;
    c += 1;
    if b0 < 0xf0 || c == l {
        return (3, (b0 & 0xf) << 12 | b1 << 6 | b2);
    }
    let ch = (b0 & 0x7) << 18 | b1 << 12 | b2 << 6 | p[c as usize] as c_int & 0x3f;
    (4, ch)
}

/// Decode one UTF-8 code point ending just before `c`, bounded below by `lb`.
/// Returns `(width, codepoint)`; width 0 means `c <= lb`.
fn get_b_utf8(p: &[symbol], mut c: c_int, lb: c_int) -> (c_int, c_int) {
    if c <= lb {
        return (0, 0);
    }
    c -= 1;
    let b0: c_int = p[c as usize] as c_int;
    if b0 < 0x80 || c == lb {
        return (1, b0);
    }
    let mut a: c_int = b0 & 0x3f;
    c -= 1;
    let b1: c_int = p[c as usize] as c_int;
    if b1 >= 0xc0 || c == lb {
        return (2, (b1 & 0x1f) << 6 | a);
    }
    a |= (b1 & 0x3f) << 6;
    c -= 1;
    let b2: c_int = p[c as usize] as c_int;
    if b2 >= 0xe0 || c == lb {
        return (3, (b2 & 0xf) << 12 | a);
    }
    c -= 1;
    let b3: c_int = p[c as usize] as c_int;
    let ch = (b3 & 0x7) << 18 | (b2 & 0x3f) << 12 | a;
    (4, ch)
}

/// # Safety
/// `s` must point to a Snowball grouping bit table covering the inclusive
/// character range `min..=max` used by the caller's generated automaton.
#[inline]
unsafe fn in_grouping_mask(s: *const c_uchar, ch: c_int, min: c_int, max: c_int) -> bool {
    if ch > max {
        return false;
    }
    let shifted = ch - min;
    if shifted < 0 {
        return false;
    }
    (*s.offset((shifted >> 3) as isize) as c_int & (0x1 << (shifted & 0x7))) != 0
}

/// # Safety
/// `z` must be a live Snowball environment with `p` pointing to at least `l`
/// symbols, and `s` must be a valid grouping table for `min..=max`.
pub unsafe fn in_grouping_U(
    z: *mut SN_env,
    s: *const c_uchar,
    min: c_int,
    max: c_int,
    repeat: c_int,
) -> c_int {
    loop {
        if (*z).l <= 0 {
            return -1;
        }
        let p = core::slice::from_raw_parts((*z).p, (*z).l as usize);
        let (w, ch) = get_utf8(p, (*z).c, (*z).l);
        if w == 0 {
            return -1;
        }
        if !in_grouping_mask(s, ch, min, max) {
            return w;
        }
        (*z).c += w;
        if repeat == 0 {
            break;
        }
    }
    0
}

/// # Safety
/// As [`in_grouping_U`].
pub unsafe fn in_grouping_b_U(
    z: *mut SN_env,
    s: *const c_uchar,
    min: c_int,
    max: c_int,
    repeat: c_int,
) -> c_int {
    loop {
        if (*z).l <= 0 {
            return -1;
        }
        let p = core::slice::from_raw_parts((*z).p, (*z).l as usize);
        let (w, ch) = get_b_utf8(p, (*z).c, (*z).lb);
        if w == 0 {
            return -1;
        }
        if !in_grouping_mask(s, ch, min, max) {
            return w;
        }
        (*z).c -= w;
        if repeat == 0 {
            break;
        }
    }
    0
}

/// # Safety
/// As [`in_grouping_U`].
pub unsafe fn out_grouping_U(
    z: *mut SN_env,
    s: *const c_uchar,
    min: c_int,
    max: c_int,
    repeat: c_int,
) -> c_int {
    loop {
        if (*z).l <= 0 {
            return -1;
        }
        let p = core::slice::from_raw_parts((*z).p, (*z).l as usize);
        let (w, ch) = get_utf8(p, (*z).c, (*z).l);
        if w == 0 {
            return -1;
        }
        if in_grouping_mask(s, ch, min, max) {
            return w;
        }
        (*z).c += w;
        if repeat == 0 {
            break;
        }
    }
    0
}

/// # Safety
/// As [`in_grouping_U`].
pub unsafe fn out_grouping_b_U(
    z: *mut SN_env,
    s: *const c_uchar,
    min: c_int,
    max: c_int,
    repeat: c_int,
) -> c_int {
    loop {
        if (*z).l <= 0 {
            return -1;
        }
        let p = core::slice::from_raw_parts((*z).p, (*z).l as usize);
        let (w, ch) = get_b_utf8(p, (*z).c, (*z).lb);
        if w == 0 {
            return -1;
        }
        if in_grouping_mask(s, ch, min, max) {
            return w;
        }
        (*z).c -= w;
        if repeat == 0 {
            break;
        }
    }
    0
}

/// # Safety
/// `z` must be a live Snowball environment with `p` pointing to at least `l`
/// symbols, and `s` must be a valid grouping table for `min..=max`.
pub unsafe fn in_grouping(
    z: *mut SN_env,
    s: *const c_uchar,
    min: c_int,
    max: c_int,
    repeat: c_int,
) -> c_int {
    loop {
        if (*z).c >= (*z).l {
            return -1;
        }
        let ch = *(*z).p.offset((*z).c as isize) as c_int;
        if !in_grouping_mask(s, ch, min, max) {
            return 1;
        }
        (*z).c += 1;
        if repeat == 0 {
            break;
        }
    }
    0
}

/// # Safety
/// As [`in_grouping`].
pub unsafe fn in_grouping_b(
    z: *mut SN_env,
    s: *const c_uchar,
    min: c_int,
    max: c_int,
    repeat: c_int,
) -> c_int {
    loop {
        if (*z).c <= (*z).lb {
            return -1;
        }
        let ch = *(*z).p.offset(((*z).c - 1) as isize) as c_int;
        if !in_grouping_mask(s, ch, min, max) {
            return 1;
        }
        (*z).c -= 1;
        if repeat == 0 {
            break;
        }
    }
    0
}

/// # Safety
/// As [`in_grouping`].
pub unsafe fn out_grouping(
    z: *mut SN_env,
    s: *const c_uchar,
    min: c_int,
    max: c_int,
    repeat: c_int,
) -> c_int {
    loop {
        if (*z).c >= (*z).l {
            return -1;
        }
        let ch = *(*z).p.offset((*z).c as isize) as c_int;
        if in_grouping_mask(s, ch, min, max) {
            return 1;
        }
        (*z).c += 1;
        if repeat == 0 {
            break;
        }
    }
    0
}

/// # Safety
/// As [`in_grouping`].
pub unsafe fn out_grouping_b(
    z: *mut SN_env,
    s: *const c_uchar,
    min: c_int,
    max: c_int,
    repeat: c_int,
) -> c_int {
    loop {
        if (*z).c <= (*z).lb {
            return -1;
        }
        let ch = *(*z).p.offset(((*z).c - 1) as isize) as c_int;
        if in_grouping_mask(s, ch, min, max) {
            return 1;
        }
        (*z).c -= 1;
        if repeat == 0 {
            break;
        }
    }
    0
}

/// # Safety
/// `z` must be a live Snowball environment with `p` pointing to at least `l`
/// symbols; `s` must point to `s_size` readable symbols when `s_size > 0`.
pub unsafe fn eq_s(z: *mut SN_env, s_size: c_int, s: *const symbol) -> c_int {
    let available = (*z).l - (*z).c;
    if s_size < 0 || available < s_size {
        return 0;
    }
    if s_size != 0 {
        let left = core::slice::from_raw_parts((*z).p.offset((*z).c as isize), s_size as usize);
        let right = core::slice::from_raw_parts(s, s_size as usize);
        if sym_cmp(left, right) != 0 {
            return 0;
        }
        (*z).c += s_size;
    }
    1
}

/// # Safety
/// As [`eq_s`].
pub unsafe fn eq_s_b(z: *mut SN_env, s_size: c_int, s: *const symbol) -> c_int {
    let available = (*z).c - (*z).lb;
    if s_size < 0 || available < s_size {
        return 0;
    }
    if s_size != 0 {
        let left = core::slice::from_raw_parts(
            (*z).p.offset((*z).c as isize).offset(-(s_size as isize)),
            s_size as usize,
        );
        let right = core::slice::from_raw_parts(s, s_size as usize);
        if sym_cmp(left, right) != 0 {
            return 0;
        }
        (*z).c -= s_size;
    }
    1
}

/// # Safety
/// `z` must be a live Snowball environment; `p` must be a live Snowball string
/// buffer with a readable length header immediately before it.
pub unsafe fn eq_v(z: *mut SN_env, p: *const symbol) -> c_int {
    eq_s(z, *(p as *mut c_int).offset(-1), p)
}

/// # Safety
/// As [`eq_v`].
pub unsafe fn eq_v_b(z: *mut SN_env, p: *const symbol) -> c_int {
    eq_s_b(z, *(p as *mut c_int).offset(-1), p)
}

/// # Safety
/// `z` must be a live Snowball environment with `p` pointing to at least `l`
/// symbols; `v` must point to `v_size` valid `among` entries whose string and
/// substring tables are well-formed and whose function pointers (if any)
/// accept `z`.
pub unsafe fn find_among(z: *mut SN_env, v: *const among, v_size: c_int) -> c_int {
    let mut i: c_int = 0;
    let mut j: c_int = v_size;
    let c: c_int = (*z).c;
    let l: c_int = (*z).l;
    let q: *const symbol = (*z).p.offset(c as isize);
    let mut common_i: c_int = 0;
    let mut common_j: c_int = 0;
    let mut first_key_inspected: c_int = 0;
    loop {
        let k: c_int = i + ((j - i) >> 1);
        let mut diff: c_int = 0;
        let mut common: c_int = if common_i < common_j {
            common_i
        } else {
            common_j
        };
        let w = v.offset(k as isize);
        let mut i2: c_int = common;
        while i2 < (*w).s_size {
            if c + common == l {
                diff = -1;
                break;
            } else {
                diff = *q.offset(common as isize) as c_int - *(*w).s.offset(i2 as isize) as c_int;
                if diff != 0 {
                    break;
                }
                common += 1;
                i2 += 1;
            }
        }
        if diff < 0 {
            j = k;
            common_j = common;
        } else {
            i = k;
            common_i = common;
        }
        if j - i <= 1 {
            if i > 0 {
                break;
            }
            if j == i {
                break;
            }
            if first_key_inspected != 0 {
                break;
            }
            first_key_inspected = 1;
        }
    }
    loop {
        let w = v.offset(i as isize);
        let w_size = (*w).s_size;
        let w_result = (*w).result;
        let w_substring = (*w).substring_i;
        let w_function = (*w).function;
        if common_i >= w_size {
            (*z).c = c + w_size;
            match w_function {
                None => return w_result,
                Some(f) => {
                    let res = f(z);
                    (*z).c = c + w_size;
                    if res != 0 {
                        return w_result;
                    }
                }
            }
        }
        i = w_substring;
        if i < 0 {
            return 0;
        }
    }
}

/// # Safety
/// As [`find_among`]; `z.c` must be within `z.lb..=z.l`.
pub unsafe fn find_among_b(z: *mut SN_env, v: *const among, v_size: c_int) -> c_int {
    let mut i: c_int = 0;
    let mut j: c_int = v_size;
    let c: c_int = (*z).c;
    let lb: c_int = (*z).lb;
    let q: *const symbol = (*z).p.offset(c as isize).offset(-1);
    let mut common_i: c_int = 0;
    let mut common_j: c_int = 0;
    let mut first_key_inspected: c_int = 0;
    loop {
        let k: c_int = i + ((j - i) >> 1);
        let mut diff: c_int = 0;
        let mut common: c_int = if common_i < common_j {
            common_i
        } else {
            common_j
        };
        let w = v.offset(k as isize);
        let mut i2: c_int = (*w).s_size - 1 - common;
        while i2 >= 0 {
            if c - common == lb {
                diff = -1;
                break;
            } else {
                diff = *q.offset(-common as isize) as c_int - *(*w).s.offset(i2 as isize) as c_int;
                if diff != 0 {
                    break;
                }
                common += 1;
                i2 -= 1;
            }
        }
        if diff < 0 {
            j = k;
            common_j = common;
        } else {
            i = k;
            common_i = common;
        }
        if j - i <= 1 {
            if i > 0 {
                break;
            }
            if j == i {
                break;
            }
            if first_key_inspected != 0 {
                break;
            }
            first_key_inspected = 1;
        }
    }
    loop {
        let w = v.offset(i as isize);
        let w_size = (*w).s_size;
        let w_result = (*w).result;
        let w_substring = (*w).substring_i;
        let w_function = (*w).function;
        if common_i >= w_size {
            (*z).c = c - w_size;
            match w_function {
                None => return w_result,
                Some(f) => {
                    let res = f(z);
                    (*z).c = c - w_size;
                    if res != 0 {
                        return w_result;
                    }
                }
            }
        }
        i = w_substring;
        if i < 0 {
            return 0;
        }
    }
}

/// # Safety
/// `p` must be a live Snowball string buffer whose length/capacity header
/// immediately before `p` is readable and `n` must not overflow the capacity
/// growth computation.
unsafe fn increase_size(p: *mut symbol, n: c_int) -> *mut symbol {
    let new_size: c_int = n + 20;
    let mem: *mut c_void = repalloc(
        (p as *mut core::ffi::c_char).sub(HEAD) as *mut c_void,
        HEAD.wrapping_add(((new_size + 1) as usize).wrapping_mul(size_of::<symbol>())),
    );
    if mem.is_null() {
        lose_s(p);
        return core::ptr::null_mut();
    }
    let q = (mem as *mut core::ffi::c_char).add(HEAD) as *mut symbol;
    *(q as *mut c_int).offset(-2) = new_size;
    q
}

/// # Safety
/// `z` must be a live Snowball environment with valid string/slice bounds
/// (`0 <= bra <= ket <= l` and `p` allocated to hold `l` symbols); `s` must
/// point to `s_size` readable symbols when `s_size > 0`; `adjptr` must be null
/// or valid for one `c_int` write.
pub unsafe fn replace_s(
    z: *mut SN_env,
    c_bra: c_int,
    c_ket: c_int,
    s_size: c_int,
    s: *const symbol,
    adjptr: *mut c_int,
) -> c_int {
    if (*z).p.is_null() {
        (*z).p = create_s();
        if (*z).p.is_null() {
            return -1;
        }
    }
    let adjustment: c_int = s_size - (c_ket - c_bra);
    let len: c_int = *((*z).p as *mut c_int).offset(-1);
    if adjustment != 0 {
        if adjustment + len > *((*z).p as *mut c_int).offset(-2) {
            (*z).p = increase_size((*z).p, adjustment + len);
            if (*z).p.is_null() {
                return -1;
            }
        }
        core::ptr::copy(
            (*z).p.offset(c_ket as isize) as *const symbol,
            (*z).p.offset(c_ket as isize).offset(adjustment as isize),
            (len - c_ket) as usize,
        );
        *((*z).p as *mut c_int).offset(-1) = adjustment + len;
        (*z).l += adjustment;
        if (*z).c >= c_ket {
            (*z).c += adjustment;
        } else if (*z).c > c_bra {
            (*z).c = c_bra;
        }
    }
    if s_size != 0 {
        core::ptr::copy(s, (*z).p.offset(c_bra as isize), s_size as usize);
    }
    if !adjptr.is_null() {
        *adjptr = adjustment;
    }
    0
}

/// # Safety
/// `z` must be a live Snowball environment.
unsafe fn slice_check(z: *mut SN_env) -> c_int {
    if (*z).bra < 0
        || (*z).bra > (*z).ket
        || (*z).ket > (*z).l
        || (*z).p.is_null()
        || (*z).l > *((*z).p as *mut c_int).offset(-1)
    {
        return -1;
    }
    0
}

/// # Safety
/// `z` must be a live Snowball environment and `s` must point to `s_size`
/// readable symbols when `s_size > 0`.
pub unsafe fn slice_from_s(z: *mut SN_env, s_size: c_int, s: *const symbol) -> c_int {
    if slice_check(z) != 0 {
        return -1;
    }
    replace_s(z, (*z).bra, (*z).ket, s_size, s, core::ptr::null_mut())
}

/// # Safety
/// `z` must be a live Snowball environment and `p` must be a live Snowball
/// string buffer with a readable length header immediately before it.
pub unsafe fn slice_from_v(z: *mut SN_env, p: *const symbol) -> c_int {
    slice_from_s(z, *(p as *mut c_int).offset(-1), p)
}

/// # Safety
/// `z` must be a live Snowball environment with a valid current slice.
pub unsafe fn slice_del(z: *mut SN_env) -> c_int {
    slice_from_s(z, 0, core::ptr::null())
}

/// # Safety
/// `z` must be a live Snowball environment with `bra`/`ket` within `z.l`, and
/// `s` must point to `s_size` readable symbols when `s_size > 0`.
pub unsafe fn insert_s(
    z: *mut SN_env,
    bra: c_int,
    ket: c_int,
    s_size: c_int,
    s: *const symbol,
) -> c_int {
    let mut adjustment: c_int = 0;
    if replace_s(z, bra, ket, s_size, s, &mut adjustment) != 0 {
        return -1;
    }
    if bra <= (*z).bra {
        (*z).bra += adjustment;
    }
    if bra <= (*z).ket {
        (*z).ket += adjustment;
    }
    0
}

/// # Safety
/// As [`insert_s`], with `p` a live Snowball string buffer.
pub unsafe fn insert_v(z: *mut SN_env, bra: c_int, ket: c_int, p: *const symbol) -> c_int {
    insert_s(z, bra, ket, *(p as *mut c_int).offset(-1), p)
}

/// # Safety
/// `z` must be a live Snowball environment with a valid current slice; `p`
/// must be null or a live Snowball string buffer.
pub unsafe fn slice_to(z: *mut SN_env, mut p: *mut symbol) -> *mut symbol {
    if slice_check(z) != 0 {
        lose_s(p);
        return core::ptr::null_mut();
    }
    let len: c_int = (*z).ket - (*z).bra;
    if *(p as *mut c_int).offset(-2) < len {
        p = increase_size(p, len);
        if p.is_null() {
            return core::ptr::null_mut();
        }
    }
    core::ptr::copy_nonoverlapping((*z).p.offset((*z).bra as isize), p, len as usize);
    *(p as *mut c_int).offset(-1) = len;
    p
}

/// # Safety
/// `z` must be a live Snowball environment with `p` pointing to at least `l`
/// symbols; `p` (the destination) must be a live Snowball string buffer.
pub unsafe fn assign_to(z: *mut SN_env, mut p: *mut symbol) -> *mut symbol {
    let len: c_int = (*z).l;
    if *(p as *mut c_int).offset(-2) < len {
        p = increase_size(p, len);
        if p.is_null() {
            return core::ptr::null_mut();
        }
    }
    core::ptr::copy_nonoverlapping((*z).p, p, len as usize);
    *(p as *mut c_int).offset(-1) = len;
    p
}

/// # Safety
/// `p` must be a live Snowball string buffer whose length header immediately
/// before it is readable.
pub unsafe fn len_utf8(mut p: *const symbol) -> c_int {
    let mut size: c_int = *(p as *mut c_int).offset(-1);
    let mut len: c_int = 0;
    loop {
        let fresh = size;
        size -= 1;
        if fresh == 0 {
            break;
        }
        let b: symbol = *p;
        p = p.offset(1);
        if b as c_int >= 0xc0 || (b as c_int) < 0x80 {
            len += 1;
        }
    }
    len
}

#[cfg(test)]
mod unit_tests {
    use super::*;

    #[test]
    fn utf8_decode_forward_and_backward() {
        let s: &[symbol] = b"a\xc3\xa9\xe2\x82\xac\xf0\x9f\x98\x80";
        let n = s.len() as c_int;
        assert_eq!(get_utf8(s, 0, n), (1, 0x61));
        assert_eq!(get_utf8(s, 1, n), (2, 0xe9));
        assert_eq!(get_utf8(s, 3, n), (3, 0x20ac));
        assert_eq!(get_utf8(s, 6, n), (4, 0x1f600));
        assert_eq!(get_utf8(s, n, n), (0, 0));

        assert_eq!(get_b_utf8(s, n, 0), (4, 0x1f600));
        assert_eq!(get_b_utf8(s, 6, 0), (3, 0x20ac));
        assert_eq!(get_b_utf8(s, 3, 0), (2, 0xe9));
        assert_eq!(get_b_utf8(s, 1, 0), (1, 0x61));
        assert_eq!(get_b_utf8(s, 0, 0), (0, 0));

        // A lead byte cut off by the logical length is returned as width 1,
        // matching the original Snowball runtime's `c == l` early exits.
        let truncated: &[symbol] = b"\xc3";
        assert_eq!(get_utf8(truncated, 0, 1), (1, 0xc3));
        assert_eq!(get_b_utf8(truncated, 1, 0), (1, 0xc3));
    }

    #[test]
    fn grouping_mask_edges() {
        // Bit table for characters 0..=7: bits 0 and 2 set.
        let bits = [0b0000_0101u8];
        let s = bits.as_ptr();
        // SAFETY: `bits` covers the inclusive character range 0..=7 used here.
        unsafe {
            assert!(in_grouping_mask(s, 0, 0, 7));
            assert!(!in_grouping_mask(s, 1, 0, 7));
            assert!(in_grouping_mask(s, 2, 0, 7));
            assert!(!in_grouping_mask(s, 8, 0, 7));
            assert!(!in_grouping_mask(s, 0, 1, 7));
        }
    }

    #[test]
    fn sym_cmp_orders_bytes() {
        assert_eq!(sym_cmp(&[1, 2, 3], &[1, 2, 3]), 0);
        assert!(sym_cmp(&[1, 2, 3], &[1, 2, 4]) < 0);
        assert!(sym_cmp(&[2], &[1]) > 0);
    }
}
