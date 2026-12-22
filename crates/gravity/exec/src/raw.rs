//! The crate root's unsafe step: the admit context's handle for the backend's lifetime (`Backend::admit_mcx`).
#![allow(unsafe_code)]
use crate::Backend;

/// The embedded `Plan` of a plan-tree node. `Node::as_plan` omits `WindowAgg` from
/// `types_nodes`' plan-tag list (its `NodeVariant` is registered, the `Plan` prefix
/// matches `WindowAgg::plan`), so every exec plan walk reads the base through this
/// helper until that registry lists it (`crates/_support/types/nodes/src/variants.rs`).
pub(crate) fn plan_of<'p>(
    n: types_nodes::Node<'p>,
) -> Option<&'p types_nodes::plannodes::Plan<'p>> {
    n.as_plan().or_else(|| n.as_window_agg().map(|w| &w.plan))
}

impl Backend {
    pub fn admit_mcx(&self) -> mcx::Mcx<'static> {
        // SAFETY: the admit context lives with the backend state and the admissions placed in it (`Admitted::keep`), dropped after
        unsafe { self.admit_ctx.held() }
    }
}

/// Memory step 3b: the executable's GNU build id (its `NT_GNU_BUILD_ID` note, up to 32 bytes) and its length; `None`
/// without one. Read from the executable's loaded program headers (the auxiliary vector's `AT_PHDR` / `AT_PHNUM`), never
/// from the file.
#[cfg(all(target_os = "linux", target_pointer_width = "64"))]
pub(crate) fn build_id() -> Option<([u8; 32], usize)> {
    const NT_GNU_BUILD_ID: u32 = 3;
    // SAFETY: getauxval reads the process's auxiliary vector and nothing else.
    let (at, n) = unsafe {
        (
            libc::getauxval(libc::AT_PHDR) as usize,
            libc::getauxval(libc::AT_PHNUM) as usize,
        )
    };
    if at == 0 || n == 0 {
        return None;
    }
    // SAFETY: AT_PHDR is the address of the executable's `AT_PHNUM` program headers, mapped for the process's life.
    let phs = unsafe { core::slice::from_raw_parts(at as *const libc::Elf64_Phdr, n) };
    // the load bias: where the headers are against the address PT_PHDR names (none: a fixed-address executable, bias 0)
    let bias = phs
        .iter()
        .find(|p| p.p_type == libc::PT_PHDR)
        .map_or(0, |p| at.wrapping_sub(p.p_vaddr as usize));
    for ph in phs.iter().filter(|p| p.p_type == libc::PT_NOTE) {
        // SAFETY: a PT_NOTE segment is mapped readable for its `p_memsz` bytes at the bias past its `p_vaddr`.
        let seg = unsafe {
            core::slice::from_raw_parts(
                bias.wrapping_add(ph.p_vaddr as usize) as *const u8,
                ph.p_memsz as usize,
            )
        };
        let word = |at: usize| {
            u32::from_ne_bytes([seg[at], seg[at + 1], seg[at + 2], seg[at + 3]]) as usize
        };
        let mut p = 0;
        while p + 12 <= seg.len() {
            let (namesz, descsz, kind) = (word(p), word(p + 4), word(p + 8) as u32);
            let (name, desc) = (p + 12, p + 12 + namesz.next_multiple_of(4));
            if desc + descsz > seg.len() {
                break;
            }
            if kind == NT_GNU_BUILD_ID && namesz == 4 && &seg[name..name + 4] == b"GNU\0" {
                let n = descsz.min(32);
                let mut id = [0u8; 32];
                id[..n].copy_from_slice(&seg[desc..desc + n]);
                return (n > 0).then_some((id, n));
            }
            p = desc + descsz.next_multiple_of(4);
        }
    }
    None
}

#[cfg(not(all(target_os = "linux", target_pointer_width = "64")))]
pub(crate) fn build_id() -> Option<([u8; 32], usize)> {
    None
}

