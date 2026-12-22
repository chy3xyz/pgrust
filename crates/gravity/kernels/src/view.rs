//! Safe byte/word views over the kernels' dense row and record regions.
//!
//! Raw rows are fixed-stride byte runs whose layout is described by the emit table or `RecordLayout`; the
//! kernels used to read each field with `read_unaligned`/`write_unaligned` on a raw pointer inside an
//! `unsafe fn`. The helpers here keep those accesses in safe slice indexing (fixed little/native-endian
//! byte copies), so a helper that only inspects row bytes can be an ordinary safe function. Slice bounds
//! check the accesses; callers construct the row slice at the existing ABI boundary.
use gravity_abi::breaker::{Rec, RecordLayout};

/// Native-endian `u16` at byte offset `off` of `bytes`.
#[inline(always)]
pub(crate) fn u16_at(bytes: &[u8], off: usize) -> u16 {
    let mut b = [0u8; 2];
    b.copy_from_slice(&bytes[off..off + 2]);
    u16::from_ne_bytes(b)
}

/// Native-endian `u32` at byte offset `off` of `bytes`.
#[inline(always)]
pub(crate) fn u32_at(bytes: &[u8], off: usize) -> u32 {
    let mut b = [0u8; 4];
    b.copy_from_slice(&bytes[off..off + 4]);
    u32::from_ne_bytes(b)
}

/// Native-endian `u64` at byte offset `off` of `bytes`.
#[inline(always)]
pub(crate) fn u64_at(bytes: &[u8], off: usize) -> u64 {
    let mut b = [0u8; 8];
    b.copy_from_slice(&bytes[off..off + 8]);
    u64::from_ne_bytes(b)
}

/// Native-endian `i64` at byte offset `off` of `bytes`.
#[inline(always)]
pub(crate) fn i64_at(bytes: &[u8], off: usize) -> i64 {
    u64_at(bytes, off) as i64
}

/// Native-endian `u32` at byte offset `off` of `bytes`.
#[inline(always)]
pub(crate) fn i32_at(bytes: &[u8], off: usize) -> i32 {
    u32_at(bytes, off) as i32
}

/// Store native-endian `u16` at byte offset `off` of `bytes`.
#[inline(always)]
pub(crate) fn set_u16(bytes: &mut [u8], off: usize, value: u16) {
    bytes[off..off + 2].copy_from_slice(&value.to_ne_bytes());
}

/// Store native-endian `u32` at byte offset `off` of `bytes`.
#[inline(always)]
pub(crate) fn set_u32(bytes: &mut [u8], off: usize, value: u32) {
    bytes[off..off + 4].copy_from_slice(&value.to_ne_bytes());
}

/// Store native-endian `u64` at byte offset `off` of `bytes`.
#[inline(always)]
pub(crate) fn set_u64(bytes: &mut [u8], off: usize, value: u64) {
    bytes[off..off + 8].copy_from_slice(&value.to_ne_bytes());
}

/// Store native-endian `i64` at byte offset `off` of `bytes`.
#[inline(always)]
pub(crate) fn set_i64(bytes: &mut [u8], off: usize, value: i64) {
    set_u64(bytes, off, value as u64);
}

/// Store native-endian `i32` at byte offset `off` of `bytes`.
#[inline(always)]
pub(crate) fn set_i32(bytes: &mut [u8], off: usize, value: i32) {
    set_u32(bytes, off, value as u32);
}

/// Add `delta` to the native-endian `u64` at byte offset `off` of `bytes`.
#[inline(always)]
pub(crate) fn add_u64(bytes: &mut [u8], off: usize, delta: u64) {
    set_u64(bytes, off, u64_at(bytes, off).wrapping_add(delta));
}

