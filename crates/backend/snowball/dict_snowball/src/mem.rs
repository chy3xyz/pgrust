use core::ffi::c_void;
use std::alloc::{alloc, alloc_zeroed, dealloc, realloc, Layout};

// The snowball buffer layout stores [capacity, length] ints at negative
// offsets from the returned pointer, so addresses are load-bearing and the
// buffers cannot live in a handle-based arena; they go through the global
// allocator (mimalloc) with a size header so Layout is recoverable.
// DIVERGENCE: C pallocs these into dictCtx (bulk-freed); here SN_close_env
// frees them and a dictionary dropped without close leaks.
const HDR: usize = core::mem::size_of::<usize>();

#[inline]
fn layout_for(size: usize) -> Option<Layout> {
    let total = size.checked_add(HDR)?;
    Layout::from_size_align(total, core::mem::align_of::<usize>()).ok()
}

/// Allocate `size` bytes with the Snowball size header, zero-initialized when
/// `zeroed` is true. Returns null on allocation failure or layout overflow.
#[inline]
fn alloc_with_header(size: usize, zeroed: bool) -> *mut c_void {
    let Some(layout) = layout_for(size) else {
        return core::ptr::null_mut();
    };
    // SAFETY: layout has non-zero size (HDR > 0); the header write is in
    // bounds of the returned allocation and aligned for usize.
    unsafe {
        let p = if zeroed {
            alloc_zeroed(layout)
        } else {
            alloc(layout)
        };
        if p.is_null() {
            return core::ptr::null_mut();
        }
        *(p as *mut usize) = size;
        p.add(HDR) as *mut c_void
    }
}

pub fn palloc(size: usize) -> *mut c_void {
    alloc_with_header(size, false)
}

pub fn palloc0(size: usize) -> *mut c_void {
    alloc_with_header(size, true)
}

/// # Safety
/// `ptr` must be a live chunk from this module's palloc family.
pub unsafe fn repalloc(ptr: *mut c_void, size: usize) -> *mut c_void {
    let Some(new_layout) = layout_for(size) else {
        return core::ptr::null_mut();
    };
    // SAFETY: caller guarantees `ptr` is a live palloc chunk; the header
    // immediately before it holds the original size used for its layout.
    unsafe {
        let base = (ptr as *mut u8).sub(HDR);
        let old_size = *(base as *mut usize);
        let Some(old_layout) = layout_for(old_size) else {
            return core::ptr::null_mut();
        };
        let np = realloc(base, old_layout, new_layout.size());
        if np.is_null() {
            return core::ptr::null_mut();
        }
        *(np as *mut usize) = size;
        np.add(HDR) as *mut c_void
    }
}

/// # Safety
/// `ptr` must be null or a live chunk from this module's palloc family.
/// C api.c relies on free(NULL) being a no-op.
pub unsafe fn pfree(ptr: *mut c_void) {
    if ptr.is_null() {
        return;
    }
    // SAFETY: caller guarantees `ptr` is a live palloc chunk; its header
    // yields the exact Layout used to allocate it.
    unsafe {
        let base = (ptr as *mut u8).sub(HDR);
        let size = *(base as *mut usize);
        if let Some(layout) = layout_for(size) {
            dealloc(base, layout);
        }
    }
}