// ---- Audited raw-boundary helpers (the convention of `gravity_kernels::view` and execexpr) ----
//
// The executor's protocols hold raw pointers into live regions, cells and context blocks whose extent and
// ownership are fixed by the ABI contract. These helpers keep each unsafe primitive at one audited boundary so
// leaf helpers over those pointers can be ordinary safe functions with the caller contract named here.

/// Read `T` through a live initialized readable `ptr` (caller contract: aligned, initialized, readable).
#[inline(always)]
pub(crate) fn read<T: Copy>(ptr: *const T) -> T {
    // SAFETY: caller contract above.
    unsafe { core::ptr::read(ptr) }
}

/// Write `value` through a live writable `ptr` (caller contract: aligned, writable, sole access).
#[inline(always)]
pub(crate) fn write<T>(ptr: *mut T, value: T) {
    // SAFETY: caller contract above.
    unsafe { core::ptr::write(ptr, value) }
}

/// Read an unaligned `T` through a live readable `ptr` (caller contract: initialized readable range).
#[inline(always)]
pub(crate) fn read_unaligned<T: Copy>(ptr: *const T) -> T {
    // SAFETY: caller contract above.
    unsafe { core::ptr::read_unaligned(ptr) }
}

/// Write an unaligned `T` through a live writable `ptr` (caller contract: writable range, sole writer).
#[inline(always)]
pub(crate) fn write_unaligned<T>(ptr: *mut T, value: T) {
    // SAFETY: caller contract above.
    unsafe { core::ptr::write_unaligned(ptr, value) }
}

/// Borrow `len` live readable bytes at `ptr` (caller contract: readable range for the borrow).
#[inline(always)]
pub(crate) fn slice_at<'a>(ptr: *const u8, len: usize) -> &'a [u8] {
    if len == 0 {
        return &[];
    }
    // SAFETY: caller contract above.
    unsafe { core::slice::from_raw_parts(ptr, len) }
}

/// Borrow `len` live readable `T`s at `ptr` (caller contract: readable initialized range for the borrow).
#[inline(always)]
pub(crate) fn slice_of<'a, T>(ptr: *const T, len: usize) -> &'a [T] {
    if len == 0 {
        return &[];
    }
    // SAFETY: caller contract above.
    unsafe { core::slice::from_raw_parts(ptr, len) }
}

/// Borrow a live `T` at `ptr` (caller contract: readable initialized `T` for the borrow).
#[inline(always)]
pub(crate) fn ref_at<'a, T: ?Sized>(ptr: *const T) -> &'a T {
    // SAFETY: caller contract above.
    unsafe { &*ptr }
}

/// Borrow a live writable `T` at `ptr` (caller contract: writable initialized `T`, sole access).
#[inline(always)]
pub(crate) fn mut_at<'a, T: ?Sized>(ptr: *mut T) -> &'a mut T {
    // SAFETY: caller contract above.
    unsafe { &mut *ptr }
}

/// Copy `len` bytes between disjoint live regions (caller contract: readable source, writable destination).
#[inline(always)]
pub(crate) fn copy_nonoverlapping(src: *const u8, dst: *mut u8, len: usize) {
    if len == 0 {
        return;
    }
    // SAFETY: caller contract above.
    unsafe { core::ptr::copy_nonoverlapping(src, dst, len) }
}

/// Zero `len` live writable bytes at `ptr` (caller contract: writable range).
#[inline(always)]
pub(crate) fn zero(ptr: *mut u8, len: usize) {
    // SAFETY: caller contract above.
    unsafe { core::ptr::write_bytes(ptr, 0, len) }
}

/// The bytes of a live NUL-terminated byte string at `ptr` (caller contract: readable NUL-terminated bytes).
#[inline(always)]
pub(crate) fn cstr_bytes<'a>(ptr: *const u8) -> &'a [u8] {
    if ptr.is_null() {
        return &[];
    }
    // SAFETY: caller contract above.
    unsafe { core::ffi::CStr::from_ptr(ptr.cast::<core::ffi::c_char>()).to_bytes() }
}