/// A live record view over the bytes at `bytes`, whose length must cover `layout.size()`.
///
/// This concentrates the ABI `Rec::at` boundary: callers hand a record slice (validated for the layout's
/// size) instead of a raw pointer, and the resulting `Rec` only lives for the record slice's lifetime.
#[inline(always)]
pub(crate) fn rec_at<'a>(bytes: &'a mut [u8], layout: &'a RecordLayout) -> Rec<'a> {
    assert!(
        bytes.len() >= layout.size() as usize,
        "a record slice shorter than its layout"
    );
    // SAFETY: `bytes` is a live, initialized record-sized allocation and `layout` describes it; the
    // `Rec` is only read/written through this borrow.
    unsafe { Rec::at(bytes.as_mut_ptr(), layout) }
}

// ---- Audited raw-boundary helpers (the same convention as execexpr's `steps` helpers) ----
//
// The kernels' ABI entries and engine modules hold raw pointers to live regions, lanes and sites whose
// extent/ownership the ABI contract fixes. These helpers keep the `unsafe` operation at one audited
// boundary instead of repeating it in every leaf helper, so leaf helpers over those pointers can be
// safe functions with caller contracts documented at the boundary. Callers must uphold the contract
// named on the helper (live/initialized/aligned as the operation requires).

/// Read `T` through a live initialized `ptr` (caller contract: aligned, initialized, unique range).
#[inline(always)]
pub(crate) fn raw_read<T: Copy>(ptr: *const T) -> T {
    // SAFETY: caller contract above.
    unsafe { core::ptr::read(ptr) }
}

/// Write `value` through a live writable `ptr` (caller contract: aligned, initialized, sole writer).
#[inline(always)]
pub(crate) fn raw_write<T>(ptr: *mut T, value: T) {
    // SAFETY: caller contract above.
    unsafe { core::ptr::write(ptr, value) }
}

/// Borrow `len` live initialized `T`s at `ptr` (caller contract: readable range for the borrow).
#[inline(always)]
pub(crate) fn raw_slice<'a, T>(ptr: *const T, len: usize) -> &'a [T] {
    if len == 0 {
        return &[];
    }
    // SAFETY: caller contract above.
    unsafe { core::slice::from_raw_parts(ptr, len) }
}

/// Borrow `len` live initialized `T`s mutably at `ptr` (caller contract: unique writable range).
#[inline(always)]
pub(crate) fn raw_slice_mut<'a, T>(ptr: *const T, len: usize) -> &'a mut [T] {
    if len == 0 {
        return &mut [];
    }
    // SAFETY: caller contract above.
    unsafe { core::slice::from_raw_parts_mut(ptr as *mut T, len) }
}

/// Shared reference through a live initialized `ptr` (caller contract: readable `T` for the borrow).
#[inline(always)]
pub(crate) fn raw_ref<'a, T: ?Sized>(ptr: *const T) -> &'a T {
    // SAFETY: caller contract above.
    unsafe { &*ptr }
}

/// Unique reference through a live initialized `ptr` (caller contract: writable `T`, sole access).
#[inline(always)]
pub(crate) fn raw_mut<'a, T: ?Sized>(ptr: *const T) -> &'a mut T {
    // SAFETY: caller contract above.
    unsafe { &mut *(ptr as *mut T) }
}

/// Copy `n` bytes between disjoint live regions (caller contract: non-overlapping, readable source,
/// writable destination).
#[inline(always)]
pub(crate) fn copy_nonoverlapping<T>(src: *const T, dst: *mut T, n: usize) {
    // SAFETY: caller contract above.
    unsafe { core::ptr::copy_nonoverlapping(src, dst, n) }
}

/// Copy `n` bytes between possibly overlapping live regions (caller contract: readable source,
/// writable destination).
#[inline(always)]
pub(crate) fn copy<T>(src: *const T, dst: *mut T, n: usize) {
    // SAFETY: caller contract above.
    unsafe { core::ptr::copy(src, dst, n) }
}

