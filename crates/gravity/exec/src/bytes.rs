//! Safe byte/word views over dense row, record and breaker-region slices.
//!
//! Raw rows are fixed-stride byte runs whose layout is described by the emit table or `RecordLayout`; the
//! executor used to read each field with `read_unaligned`/`write_unaligned` on a raw pointer inside `unsafe`
//! blocks. These helpers keep those accesses in safe slice indexing (fixed-width byte copies), so helpers that
//! only inspect region bytes are ordinary safe functions; slice bounds check every access.
#![allow(dead_code)]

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

/// Borrow `len` bytes at `off`, or the empty slice when the range is out of bounds.
#[inline(always)]
pub(crate) fn slice_at(bytes: &[u8], off: usize, len: usize) -> &[u8] {
    let Some(end) = off.checked_add(len) else {
        return &[];
    };
    bytes.get(off..end).unwrap_or(&[])
}

/// Borrow `len` mutable bytes at `off`, or the empty slice when the range is out of bounds.
#[inline(always)]
pub(crate) fn slice_mut_at(bytes: &mut [u8], off: usize, len: usize) -> &mut [u8] {
    let Some(end) = off.checked_add(len) else {
        return &mut [];
    };
    bytes.get_mut(off..end).unwrap_or(&mut [])
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn word_views_round_trip_native_endian() {
        let mut b = [0u8; 24];
        set_u32(&mut b, 0, 0x1122_3344);
        set_u64(&mut b, 4, 0xfedc_ba98_7654_3210);
        set_i64(&mut b, 16, -7);
        assert_eq!(u32_at(&b, 0), 0x1122_3344);
        assert_eq!(u64_at(&b, 4), 0xfedc_ba98_7654_3210);
        assert_eq!(i64_at(&b, 16), -7);
        assert_eq!(u16_at(&b[..2], 0), (0x1122_3344u32 & 0xffff) as u16);
    }

    #[test]
    fn slice_views_are_bounds_checked() {
        let mut b = [1u8, 2, 3, 4];
        assert_eq!(slice_at(&b, 1, 2), &[2, 3]);
        assert_eq!(slice_at(&b, 3, 2), &[]);
        assert_eq!(slice_at(&b, usize::MAX, 1), &[]);
        assert_eq!(slice_mut_at(&mut b, 1, 2), &mut [2, 3]);
        assert!(slice_mut_at(&mut b, 4, 1).is_empty());
    }

    #[test]
    #[should_panic]
    fn out_of_range_word_read_panics() {
        let _ = u64_at(&[0u8; 4], 0);
    }
}
