//! Safe fixed-width byte accessors for the lowerer's raw region layouts.
//!
//! Raw region work used to call `read_unaligned`/`write_unaligned` through raw pointers. These
//! helpers perform the same native-endian accesses through ordinary slice indexing: bounds are
//! checked by Rust, the destination is a `&mut [u8]` borrow rather than an untracked pointer, and
//! the helpers themselves contain no `unsafe`. Callers create the slice at the ABI boundary where
//! the region's extent is established, then stay in safe code.

#[inline(always)]
pub(crate) fn u8_at(bytes: &[u8], off: usize) -> u8 {
    bytes[off]
}

#[inline(always)]
pub(crate) fn u16_at(bytes: &[u8], off: usize) -> u16 {
    let mut b = [0u8; 2];
    b.copy_from_slice(&bytes[off..off + 2]);
    u16::from_ne_bytes(b)
}

#[inline(always)]
pub(crate) fn u32_at(bytes: &[u8], off: usize) -> u32 {
    let mut b = [0u8; 4];
    b.copy_from_slice(&bytes[off..off + 4]);
    u32::from_ne_bytes(b)
}

#[inline(always)]
pub(crate) fn u64_at(bytes: &[u8], off: usize) -> u64 {
    let mut b = [0u8; 8];
    b.copy_from_slice(&bytes[off..off + 8]);
    u64::from_ne_bytes(b)
}

#[inline(always)]
pub(crate) fn i64_at(bytes: &[u8], off: usize) -> i64 {
    u64_at(bytes, off) as i64
}

#[inline(always)]
pub(crate) fn set_u32(bytes: &mut [u8], off: usize, value: u32) {
    bytes[off..off + 4].copy_from_slice(&value.to_ne_bytes());
}

#[inline(always)]
pub(crate) fn set_u64(bytes: &mut [u8], off: usize, value: u64) {
    bytes[off..off + 8].copy_from_slice(&value.to_ne_bytes());
}

#[inline(always)]
pub(crate) fn set_i64(bytes: &mut [u8], off: usize, value: i64) {
    set_u64(bytes, off, value as u64);
}

/// The little-endian `u64` at `off`, for the byte-set tag code that reads payload bytes in
/// little-endian order (PostgreSQL's hash inputs on little-endian hosts, as the old `word8` did).
#[inline(always)]
pub(crate) fn le_u32_at(bytes: &[u8], off: usize) -> u32 {
    let mut b = [0u8; 4];
    b.copy_from_slice(&bytes[off..off + 4]);
    u32::from_le_bytes(b)
}

#[inline(always)]
pub(crate) fn le_u64_at(bytes: &[u8], off: usize) -> u64 {
    let mut b = [0u8; 8];
    b.copy_from_slice(&bytes[off..off + 8]);
    u64::from_le_bytes(b)
}

/// The byte length of a varlena whose image starts at `bytes[0]` (`VARSIZE_ANY`: a 1-byte header,
/// an on-disk external pointer, or a 4-byte header). Bounds are checked by slice indexing.
#[inline]
pub(crate) fn varlena_len_bytes(bytes: &[u8]) -> usize {
    match bytes[0] {
        0x01 => 2 + if bytes[1] == 18 { 16 } else { 8 },
        h if h & 1 == 1 => (h >> 1) as usize,
        _ => (u32_at(bytes, 0) >> 2) as usize,
    }
}

/// The length of a NUL-terminated byte string starting at `bytes[0]`, including the NUL.
#[inline]
pub(crate) fn cstr_len_nul(bytes: &[u8]) -> usize {
    bytes
        .iter()
        .position(|&b| b == 0)
        .map_or(bytes.len(), |i| i + 1)
}

/// The `len` bytes at `off` (bounds-checked by slice indexing).
#[inline(always)]
pub(crate) fn slice_at(bytes: &[u8], off: usize, len: usize) -> &[u8] {
    &bytes[off..off + len]
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn fixed_width_round_trips_and_preserves_bounds() {
        let mut b = [0u8; 16];
        set_u32(&mut b, 4, 0xDEAD_BEEF);
        set_u64(&mut b, 8, 0x0123_4567_89AB_CDEF);
        assert_eq!(u8_at(&b, 0), 0);
        assert_eq!(u32_at(&b, 4), 0xDEAD_BEEF);
        assert_eq!(u64_at(&b, 8), 0x0123_4567_89AB_CDEF);
        set_i64(&mut b, 8, -1);
        assert_eq!(i64_at(&b, 8), -1);
        assert_eq!(slice_at(&b, 4, 4), &0xDEAD_BEEFu32.to_ne_bytes()[..]);
        assert_eq!(u16_at(&b, 0), 0);
    }

    #[test]
    #[should_panic]
    fn short_slice_reads_are_checked_not_unbounded() {
        let _ = u64_at(&[0u8; 7], 0);
    }
}
