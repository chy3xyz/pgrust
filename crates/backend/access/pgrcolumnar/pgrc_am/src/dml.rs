//! # dml — the pgrcolumnar trickle-DML AM-face notes and the S3b producer-payload contract
//!
//! The former M5e-SCOUT refusal scaffold (`TrickleOp::Merge` / `trickle_unsupported`)
//! was removed when MERGE, UPDATE, DELETE and INSERT ... ON CONFLICT DO NOTHING
//! were admitted through `pgrc_front::dml`: pgrcolumnar has no unique or
//! exclusion indexes, so MERGE routes its INSERT/UPDATE/DELETE actions through
//! the existing tableam arms (segment heap + Stage B tombstones) and
//! ON CONFLICT DO NOTHING runs as a plain insert (the speculative tableam arms
//! are no-op wrappers). ON CONFLICT DO UPDATE remains a typed 0A000 refusal in
//! `pgrc_front::route::admit_insert` (no arbiter exists).
//!
//! The write-side dispatch sites remain `crates/backend/access/table/tableam/src/lib.rs`
//! (`table_tuple_insert` / `table_multi_insert` / `table_finish_bulk_insert`,
//! `table_tuple_update`, `table_tuple_delete`, `table_tuple_lock`). The
//! `pgrc_write::dml` producer payload decodes through the S3b consumer face
//! tested below.

#[cfg(test)]
mod dml_scaffold_tests {
    use pgrc_scan::PartDeletes;
    use pgrc_write::dml::{DvCompile, DvTriplet};

    #[test]
    fn producer_payload_decodes_through_the_s3b_consumer_face() {
        // The DM-2 contract boundary end-to-end at crate grain: the
        // `pgrc_write::dml::DvCompile` producer's payload + minted triplet
        // decode through the LANDED S3b consumer exactly as
        // `crate::scan`'s manifest-triplet validation hands them over.
        let mut c = DvCompile::new();
        c.mark(3, 7);
        c.mark(3, 4090);
        for r in 0..600u16 {
            c.mark(11, r);
        }
        let payload = c.encode(42, 5).expect("encode");
        let triplet = DvTriplet::for_payload(5, &payload);
        // The caller-side checks scan.rs performs before decode:
        assert_eq!(payload.len() as u64, triplet.dv_len);
        assert_eq!(pgrc_format::wire::crc32c(&payload), triplet.dv_crc);
        let deletes =
            PartDeletes::from_dv_payload(&payload, 42, triplet.dv_gen, 16).expect("decode");
        assert_eq!(deletes.deleted_rows, 602);
        let sparse = deletes.granule_mask(3).expect("granule 3");
        assert!(PartDeletes::is_deleted(sparse, 7));
        assert!(PartDeletes::is_deleted(sparse, 4090));
        assert!(!PartDeletes::is_deleted(sparse, 8));
        let dense = deletes.granule_mask(11).expect("granule 11");
        assert!(PartDeletes::is_deleted(dense, 599));
        assert!(!PartDeletes::is_deleted(dense, 600));
        assert!(deletes.granule_mask(0).is_none());
        // Identity mismatches refuse typed (the corruption posture):
        assert!(PartDeletes::from_dv_payload(&payload, 41, triplet.dv_gen, 16).is_err());
        assert!(PartDeletes::from_dv_payload(&payload, 42, 4, 16).is_err());
        assert!(PartDeletes::from_dv_payload(&payload, 42, triplet.dv_gen, 11).is_err());
    }
}
