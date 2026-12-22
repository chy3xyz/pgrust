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

/// The safe slice twin of `VARATT_IS_1B_E`: byte 0 is the external/expanded tag.
#[inline]
fn image_is_1b_e(image: &[u8]) -> bool {
    match image.first() {
        Some(&b) => {
            #[cfg(target_endian = "little")]
            {
                b == 0x01
            }
            #[cfg(target_endian = "big")]
            {
                b == 0x80
            }
        }
        None => false,
    }
}

/// Whether `image` is a 1-byte-header inline (short) varlena, not 1B_E external/expanded.
#[inline]
pub(crate) fn image_is_short_inline(image: &[u8]) -> bool {
    image_is_short(image) && !image_is_1b_e(image)
}

/// `VARSIZE_1B` of a short-header image slice (total size including its 1-byte header).
#[inline]
pub(crate) fn image_varsize_1b(image: &[u8]) -> Option<usize> {
    let b = *image.first()?;
    #[cfg(target_endian = "little")]
    {
        Some(((b >> 1) & 0x7F) as usize)
    }
    #[cfg(target_endian = "big")]
    {
        Some((b & 0x7F) as usize)
    }
}

/// One native-endian `i32` at `off` in a byte slice, when all four bytes are present.
#[inline]
fn read_i32_ne(image: &[u8], off: usize) -> Option<i32> {
    let b = image.get(off..off + 4)?;
    Some(i32::from_ne_bytes([b[0], b[1], b[2], b[3]]))
}

/// `VARSIZE_4B` read from a byte slice when its 4-byte header is present.
#[inline]
pub(crate) fn image_4b_varsize(image: &[u8]) -> Option<usize> {
    image.get(..4)?;
    Some(image_varsize_4b(image))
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

/// A packed-varlena view over a non-NULL datum's inline varlena image (the
/// array-element / polymorphic by-value lane): the same `packed_image` bound as
/// the shim's image arguments, so external/compressed forms are rejected and an
/// inline image's declared size must fit the datum's own header-sized extent.
#[inline]
pub(crate) fn datum_packed<'a>(d: i64) -> ::fmgr::PackedVarlena<'a> {
    packed_image(varlena_image(d))
}

/// The external-expanded-array branch of `arg_array_dims`: a `View` whose image
/// holds an external expanded datum returns the live `ExpandedArrayHeader`
/// reference; any other tag returns `None`. The image slice is checked for the
/// 1B_E + expanded tag and for the embedded pointer's extent, nullness and
/// alignment before handing it to `arrayfuncs::expanded::expanded_array`
/// (which re-checks the header and asserts `EA_MAGIC`).
pub(crate) fn expanded_array_image<'a>(
    view: crate::View,
) -> Option<&'a arrayfuncs::expanded::ExpandedArrayHeader> {
    let image = view.bytes();
    let second = *image.get(1)?;
    if !image_is_1b_e(image) || !types_tuple::varatt::vartag_is_expanded(second) {
        return None;
    }
    let ptr_len = core::mem::size_of::<*mut arrayfuncs::expanded::ExpandedArrayHeader>();
    if image.len() < 2 + ptr_len {
        return None;
    }
    let mut pbytes = [0u8; core::mem::size_of::<usize>()];
    pbytes.copy_from_slice(&image[2..2 + ptr_len]);
    let ptr = usize::from_ne_bytes(pbytes);
    if ptr == 0
        || !ptr.is_multiple_of(core::mem::align_of::<arrayfuncs::expanded::ExpandedArrayHeader>())
    {
        return None;
    }
    // SAFETY: the view holds a live varlena datum image (shim boundary), its
    // first two bytes are the 1B_E external-expanded tag and its in-image pointer
    // is non-null/aligned and within the checked slice; the external expanded
    // object is live for the call. `expanded_array` re-validates the header form
    // and asserts `EA_MAGIC` before the reference is formed.
    let eah = unsafe {
        let d = datum::Datum::from_usize(image.as_ptr() as usize);
        let eah = arrayfuncs::expanded::expanded_array(d)?;
        &*eah
    };
    Some(eah)
}

