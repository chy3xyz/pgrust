//! jsonbsubs.c exec half: JsonbSubWorkspace + check_subscripts (the INT4→text
//! conversion and expectArray determination); fetch/assign primitives live in
//! adt_jsonb::subs.

use core::ptr::NonNull;

use datum::{Datum, NullableDatum};
use types_core::{Oid, INT4OID};
use types_error::{PgError, PgResult, ERRCODE_NULL_VALUE_NOT_ALLOWED};

use crate::arrayops::{res_mcx, ResMcx};

pub struct JsonbSbsState {
    pub isassignment: bool,
    pub expect_array: bool,
    pub nupper: u32,
    pub upperindex: NonNull<NullableDatum>,
    pub index_oids: NonNull<Oid>,
    pub index: NonNull<Datum>,
    pub replace: NullableDatum,
    pub prev: NullableDatum,
    pub resmcx: ResMcx,
}

impl JsonbSbsState {
    /// Compile-allocated per-subscript workspace, all `nupper` elements long.
    fn workspace(&self) -> (&[NullableDatum], &[Oid]) {
        let n = self.nupper as usize;
        // SAFETY: compile initializes all three arrays with nupper slots; the
        // state is exclusively owned and immutable for this borrow.
        unsafe {
            (
                core::slice::from_raw_parts(self.upperindex.as_ptr(), n),
                core::slice::from_raw_parts(self.index_oids.as_ptr(), n),
            )
        }
    }

    /// Mutable workspace split: upper/oids immutable, converted index mutable.
    fn workspace_mut(&mut self) -> (&[NullableDatum], &[Oid], &mut [Datum]) {
        let n = self.nupper as usize;
        // SAFETY: compile initializes all three arrays with nupper slots; the
        // arrays are disjoint allocations owned exclusively by this state.
        unsafe {
            (
                core::slice::from_raw_parts(self.upperindex.as_ptr(), n),
                core::slice::from_raw_parts(self.index_oids.as_ptr(), n),
                core::slice::from_raw_parts_mut(self.index.as_ptr(), n),
            )
        }
    }

    /// Converted subscript index array written by `check_subscripts`.
    fn index_image(&self) -> &[Datum] {
        // SAFETY: compile initializes `index` with nupper slots; the state is
        // exclusively owned and immutable for this borrow.
        unsafe { core::slice::from_raw_parts(self.index.as_ptr(), self.nupper as usize) }
    }
}

#[track_caller]
#[cold]
fn null_subscript_error() -> Box<PgError> {
    Box::new(
        PgError::error("jsonb subscript in assignment must not be null".to_string())
            .with_sqlstate(ERRCODE_NULL_VALUE_NOT_ALLOWED),
    )
}

pub fn check_subscripts(st: &mut JsonbSbsState) -> PgResult<bool> {
    let n = st.nupper as usize;
    let expect_array = {
        let (upper, oids) = st.workspace();
        n > 0 && !upper[0].isnull && oids[0] == INT4OID
    };
    if expect_array {
        st.expect_array = true;
    }

    let mcx = res_mcx(&st.resmcx);
    let isassignment = st.isassignment;
    let (upper, oids, index) = st.workspace_mut();
    for i in 0..n {
        if upper[i].isnull {
            if isassignment {
                return Err(null_subscript_error());
            }
            return Ok(false);
        }
        if oids[i] == INT4OID {
            let mut buf = [0u8; 12];
            let len = numutils::pg_ltoa(upper[i].value.as_i32(), &mut buf);
            let t = varlena::cstring_to_text(mcx, &buf[..len])?;
            index[i] = types_fmgr::varlena_result(t);
        } else {
            index[i] = upper[i].value;
        }
    }
    Ok(true)
}

pub fn fetch(st: &mut JsonbSbsState, cur: NullableDatum) -> PgResult<NullableDatum> {
    debug_assert!(!cur.isnull);
    let mcx = res_mcx(&st.resmcx);
    adt_jsonb::subs::subscript_fetch(mcx, cur.value, st.index_image())
}

// jsonb_subscript_fetch_old: the regular fetch, except a null jsonb yields a
// null element and the result lands in prev (C prevvalue/prevnull). C reads
// the raw sbsrefstate->upperindex datums here; that coincides with the
// converted workspace index for text subscripts (the only shape that can
// reach the old-fetch with a live value) and reading the raw int4 datum as a
// text pointer is not reproducible in Rust, so this uses the converted index.
pub fn fetch_old(st: &mut JsonbSbsState, cur: NullableDatum) -> PgResult<()> {
    if cur.isnull {
        // whole jsonb is null, so any element is too
        st.prev = NullableDatum::null();
    } else {
        let mcx = res_mcx(&st.resmcx);
        st.prev = adt_jsonb::subs::subscript_fetch(mcx, cur.value, st.index_image())?;
    }
    Ok(())
}

pub fn assign(st: &mut JsonbSbsState, cur: NullableDatum) -> PgResult<NullableDatum> {
    let mcx = res_mcx(&st.resmcx);
    let d =
        adt_jsonb::subs::subscript_assign(mcx, cur, st.expect_array, st.index_image(), st.replace)?;
    Ok(NullableDatum {
        value: d,
        isnull: false,
    })
}