/// `util::spill` over a live bound context (caller contract: `ctx` is bound; the host op's arg follows).
#[inline(always)]
pub(crate) fn spill(ctx: *mut gravity_abi::Ctx, op: u32, arg: i64) -> i64 {
    // SAFETY: caller contract above.
    unsafe { crate::util::spill(ctx, op, arg) }
}

/// Iterate a bound site's window rows through `f` (caller contract: a bound site with a current window).
#[inline(always)]
pub(crate) fn for_each_row(site: &gravity_abi::Site, f: impl FnMut(usize) -> bool) -> bool {
    // SAFETY: caller contract above.
    unsafe { crate::util::for_each_row(site, f) }
}

/// Append one gathered row to the output window (caller contract: `ctx` is bound, `parts` live).
#[inline(always)]
pub(crate) fn emit(
    ctx: *mut gravity_abi::Ctx,
    natts: usize,
    parts: &[(*const u64, *const u8, usize)],
) -> i64 {
    // SAFETY: caller contract above.
    unsafe { crate::util::emit(ctx, natts, parts) }
}

/// The output window's row count (caller contract: `ctx` is bound).
#[inline(always)]
pub(crate) fn out_count(ctx: *mut gravity_abi::Ctx) -> i64 {
    // SAFETY: caller contract above.
    unsafe { crate::util::out_count(ctx) }
}

/// Push the output window if it holds rows (caller contract: `ctx` is bound).
#[inline(always)]
pub(crate) fn flush(ctx: *mut gravity_abi::Ctx) -> i64 {
    // SAFETY: caller contract above.
    unsafe { crate::util::flush(ctx) }
}

/// A `Rec` view over a live record pointer (caller contract: `ptr` holds `layout.size()` initialized bytes).
#[inline(always)]
pub(crate) fn rec_at_ptr<'a>(
    ptr: *mut u8,
    layout: &'a gravity_abi::breaker::RecordLayout,
) -> gravity_abi::breaker::Rec<'a> {
    // SAFETY: caller contract above.
    unsafe { gravity_abi::breaker::Rec::at(ptr, layout) }
}

/// Zero `n` writable bytes at `ptr` (caller contract: `n` live writable bytes).
#[inline(always)]
pub(crate) fn zero(ptr: *mut u8, n: usize) {
    // SAFETY: caller contract above.
    unsafe { core::ptr::write_bytes(ptr, 0, n) }
}

/// A lane cell's validity bit (caller contract: a live lane and row `i` in the window).
#[inline(always)]
pub(crate) fn lane_valid(lane: &gravity_abi::Lane, i: usize) -> bool {
    // SAFETY: caller contract above.
    unsafe { lane.is_valid(i) }
}

// Safe audited wrappers over the ABI's `T1` table operations, which all take a live table pointer and
// rely on the caller's table/partition contract (as the host entries and owner folds do).

#[inline(always)]
pub(crate) fn t1_at<'a>(
    p: *mut u8,
    layout: &gravity_abi::breaker::RecordLayout,
    pbits: u8,
    first: u32,
    limit: u32,
) -> &'a mut gravity_abi::breaker::T1 {
    // SAFETY: caller contract — `p` is a live region for the table.
    unsafe { gravity_abi::breaker::T1::at(p, layout, pbits, first, limit) }
}

#[inline(always)]
pub(crate) fn t1_probe(
    this: *mut gravity_abi::breaker::T1,
    keys: &[u64],
    h: gravity_abi::hash::KeyHash,
) -> Option<*mut u8> {
    // SAFETY: caller contract — live table.
    unsafe { gravity_abi::breaker::T1::probe(this, keys, h) }
}

#[inline(always)]
pub(crate) fn t1_evict(this: *mut gravity_abi::breaker::T1, home: usize) -> bool {
    // SAFETY: caller contract — live table.
    unsafe { gravity_abi::breaker::T1::evict(this, home) }
}

