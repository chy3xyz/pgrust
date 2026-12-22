//! The hand adapters' raw reads (lint R6's home under shims/): an argument a shim takes as its Datum (`ArgKind::D`), read
//! as the stored image PostgreSQL's function manager hands the function before any detoast.

/// The stored image of the non-NULL varlena whose Datum bits are `d`, in any header form: a short (1-byte) or plain (4-byte)
/// header, an inline compressed image, or a TOAST pointer's own bytes (its extent from its own header, `varsize_any`). Its
/// callers are strict shims whose text argument passed the call's null test, so `d` is a live varlena for the call.
pub(crate) fn varlena_image<'a>(d: i64) -> &'a [u8] {
    let p = d as usize as *const u8;
    // SAFETY: as above: a live varlena, read for the call only, no further than its header's extent.
    unsafe { core::slice::from_raw_parts(p, types_tuple::varatt::varsize_any(p)) }
}

/// The safe slice twin of `VARATT_IS_4B_U`: checks byte 0 of a live image slice.
/// Returns `false` for an empty slice (where the pointer-based probe would have
/// read out of bounds).
#[inline]
pub(crate) fn image_is_plain(image: &[u8]) -> bool {
    match image.first() {
        Some(&b) => {
            #[cfg(target_endian = "little")]
            {
                (b & 0x03) == 0x00
            }
            #[cfg(target_endian = "big")]
            {
                (b & 0xC0) == 0x00
            }
        }
        None => false,
    }
}

/// The safe slice twin of `VARATT_IS_1B`: checks byte 0 of a live image slice.
#[inline]
pub(crate) fn image_is_short(image: &[u8]) -> bool {
    match image.first() {
        Some(&b) => {
            #[cfg(target_endian = "little")]
            {
                (b & 0x01) == 0x01
            }
            #[cfg(target_endian = "big")]
            {
                (b & 0x80) == 0x80
            }
        }
        None => false,
    }
}

/// `VARSIZE_4B` read from a byte slice: the 30-bit length in the first four bytes.
#[inline]
fn image_varsize_4b(image: &[u8]) -> usize {
    assert!(
        image.len() >= 4,
        "gravity_fn: a 4-byte varlena header needs 4 bytes"
    );
    let word = u32::from_ne_bytes([image[0], image[1], image[2], image[3]]);
    #[cfg(target_endian = "little")]
    {
        ((word >> 2) & 0x3FFF_FFFF) as usize
    }
    #[cfg(target_endian = "big")]
    {
        (word & 0x3FFF_FFFF) as usize
    }
}

/// A packed-varlena view over an image slice (`ArgKind::I`'s 4-byte-header image
/// or `scratch_image`): validates that the slice holds a live inline varlena
/// header whose declared image size fits in the slice, then constructs
/// `PackedVarlena`. The form/size checks replace `PackedVarlena::from_ptr`'s
/// pointer-only contract with a slice-bounded one; the single `unsafe` call below
/// is the audited boundary.
#[inline]
pub(crate) fn packed_image(image: &[u8]) -> ::fmgr::PackedVarlena<'_> {
    assert!(!image.is_empty(), "gravity_fn: empty varlena image");
    let first = image[0];
    #[cfg(target_endian = "little")]
    let (is_1b, is_1b_e, is_4b_u) = (
        (first & 0x01) == 0x01,
        first == 0x01,
        (first & 0x03) == 0x00,
    );
    #[cfg(target_endian = "big")]
    let (is_1b, is_1b_e, is_4b_u) = (
        (first & 0x80) == 0x80,
        first == 0x80,
        (first & 0xC0) == 0x00,
    );
    assert!(
        !(is_1b_e || (!is_1b && !is_4b_u)),
        "fmgr: external/compressed varlena where the caller guaranteed an inline image"
    );
    let size = if is_1b {
        #[cfg(target_endian = "little")]
        {
            ((first >> 1) & 0x7F) as usize
        }
        #[cfg(target_endian = "big")]
        {
            (first & 0x7F) as usize
        }
    } else {
        image_varsize_4b(image)
    };
    assert!(
        size <= image.len(),
        "gravity_fn: varlena image declares {size} bytes but the view holds {}",
        image.len()
    );
    // SAFETY: `image` is non-empty, byte 0 is a short-header or 4B-U header (the
    // external/compressed forms were rejected above), and the declared image size
    // is at most `image.len()`; the returned wrapper borrows `image` for its
    // lifetime, so its full declared image is readable.
    unsafe { ::fmgr::PackedVarlena::from_ptr(image.as_ptr()) }
}