fn oidvector_header(image: &[u8]) -> Option<types_array::oidvector> {
    Some(types_array::oidvector {
        vl_len_: read_i32_ne(image, 0)?,
        ndim: read_i32_ne(image, 4)?,
        dataoffset: read_i32_ne(image, 8)?,
        elemtype: read_i32_ne(image, 12)? as types_core::Oid,
        dim1: read_i32_ne(image, 16)?,
        lbound1: read_i32_ne(image, 20)?,
    })
}

fn oidvector_checked<'a>(
    view: crate::View,
) -> types_error::PgResult<(&'a types_array::oidvector, &'a [types_core::Oid], &'a [u8])> {
    let b = view.bytes();
    let hdr = core::mem::size_of::<types_array::oidvector>();
    if b.len() < hdr || !(b.as_ptr() as usize).is_multiple_of(core::mem::align_of::<types_array::oidvector>()) {
        return Err(nbt_compare::not_valid_oidvector());
    }
    let varsize = image_varsize_4b(b);
    if varsize < hdr || varsize > b.len() {
        return Err(nbt_compare::not_valid_oidvector());
    }
    let head = oidvector_header(b).ok_or_else(nbt_compare::not_valid_oidvector)?;
    nbt_compare::check_valid_oidvector(&head)?;
    if !types_array::vector_dim1_fits(varsize, head.dim1, core::mem::size_of::<types_core::Oid>()) {
        return Err(nbt_compare::not_valid_oidvector());
    }
    let n = head.dim1.max(0) as usize;
    let values_bytes = &b[hdr..varsize];
    let value_len = n * core::mem::size_of::<types_core::Oid>();
    if values_bytes.len() < value_len
        || !(values_bytes.as_ptr() as usize).is_multiple_of(core::mem::align_of::<types_core::Oid>())
    {
        return Err(nbt_compare::not_valid_oidvector());
    }
    let raw_values = &values_bytes[..value_len];
    // SAFETY: `b` holds the aligned 24-byte header and `raw_values` is the
    // validated, aligned in-slice values tail of `n` Oids; both borrow `b`.
    let (v, values) = unsafe {
        let v = &*(b.as_ptr() as *const types_array::oidvector);
        let values = core::slice::from_raw_parts(raw_values.as_ptr().cast::<types_core::Oid>(), n);
        (v, values)
    };
    Ok((v, values, raw_values))
}

/// An `oidvector` image (`ArgKind::I`, a 4-byte-header varlena) split into its
/// checked header and `dim1` Oid elements. The view's slice supplies both the
/// header bytes and the values tail; `check_valid_oidvector` and the
/// `vector_dim1_fits` bound are applied here exactly as the fmgr wrapper does,
/// so the returned references stay inside the slice.
pub(crate) fn oidvector_parts<'a>(
    view: crate::View,
) -> types_error::PgResult<(&'a types_array::oidvector, &'a [types_core::Oid])> {
    let (v, values, _) = oidvector_checked(view)?;
    Ok((v, values))
}

/// `hashoidvector` / `hashoidvectorextended`'s checked values bytes: the same
/// validation as `oidvector_parts`, then the exact `dim1 * sizeof(Oid)` bytes
/// hashed, strictly inside the image slice.
pub(crate) fn oidvector_value_bytes<'a>(view: crate::View) -> types_error::PgResult<&'a [u8]> {
    let (_, _, bytes) = oidvector_checked(view)?;
    Ok(bytes)
}

fn int2vector_header(image: &[u8]) -> Option<types_array::int2vector> {
    Some(types_array::int2vector {
        vl_len_: read_i32_ne(image, 0)?,
        ndim: read_i32_ne(image, 4)?,
        dataoffset: read_i32_ne(image, 8)?,
        elemtype: read_i32_ne(image, 12)? as types_core::Oid,
        dim1: read_i32_ne(image, 16)?,
        lbound1: read_i32_ne(image, 20)?,
    })
}