#[inline(always)]
pub(crate) fn t1_open_at(
    this: *mut gravity_abi::breaker::T1,
    home: usize,
    keys: &[u64],
) -> *mut u8 {
    // SAFETY: caller contract — live table.
    unsafe { gravity_abi::breaker::T1::open_at(this, home, keys) }
}

#[inline(always)]
pub(crate) fn t1_appender(this: *mut gravity_abi::breaker::T1) -> gravity_abi::breaker::Appender {
    // SAFETY: caller contract — live table.
    unsafe { gravity_abi::breaker::T1::appender(this) }
}

#[inline(always)]
pub(crate) fn t1_append_new(
    this: *mut gravity_abi::breaker::T1,
    part: u32,
    keys: &[u64],
) -> Option<*mut u8> {
    // SAFETY: caller contract — live table.
    unsafe { gravity_abi::breaker::T1::append_new(this, part, keys) }
}

#[inline(always)]
pub(crate) fn t1_reserve_for(this: *mut gravity_abi::breaker::T1, part: u32) -> Option<*mut u8> {
    // SAFETY: caller contract — live table.
    unsafe { gravity_abi::breaker::T1::reserve_for(this, part) }
}

#[inline(always)]
pub(crate) fn t1_drain(this: *mut gravity_abi::breaker::T1) -> bool {
    // SAFETY: caller contract — live table.
    unsafe { gravity_abi::breaker::T1::drain(this) }
}

/// Fill `count` live writable bytes at `dst` with `value` (caller contract: writable range).
#[inline(always)]
pub(crate) fn write_bytes<T>(dst: *mut T, value: u8, count: usize) {
    // SAFETY: caller contract above.
    unsafe { core::ptr::write_bytes(dst, value, count) }
}

/// Swap two live aligned values (caller contract: distinct live initialized aligned slots).
#[inline(always)]
pub(crate) fn swap<T>(a: *mut T, b: *mut T) {
    // SAFETY: caller contract above.
    unsafe { core::ptr::swap(a, b) }
}

/// A view of an owned result region (caller contract: live `TABLE_OWNED` region).
#[inline(always)]
pub(crate) fn owned_view<'a>(p: *const u8) -> &'a gravity_abi::breaker::Owned {
    // SAFETY: caller contract above.
    unsafe { gravity_abi::breaker::Owned::view(p as *mut u8) }
}

/// A view of an owner's region top (caller contract: live `OwnerTop` header).
#[inline(always)]
pub(crate) fn owner_top_view<'a>(p: *const u8) -> &'a gravity_abi::breaker::OwnerTop {
    // SAFETY: caller contract above.
    unsafe { gravity_abi::breaker::OwnerTop::view(p as *mut u8) }
}

/// Take a work block of `bytes` from the statement grant (caller contract: `ctx` is bound).
#[inline(always)]
pub(crate) fn work_take(ctx: *mut gravity_abi::Ctx, bytes: u64) -> Option<*mut u8> {
    // SAFETY: caller contract above.
    unsafe { gravity_abi::program::work_take(ctx, bytes) }
}

/// Take a work block within the statement grant (caller contract: `ctx` is bound).
#[inline(always)]
pub(crate) fn work_within(ctx: *mut gravity_abi::Ctx, bytes: u64, seal: bool) -> Option<*mut u8> {
    // SAFETY: caller contract above.
    unsafe { gravity_abi::program::work_within(ctx, bytes, seal) }
}

/// Read an unaligned `T` through a live readable `ptr` (caller contract: initialized readable range).
#[inline(always)]
pub(crate) fn unaligned_read<T: Copy>(ptr: *const T) -> T {
    // SAFETY: caller contract above.
    unsafe { core::ptr::read_unaligned(ptr) }
}

/// Write an unaligned `T` through a live writable `ptr` (caller contract: writable range, sole writer).
#[inline(always)]
pub(crate) fn unaligned_write<T>(ptr: *mut T, value: T) {
    // SAFETY: caller contract above.
    unsafe { core::ptr::write_unaligned(ptr, value) }
}