/// An `oidvector` image (`ArgKind::I`, a 4-byte-header varlena) split into its
/// checked header and `dim1` Oid elements. The view's slice supplies both the
/// header bytes and the values tail; `check_valid_oidvector` and the
/// `vector_dim1_fits` bound are applied here exactly as the fmgr wrapper does,
/// so the returned references stay inside the slice.
pub(crate) fn oidvector_parts<'a>(
    view: crate::View,
) -> types_error::PgResult<(&'a types_array::oidvector, &'a [types_core::Oid])> {
    let b = view.bytes();
    let hdr = core::mem::size_of::<types_array::oidvector>();
    if b.len() < hdr || !(b.as_ptr() as usize).is_multiple_of(core::mem::align_of::<types_array::oidvector>()) {
        return Err(nbt_compare::not_valid_oidvector());
    }
    let varsize = image_varsize_4b(b);
    if varsize < hdr || varsize > b.len() {
        return Err(nbt_compare::not_valid_oidvector());
    }
    // SAFETY: `b` holds at least the 24-byte header, its address is aligned for
    // `oidvector`, and `view.bytes()` is live for the call; the reference borrows `b`.
    let v = unsafe { &*(b.as_ptr() as *const types_array::oidvector) };
    nbt_compare::check_valid_oidvector(v)?;
    if !types_array::vector_dim1_fits(varsize, v.dim1, core::mem::size_of::<types_core::Oid>()) {
        return Err(nbt_compare::not_valid_oidvector());
    }
    let n = v.dim1.max(0) as usize;
    let values_bytes = &b[hdr..varsize];
    if values_bytes.len() < n * core::mem::size_of::<types_core::Oid>()
        || !(values_bytes.as_ptr() as usize).is_multiple_of(core::mem::align_of::<types_core::Oid>())
    {
        return Err(nbt_compare::not_valid_oidvector());
    }
    // SAFETY: `values_bytes` is the validated in-slice tail, aligned for `Oid`,
    // and holds at least `n` elements; the slice borrows `b` for `'a`.
    let values = unsafe {
        core::slice::from_raw_parts(values_bytes.as_ptr().cast::<types_core::Oid>(), n)
    };
    Ok((v, values))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn image_probes_match_varlena_tags() {
        assert!(image_is_plain(&[0x00, 0, 0, 0]));
        assert!(image_is_short(&[0x01, 0, 0, 0]));
        assert!(!image_is_plain(&[0x01, 0, 0, 0]));
        assert!(!image_is_plain(&[]));
        assert!(!image_is_short(&[]));
    }

    #[test]
    fn packed_image_reads_plain_and_short_images() {
        let mut plain = [0u8; 8];
        let plain_len = plain.len();
        plain[..4].copy_from_slice(&datum::set_varsize_4b(plain_len));
        plain[4..].copy_from_slice(b"abcd");
        assert_eq!(packed_image(&plain).data(), b"abcd");
        let total = 4usize;
        #[cfg(target_endian = "little")]
        let tag = ((total << 1) | 0x01) as u8;
        #[cfg(target_endian = "big")]
        let tag = (total | 0x80) as u8;
        let short = [tag, b'a', b'b', b'c'];
        assert_eq!(packed_image(&short).data(), b"abc");
    }

    #[test]
    fn packed_image_rejects_bad_slices() {
        assert!(std::panic::catch_unwind(|| packed_image(&[])).is_err());
        #[cfg(target_endian = "little")]
        let external = [0x01u8, 0, 0, 0];
        #[cfg(target_endian = "big")]
        let external = [0x80u8, 0, 0, 0];
        assert!(std::panic::catch_unwind(|| packed_image(&external)).is_err());
        let mut truncated = [0u8; 4];
        truncated[..4].copy_from_slice(&datum::set_varsize_4b(8));
        assert!(std::panic::catch_unwind(|| packed_image(&truncated)).is_err());
    }

    #[repr(align(8))]
    struct Aligned([u8; 32]);

    fn oidvector_image(n: i32, total: usize) -> Aligned {
        let mut b = Aligned([0u8; 32]);
        b.0[..4].copy_from_slice(&datum::set_varsize_4b(total));
        b.0[4..8].copy_from_slice(&1i32.to_ne_bytes());
        b.0[8..12].copy_from_slice(&0i32.to_ne_bytes());
        b.0[12..16].copy_from_slice(&types_core::OIDOID.to_ne_bytes());
        b.0[16..20].copy_from_slice(&n.to_ne_bytes());
        b.0[24..28].copy_from_slice(&10u32.to_ne_bytes());
        b.0[28..32].copy_from_slice(&20u32.to_ne_bytes());
        b
    }

    #[test]
    fn oidvector_parts_checks_header_and_values() {
        let img = oidvector_image(2, 32);
        let (v, values) = oidvector_parts(crate::View::of(&img.0)).unwrap();
        assert_eq!(v.dim1, 2);
        assert_eq!(values, &[10, 20]);
        let too_many = oidvector_image(9, 32);
        assert!(oidvector_parts(crate::View::of(&too_many.0)).is_err());
        let bad_size = oidvector_image(2, 28);
        assert!(oidvector_parts(crate::View::of(&bad_size.0[..28])).is_err());
    }
}