/// An `int2vector` image (`ArgKind::I`) split into its parsed header and `dim1`
/// i16 elements: structural validation first, then the allocation-size and
/// `vector_dim1_fits` bounds, then the aligned in-slice values slice.
pub(crate) fn int2vector_parts<'a>(
    view: crate::View,
) -> types_error::PgResult<(types_array::int2vector, &'a [i16])> {
    let b = view.bytes();
    let hdr = core::mem::size_of::<types_array::int2vector>();
    if b.len() < hdr {
        return Err(adt_int::not_valid_int2vector());
    }
    let head = int2vector_header(b).ok_or_else(adt_int::not_valid_int2vector)?;
    adt_int::check_valid_int2vector(head.ndim, head.dataoffset, head.elemtype)?;
    mcx::check_alloc_size(head.dim1.wrapping_mul(7).wrapping_add(1) as i64 as usize)?;
    let varsize = image_varsize_4b(b);
    if varsize < hdr
        || varsize > b.len()
        || !types_array::vector_dim1_fits(varsize, head.dim1, core::mem::size_of::<i16>())
    {
        return Err(adt_int::not_valid_int2vector());
    }
    let n = head.dim1.max(0) as usize;
    let values_bytes = &b[hdr..varsize];
    if values_bytes.len() < n * core::mem::size_of::<i16>()
        || !(values_bytes.as_ptr() as usize).is_multiple_of(core::mem::align_of::<i16>())
    {
        return Err(adt_int::not_valid_int2vector());
    }
    // SAFETY: `values_bytes` is the validated, aligned in-slice tail of `n`
    // i16 elements and borrows `b` for `'a`.
    let values = unsafe { core::slice::from_raw_parts(values_bytes.as_ptr().cast::<i16>(), n) };
    Ok((head, values))
}

#[cold]
#[inline(never)]
fn int8_transarray_error() -> Box<types_error::PgError> {
    Box::new(types_error::PgError::error(
        "expected 2-element int8 array",
    )) // alloc: Cold
}

/// The `{count, sum}` pair of an int8 transarray final (`int8_avg` /
/// `int2int4_sum`): normalizes a short-header image through `scratch_image`
/// (exactly a fresh 4B-header copy) and toasted/compressed forms through the
/// detoast seam, then validates the header size/hasnull and reads the two
/// fields by byte offset from the bounded slice (no raw pointer arithmetic).
fn int8_transdata_image(image: &[u8]) -> types_error::PgResult<(i64, i64)> {
    if image.len() < 12 || !image_is_plain(image) {
        return Err(int8_transarray_error());
    }
    let size = image_varsize_4b(image);
    if size < 12 || size > image.len() {
        return Err(int8_transarray_error());
    }
    let hasnull = read_i32_ne(image, 8).ok_or_else(int8_transarray_error)? != 0;
    if hasnull || size != 24 + 16 || image.len() < 24 + 16 {
        return Err(int8_transarray_error());
    }
    let ndim = read_i32_ne(image, 4).ok_or_else(int8_transarray_error)?;
    let off = 16 + 8 * ndim.clamp(0, 4) as usize;
    let slot = |k: usize| -> i64 {
        if off + 8 * (k + 1) <= 24 + 16 {
            let start = off + 8 * k;
            let b = &image[start..start + 8];
            i64::from_ne_bytes([b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7]])
        } else {
            0
        }
    };
    Ok((slot(0), slot(1)))
}

/// `int8_avg` / `int2int4_sum`'s transarray read: a plain 4B image is validated
/// in place; a short-header image is expanded into a fresh 4B-header scratch
/// image; external/compressed images detoast through the seam. All reads stay
/// inside the bounded slice.
pub(crate) fn int8_transdata<'m>(
    mcx: mcx::Mcx<'m>,
    view: crate::View,
) -> types_error::PgResult<(i64, i64)> {
    let image: &'m [u8] = view.bytes();
    if image.len() < 4 {
        return Err(int8_transarray_error());
    }
    if image_is_short(image) && !image_is_1b_e(image) {
        let total = image_varsize_1b(image).ok_or_else(int8_transarray_error)?;
        if total < 1 || total > image.len() {
            return Err(int8_transarray_error());
        }
        let full = crate::scratch_image(mcx, &image[1..total]);
        return int8_transdata_image(full);
    }
    if image_is_plain(image) {
        let size = image_varsize_4b(image);
        if size < 4 || size > image.len() {
            return Err(int8_transarray_error());
        }
        return int8_transdata_image(&image[..size]);
    }
    let flat = detoast_seams::detoast_attr::call(mcx, image)?;
    int8_transdata_image(&flat)
}