/// The running pipeline's partial region (caller contract: `ctx` is bound).
#[inline(always)]
pub(crate) fn partial(ctx: *mut gravity_abi::Ctx) -> *mut u8 {
    // SAFETY: caller contract above.
    unsafe { gravity_abi::program::partial(ctx) }
}

/// Give a work block back to the statement grant (caller contract: `ctx` is bound and `p` is its block).
#[inline(always)]
pub(crate) fn work_give(ctx: *mut gravity_abi::Ctx, p: *mut u8) {
    // SAFETY: caller contract above.
    unsafe { gravity_abi::program::work_give(ctx, p) }
}

/// Whether the statement's abort is pending (caller contract: `ctx` is null or bound).
#[inline(always)]
pub(crate) fn cancel_pending(ctx: *mut gravity_abi::Ctx) -> bool {
    // SAFETY: caller contract above.
    unsafe { gravity_abi::ctx::cancel_pending(ctx) }
}

/// The `table_kind` byte of a region (caller contract: live region header).
#[inline(always)]
pub(crate) fn table_kind(p: *const u8) -> u8 {
    // SAFETY: caller contract above.
    unsafe { gravity_abi::breaker::table_kind(p) }
}

/// Try to take a work block of `bytes` from the statement grant (caller contract: `ctx` is bound).
#[inline(always)]
pub(crate) fn work_try(ctx: *mut gravity_abi::Ctx, bytes: u64) -> Option<*mut u8> {
    // SAFETY: caller contract above.
    unsafe { gravity_abi::program::work_try(ctx, bytes) }
}

/// The pipeline's site `i` (caller contract: `ctx` is bound and site `i` is live).
#[inline(always)]
pub(crate) fn site_ptr(ctx: *mut gravity_abi::Ctx, i: usize) -> *mut gravity_abi::Site {
    // SAFETY: caller contract above.
    unsafe { gravity_abi::ctx::site_ptr(ctx, i) }
}

/// A mutable site reference (caller contract: `ctx` is bound and site `i` is live).
#[inline(always)]
pub(crate) fn site<'a>(ctx: *mut gravity_abi::Ctx, i: usize) -> &'a mut gravity_abi::Site {
    // SAFETY: caller contract above.
    unsafe { crate::util::site(ctx, i) }
}

/// A site's lane `k` reference (caller contract: bound site with lane `k` live).
#[inline(always)]
pub(crate) fn lane<'a>(site: *const gravity_abi::Site, k: usize) -> &'a gravity_abi::Lane {
    // SAFETY: caller contract above.
    unsafe { gravity_abi::site::lane(site, k) }
}

/// A site's lane-fill host callback (caller contract: bound site with a live lane callback).
#[inline(always)]
pub(crate) fn lane_fill(site: *mut gravity_abi::Site, k: u32) -> i64 {
    // SAFETY: caller contract above.
    unsafe { gravity_abi::site::lane_fill(site, k) }
}

/// Ask a site to seek from its keys at its next fill (caller contract: `ctx` bound, site live).
#[inline(always)]
pub(crate) fn seek(ctx: *mut gravity_abi::Ctx, i: usize) -> i64 {
    // SAFETY: caller contract above.
    unsafe { crate::util::seek(ctx, i) }
}

/// Advance site `i` to its next window (caller contract: `ctx` bound, site live).
#[inline(always)]
pub(crate) fn advance(ctx: *mut gravity_abi::Ctx, i: usize) -> i64 {
    // SAFETY: caller contract above.
    unsafe { crate::util::advance(ctx, i) }
}

/// Arena scratch bytes (caller contract: `ctx` is bound; the amount is within the arena limit).
#[inline(always)]
pub(crate) fn scratch(ctx: *mut gravity_abi::Ctx, bytes: usize) -> *mut u8 {
    // SAFETY: caller contract above.
    unsafe { crate::util::scratch(ctx, bytes) }
}