/// The `table_kind` byte of a live breaker region (caller contract: live region header).
#[inline(always)]
pub(crate) fn table_kind(ptr: *const u8) -> u8 {
    // SAFETY: caller contract above.
    unsafe { gravity_abi::breaker::table_kind(ptr) }
}

/// The `Head::magic` word at an object handle's address (caller contract: a non-null handle word, readable head).
#[inline(always)]
pub(crate) fn head_magic(ptr: *const u8) -> u64 {
    read(ptr.cast::<u64>())
}

/// The `index`-th handle word in the bound context `ctx`'s params (caller contract: `ctx` bound, `index` in range).
#[inline(always)]
pub(crate) fn ctx_param(ctx: *mut gravity_abi::Ctx, index: usize) -> u64 {
    // SAFETY: caller contract above; the params pointer is the bound context's header word.
    unsafe {
        let params = *(ctx as *const u8)
            .wrapping_add(gravity_abi::ctx::hdr::PARAMS)
            .cast::<*const u64>();
        *params.wrapping_add(index)
    }
}

/// The frame-words pointer of site `site` in the bound context `ctx` (caller contract: `ctx` bound, site live).
#[inline(always)]
pub(crate) fn ctx_site_keys(ctx: *mut gravity_abi::Ctx, site: usize) -> *const u64 {
    // SAFETY: caller contract above; the site block's KEYS word holds its frame-words pointer.
    unsafe {
        *(ctx as *const u8)
            .wrapping_add(gravity_abi::ctx::site_off(site) + gravity_abi::site::site::KEYS)
            .cast::<*const u64>()
    }
}

/// The runner's published frame for one call inside the runner's own call (caller contract: the frame is published on
/// this thread and nothing else uses it meanwhile).
#[inline(always)]
pub(crate) fn frame_on_demand(
    frame: &mut gravity_driver::Frame,
) -> &mut (dyn gravity_driver::OnDemand + 'static) {
    // SAFETY: caller contract above.
    unsafe { frame.as_mut() }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn raw_helpers_round_trip_words_and_copy_bytes() {
        let mut words = [0u64; 2];
        write(words.as_mut_ptr(), 0x1122_3344_5566_7788);
        assert_eq!(read(words.as_ptr()), 0x1122_3344_5566_7788);
        write_unaligned(words.as_mut_ptr().cast::<u32>(), 7u32);
        assert_eq!(head_magic(words.as_ptr().cast::<u8>()) & 0xffff_ffff, 7);

        let src = [1u8, 2, 3, 4, 5];
        let mut dst = [0u8; 5];
        copy_nonoverlapping(src.as_ptr(), dst.as_mut_ptr(), src.len());
        assert_eq!(dst, src);
        zero(dst.as_mut_ptr(), dst.len());
        assert_eq!(dst, [0; 5]);
        // Zero-length copies and slices never dereference a null pointer.
        copy_nonoverlapping(core::ptr::null(), core::ptr::null_mut(), 0);
        assert!(slice_at(core::ptr::null(), 0).is_empty());
        assert_eq!(slice_of::<u64>(core::ptr::null(), 0), &[] as &[u64]);
    }

    #[test]
    fn raw_helpers_check_bounds_at_the_slice_boundary() {
        let bytes = [10u8, 20, 30, 40];
        assert_eq!(slice_at(bytes.as_ptr(), 4), &bytes);
        assert_eq!(slice_at(bytes.as_ptr(), 0), &[] as &[u8]);
        let mut out = [0u64; 2];
        write(out.as_mut_ptr().wrapping_add(1), 99);
        assert_eq!(read(out.as_ptr().wrapping_add(1)), 99);
    }
}
