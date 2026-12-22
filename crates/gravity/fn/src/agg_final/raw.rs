//! The numeric varlena reads of agg_final.rs's mantissa hosts (`num_mantissa`, D4567's `num_mantissa_within`): a
//! datum's header parsed in place into its payload's digits.
use adt_numeric::Num;

use super::{mantissa_digits, mantissa_of, NO_MANTISSA};

/// D4567: a numeric varlena's mantissa at `scale` when its display scale is past `scale` but no digit lies below it (a
/// quotient exact at a sum's scale, shown at its larger select_div_scale scale); `NO_MANTISSA` where one does, and as
/// `num_mantissa` otherwise. # Safety — `datum` is a live numeric varlena (1- or 4-byte header).
pub unsafe fn num_mantissa_within(datum: *const u8, scale: i64) -> i64 {
    datum_mantissa(datum, scale, true)
}

/// `num_mantissa`'s read; `within`: a display scale past `scale` too.
pub(super) fn datum_mantissa(datum: *const u8, scale: i64, within: bool) -> i64 {
    match datum_num(datum, |num| {
        match within && !num.is_special() && num.dscale() > scale as i32 {
            true => mantissa_digits(num, scale as i32),
            false => mantissa_of(num, scale as i32),
        }
    }) {
        Some(m) => m,
        None => NO_MANTISSA,
    }
}

/// The numeric image payload of the live varlena at `datum` in any inline form (`1B`
/// short or `4B` uncompressed), handed to `f`; external/compressed forms return `None`
/// (the existing "unreadable image" path). A short-header payload is copied into an
/// aligned buffer so `Num`'s 16-bit digit reads stay aligned; all slicing is bounded
/// by the datum's header extent.
pub(super) fn datum_num<R>(datum: *const u8, f: impl FnOnce(Num<'_>) -> R) -> Option<R> {
    let image = crate::shims::raw::varlena_image(datum as usize as i64);
    #[repr(align(2))]
    struct Aligned([u8; 128]);
    let mut short = Aligned([0u8; 128]);
    let bytes = if crate::shims::raw::image_is_short_inline(image) {
        let total = crate::shims::raw::image_varsize_1b(image)?;
        if total < 1 || total > image.len() {
            return None;
        }
        let n = total - 1;
        if n > short.0.len() {
            return None;
        }
        short.0[..n].copy_from_slice(&image[1..total]);
        &short.0[..n]
    } else if crate::shims::raw::image_is_plain(image) {
        let total = crate::shims::raw::image_4b_varsize(image)?;
        if total < 4 || total > image.len() {
            return None;
        }
        &image[4..total]
    } else {
        return None;
    };
    Some(f(Num::from_payload(bytes)))
}