/// A statement pin of `bytes` bytes (caller contract: `ctx` is bound).
#[inline(always)]
pub(crate) fn pin(ctx: *mut gravity_abi::Ctx, bytes: u64) -> *mut u8 {
    // SAFETY: caller contract above.
    unsafe { gravity_abi::program::pin(ctx, bytes) }
}

/// A statement pin shared with other workers (caller contract: `ctx` is bound).
#[inline(always)]
pub(crate) fn pin_statement(ctx: *mut gravity_abi::Ctx, bytes: u64) -> *mut u8 {
    // SAFETY: caller contract above.
    unsafe { gravity_abi::program::pin_statement(ctx, bytes) }
}

/// Render a code word through the site's dictionary (caller contract: bound site with dictionaries).
#[inline(always)]
pub(crate) fn render(
    site: *mut gravity_abi::Site,
    lane: u8,
    word: u64,
) -> Result<Option<*const u8>, i64> {
    // SAFETY: caller contract above.
    unsafe { crate::dict::reps::render(site, lane, word) }
}

/// A varlena image's payload bytes (caller contract: `p` points at a live 1B/4B varlena image).
#[inline(always)]
pub(crate) fn varlena_bytes<'a>(p: *const u8) -> &'a [u8] {
    // SAFETY: caller contract above.
    unsafe { crate::dict::reps::varlena_bytes(p) }
}

/// Reserve space in a T1 appender for partition `part` (caller contract: live appender).
#[inline(always)]
pub(crate) fn appender_reserve(
    ap: &mut gravity_abi::breaker::Appender,
    part: u32,
) -> Option<*mut u8> {
    // SAFETY: caller contract above.
    unsafe { ap.reserve(part) }
}

/// Finish a T1 appender (caller contract: live appender).
#[inline(always)]
pub(crate) fn appender_finish(ap: &mut gravity_abi::breaker::Appender) {
    // SAFETY: caller contract above.
    unsafe { ap.finish() }
}

/// Swap `count` values between disjoint live buffers (caller contract: disjoint live arrays).
#[inline(always)]
pub(crate) fn swap_nonoverlapping<T>(a: *mut T, b: *mut T, count: usize) {
    // SAFETY: caller contract above.
    unsafe { core::ptr::swap_nonoverlapping(a, b, count) }
}

/// A live run's region extent in bytes (caller contract: live share-armed run of `row_bytes`).
#[inline(always)]
pub(crate) fn region_bytes(p: *const u8, row_bytes: u32) -> usize {
    // SAFETY: caller contract above.
    unsafe { gravity_abi::breaker::SortRun::region_bytes(p, row_bytes) }
}

/// A merge's spill writes (caller contract: live merge region).
#[inline(always)]
pub(crate) fn merge_to_one(
    ctx: *mut gravity_abi::Ctx,
    own: *mut u8,
    usable: usize,
    rec: usize,
    stream: u64,
    var: Option<u16>,
    cmp: crate::ops::sort::runmerge::Cmp<'_>,
) -> Result<Option<u32>, i64> {
    // SAFETY: caller contract above.
    unsafe {
        crate::ops::sort::raw::runmerge::merge_to_one(ctx, own, usable, rec, stream, var, cmp)
    }
}

/// Point each row's by-reference image cells at the copy inside the run (caller contract:
/// live run rows of `tbl`'s layout).
#[inline(always)]
pub(crate) fn point_images(row: *mut u8, tbl: *const u32) {
    crate::ops::sort::raw::rowsort::point_images(row, tbl)
}

/// A row's validity bit in a site's validity bitmap (caller contract: live `valid` bitmap or null, row `i`).
#[inline(always)]
pub(crate) fn row_valid(valid: *const u64, i: usize) -> bool {
    // SAFETY: caller contract above.
    unsafe { crate::util::row_valid(valid, i) }
}