/// The full 4B-header image of a varlena argument viewed as an image slice:
/// plain 4B returns the bounded in-place image, short-header is rebuilt into a
/// fresh 4B-header scratch image, external/compressed detoasts through the seam
/// (or `open_image`'s 4B copy). Used by `gtsvectorout`.
pub(crate) fn detoasted_image<'m>(
    mcx: mcx::Mcx<'m>,
    view: crate::View,
) -> types_error::PgResult<&'m [u8]> {
    let image: &'m [u8] = view.bytes();
    match varlena::open_image(mcx, image)? {
        varlena::VarPayload::Detoasted(v) => Ok(v.leak()),
        varlena::VarPayload::Inline(payload) => {
            if image.len() >= 4 && image_is_plain(image) {
                let total = image_varsize_4b(image);
                if total == payload.len() + 4 && total <= image.len() {
                    return Ok(&image[..total]);
                }
            }
            Ok(crate::scratch_image(mcx, payload))
        }
    }
}

/// The full 4B-header image of `jsonpath_out` / `jsonpath_send`'s
/// `VarPayload`: a detoasted/expanded payload already carries its 4B header in
/// its `PgVec`; an inline payload is the payload slice of a 4B-header image, so
/// it is rebuilt as a full 4B image in the scratch context.
pub(crate) fn jsonpath_image<'a, 'mcx>(
    mcx: mcx::Mcx<'mcx>,
    jp: &'a varlena::VarPayload<'_, 'mcx>,
) -> &'a [u8]
where
    'mcx: 'a,
{
    match jp {
        varlena::VarPayload::Inline(payload) => crate::scratch_image(mcx, payload),
        varlena::VarPayload::Detoasted(v) => &v[..],
    }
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
        assert_eq!(oidvector_value_bytes(crate::View::of(&img.0)).unwrap(), &img.0[24..32]);
        let too_many = oidvector_image(9, 32);
        assert!(oidvector_parts(crate::View::of(&too_many.0)).is_err());
        let bad_size = oidvector_image(2, 28);
        assert!(oidvector_parts(crate::View::of(&bad_size.0[..28])).is_err());
    }

    #[repr(align(8))]
    struct Aligned16([u8; 32]);

    fn int2vector_image(n: i32, total: usize) -> Aligned16 {
        let mut b = Aligned16([0u8; 32]);
        b.0[..4].copy_from_slice(&datum::set_varsize_4b(total));
        b.0[4..8].copy_from_slice(&1i32.to_ne_bytes());
        b.0[8..12].copy_from_slice(&0i32.to_ne_bytes());
        b.0[12..16].copy_from_slice(&types_core::catalog::INT2OID.to_ne_bytes());
        b.0[16..20].copy_from_slice(&n.to_ne_bytes());
        b.0[24..26].copy_from_slice(&7i16.to_ne_bytes());
        b.0[26..28].copy_from_slice(&(-2i16).to_ne_bytes());
        b
    }

    #[test]
    fn int2vector_parts_checks_bounds_and_values() {
        let img = int2vector_image(2, 28);
        let (hdr, values) = int2vector_parts(crate::View::of(&img.0[..28])).unwrap();
        assert_eq!(hdr.dim1, 2);
        assert_eq!(values, &[7, -2]);
        let too_many = int2vector_image(9, 28);
        assert!(int2vector_parts(crate::View::of(&too_many.0[..28])).is_err());
        let truncated = int2vector_image(2, 28);
        assert!(int2vector_parts(crate::View::of(&truncated.0[..26])).is_err());
        assert!(int2vector_parts(crate::View::of(&[])).is_err());
    }

    #[repr(align(8))]
    struct Aligned40([u8; 40]);

    fn transarray_image(count: i64, sum: i64) -> Aligned40 {
        let mut b = Aligned40([0u8; 40]);
        b.0[..4].copy_from_slice(&datum::set_varsize_4b(40));
        b.0[4..8].copy_from_slice(&1i32.to_ne_bytes());
        b.0[24..32].copy_from_slice(&count.to_ne_bytes());
        b.0[32..40].copy_from_slice(&sum.to_ne_bytes());
        b
    }

    #[test]
    fn int8_transdata_reads_plain_and_short_transarrays() {
        let ctx = mcx::MemoryContext::new("raw transarray test");
        let mcx = ctx.mcx();
        let img = transarray_image(3, 42);
        assert_eq!(
            int8_transdata(mcx, crate::View::of(&img.0)).unwrap(),
            (3, 42)
        );
        let payload = &img.0[4..40];
        let short_total = 1 + payload.len();
        #[cfg(target_endian = "little")]
        let tag = ((short_total << 1) | 0x01) as u8;
        #[cfg(target_endian = "big")]
        let tag = (short_total | 0x80) as u8;
        let mut short = [0u8; 37];
        short[0] = tag;
        short[1..].copy_from_slice(payload);
        assert_eq!(
            int8_transdata(mcx, crate::View::of(&short)).unwrap(),
            (3, 42)
        );
        let bad = transarray_image(3, 42);
        assert!(int8_transdata(mcx, crate::View::of(&bad.0[..20])).is_err());
    }

    #[test]
    fn detoasted_image_returns_a_bounded_4b_image() {
        let ctx = mcx::MemoryContext::new("raw image test");
        let mcx = ctx.mcx();
        let mut plain = [0u8; 8];
        plain[..4].copy_from_slice(&datum::set_varsize_4b(8));
        plain[4..].copy_from_slice(b"abcd");
        let full = detoasted_image(mcx, crate::View::of(&plain)).unwrap();
        assert_eq!(full, &plain[..]);
        let payload = b"xyz";
        let short_total = 1 + payload.len();
        #[cfg(target_endian = "little")]
        let tag = ((short_total << 1) | 0x01) as u8;
        #[cfg(target_endian = "big")]
        let tag = (short_total | 0x80) as u8;
        let mut short = [0u8; 4];
        short[0] = tag;
        short[1..].copy_from_slice(payload);
        let full = detoasted_image(mcx, crate::View::of(&short)).unwrap();
        assert_eq!(full[..4], datum::set_varsize_4b(4 + payload.len()));
        assert_eq!(&full[4..], payload);
    }

    #[test]
    fn jsonpath_image_rebuilds_inline_as_full_4b_image() {
        let ctx = mcx::MemoryContext::new("raw jsonpath test");
        let mcx = ctx.mcx();
        let inline = varlena::VarPayload::Inline(b"abc");
        let full = jsonpath_image(mcx, &inline);
        assert_eq!(full[..4], datum::set_varsize_4b(7));
        assert_eq!(&full[4..], b"abc");
    }

    #[test]
    fn expanded_array_image_rejects_non_expanded_and_truncated_views() {
        let plain = [0u8; 8];
        assert!(expanded_array_image(crate::View::of(&plain)).is_none());
        #[cfg(target_endian = "little")]
        let external = [0x01u8, types_tuple::varatt::VARTAG_EXPANDED_RO];
        #[cfg(target_endian = "big")]
        let external = [0x80u8, types_tuple::varatt::VARTAG_EXPANDED_RO];
        // A truncated external-expanded image is rejected before any pointer read.
        assert!(expanded_array_image(crate::View::of(&external)).is_none());
        #[cfg(target_endian = "little")]
        let non_expanded = [0x01u8, types_tuple::varatt::VARTAG_INDIRECT, 0, 0, 0, 0, 0, 0, 0, 0];
        #[cfg(target_endian = "big")]
        let non_expanded = [0x80u8, types_tuple::varatt::VARTAG_INDIRECT, 0, 0, 0, 0, 0, 0, 0, 0];
        assert!(expanded_array_image(crate::View::of(&non_expanded)).is_none());
    }
}