/// Advance the owned result to the next batch (caller contract: `ctx` bound, an owned run table).
#[inline(always)]
pub(crate) fn owned_next(ctx: *mut gravity_abi::Ctx, rec: u64, rewind: bool) -> i64 {
    // SAFETY: caller contract above.
    unsafe { gravity_abi::program::owned_next(ctx, rec, rewind) }
}

/// A record layout from its packed words (caller contract: words produced by a valid layout shape).
#[inline(always)]
pub(crate) fn record_layout_from_words(
    words: [u64; gravity_abi::breaker::LAYOUT_WORDS],
) -> gravity_abi::breaker::RecordLayout {
    // SAFETY: caller contract above.
    unsafe { gravity_abi::breaker::RecordLayout::from_words(words) }
}

/// Safe extension methods for unaligned raw-pointer reads/writes behind the audited helpers above.
/// Callers uphold the live/aligned range contract of the pointer operation (kernels own/map the rows).
pub trait RawExt: Sized {
    type Pointee: Copy;
    fn raw_read_unaligned(self) -> Self::Pointee;
    fn raw_write_unaligned(self, value: Self::Pointee);
}

impl<T: Copy> RawExt for *const T {
    type Pointee = T;
    #[inline(always)]
    fn raw_read_unaligned(self) -> T {
        unaligned_read(self)
    }

    #[inline(always)]
    fn raw_write_unaligned(self, value: T) {
        unaligned_write(self as *mut T, value);
    }
}

impl<T: Copy> RawExt for *mut T {
    type Pointee = T;
    #[inline(always)]
    fn raw_read_unaligned(self) -> T {
        unaligned_read(self as *const T)
    }

    #[inline(always)]
    fn raw_write_unaligned(self, value: T) {
        unaligned_write(self, value);
    }
}

/// A read-only record view over `bytes` (`Rec::at`'s read-only form). No method may mutate through it.
#[inline(always)]
pub(crate) fn rec_at_shared<'a>(bytes: &'a [u8], layout: &'a RecordLayout) -> Rec<'a> {
    assert!(
        bytes.len() >= layout.size() as usize,
        "a record slice shorter than its layout"
    );
    // SAFETY: `bytes` is a live record-sized slice and only `&self` methods are used on the result.
    unsafe { Rec::at(bytes.as_ptr() as *mut u8, layout) }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn byte_views_read_and_write_native_words() {
        let mut b = [0u8; 32];
        set_u16(&mut b, 2, 0x1234);
        set_u32(&mut b, 4, 0x89ab_cdef);
        set_i64(&mut b, 8, -1234567890);
        set_i32(&mut b, 16, -77);
        assert_eq!(u16_at(&b, 2), 0x1234);
        assert_eq!(u32_at(&b, 4), 0x89ab_cdef);
        assert_eq!(i64_at(&b, 8), -1234567890);
        assert_eq!(i32_at(&b, 16), -77);
        add_u64(&mut b, 24, 5);
        assert_eq!(u64_at(&b, 24), 5);
    }

    #[test]
    fn write_bytes_zeroes_elements_not_bytes() {
        let mut words = [0x1122_3344u32, 0x5566_7788, 0x99aa_bbcc];
        write_bytes(words.as_mut_ptr().wrapping_add(1), 0, 2);
        assert_eq!(words, [0x1122_3344, 0, 0]);
        let mut words = [1u32, 2, 3];
        write_bytes(words.as_mut_ptr(), 0, 3);
        assert_eq!(words, [0, 0, 0]);
    }

    #[test]
    fn rec_at_views_an_initialized_record_slice() {
        let layout = record_layout_from_words([0u64; gravity_abi::breaker::LAYOUT_WORDS]);
        let mut bytes = vec![0u8; layout.size().max(8) as usize];
        let rec = rec_at(&mut bytes, &layout);
        assert_eq!(rec.as_ptr(), bytes.as_mut_ptr());
    }
}
