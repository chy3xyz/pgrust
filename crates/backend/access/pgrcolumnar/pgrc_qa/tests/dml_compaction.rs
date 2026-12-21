//! W9 targeted regression coverage for pgrcolumnar DML/DDL/compaction edge cases at the
//! storage-layer composition (writer -> publish -> reader), using the pgrc_qa rig.
//!
//! Covered here:
//! - delete-vector visibility (in-progress / committed / aborted compile), duplicate-mark
//!   idempotence and replace-not-stack DV compile, and compaction retiring a DV-marked part
//!   (including cleanup of the retired part and its DV sidecar);
//! - NULL / duplicate / empty-string / all-null-column round-trip across several parts, plus
//!   the zero-row writer's typed refusal at publish;
//! - metadata-only ADD/DROP COLUMN schema evolution in the manifest (EXT_SCHEMAS), old and new
//!   parts decoded under their own schemas, and reader schema_fingerprint validation.

use std::collections::BTreeMap;

use pgrc_format::class::{ColSchema, TypeSemantics};
use pgrc_format::dirlayout::{part_file_name, sidecar_file_name};
use pgrc_format::dml::{DvBlockKind, DvReader};
use pgrc_format::ident::schema_fingerprint;
use pgrc_format::manifest::{
    part_fingerprint, part_fingerprints, schemas, Manifest, MANIFESTF_SCHEMAS, PART_FLAG_COMPACTED,
    PART_FLAG_ROWMAP, PART_ROWMAP_FORM_SHIFT, PART_ROWMAP_GRANULES,
};
use pgrc_format::rowid::{align_up, ROWID_FIRST};
use pgrc_format::rowmap::{encode_runs, Opts};
use pgrc_format::sidecar::{SidecarFileHeader, SidecarKind};
use pgrc_format::wire::crc32c;
use pgrc_qa::adapters::{memdir_of, Probe};
use pgrc_qa::corpus::{
    append_rows_with_sources, decode_part, finish_with_sources, int8_fixture,
    open_writer as qa_open_writer, verify_manifest, Fixture, OracleVal, RowOracle,
};
use pgrc_qa::simvfs::SimVfs;
use pgrc_qa::{f64_col, int8_col, text_col};
use pgrc_read::manifest_walk::{resolve_effective, TableExpect};
use pgrc_read::ReadError;
use pgrc_write::cleanup::cleanup_dir;
use pgrc_write::elect::ReferenceCandidates;
use pgrc_write::ingest::RawDatum;
use pgrc_write::plan::PlanBuilder;
use pgrc_write::publish::{
    effective_manifest, publish_compile, publish_ext, BaseStats, TxnVerdict,
};
use pgrc_write::seal::PartSpec;
use pgrc_write::testkit::{
    append_int8_rows, finish_and_publish, mem_with_dir, open_writer, stamp, Kit, DB, DIR,
    RELFILENUMBER, SPC,
};
use pgrc_write::walsink::NoWal;
use pgrc_write::writer::{PartCutPolicy, SealEnv, TableWriter};
use pgrc_write::wvfs::WriteVfs;
use pgrc_write::{WriteError, WriteResult};

fn snapshot(vfs: &mut dyn WriteVfs, dir: &str) -> BTreeMap<String, Vec<u8>> {
    vfs.list_dir(dir)
        .expect("list dir")
        .into_iter()
        .map(|n| {
            let bytes = vfs.read_full(&format!("{dir}/{n}")).expect("read file");
            (n, bytes)
        })
        .collect()
}

fn dv_rows(payload: &[u8], part_no: u32, gen: u64, deleted: u64) -> Vec<(u32, Vec<u16>)> {
    let mut rd = DvReader::open(payload).expect("DV payload");
    assert_eq!(rd.header.part_no, part_no);
    assert_eq!(rd.header.gen, gen);
    assert_eq!(rd.header.deleted_rows, deleted);
    let mut out = Vec::new();
    while let Some(block) = rd.next_block().expect("DV block") {
        assert_eq!(block.kind, DvBlockKind::List, "small DV must be List");
        let mut rows = Vec::new();
        for pair in block.payload.as_chunks::<2>().0 {
            rows.push(u16::from_le_bytes(*pair));
        }
        out.push((block.granule, rows));
    }
    out
}

#[test]
fn delete_vector_visibility_replace_and_compaction_after_delete() {
    let fx = int8_fixture(
        "dml_compact",
        911,
        10,
        Vec::new(),
        PartCutPolicy::default(),
        |i| Some(i as i64),
    );
    let mut vfs = SimVfs::new();
    vfs.mkdir_path(&fx.dir).expect("mkdir");
    let mut probe = Probe::new(TxnVerdict::Aborted);
    probe.mark(100, TxnVerdict::InProgress);

    let mut w = qa_open_writer(&fx, 100).expect("open writer");
    append_rows_with_sources(&mut vfs, &mut w, &fx, 0, fx.rows(), &[&ReferenceCandidates])
        .expect("append base rows");
    finish_with_sources(&mut vfs, &mut w, &[&ReferenceCandidates]).expect("finish base");
    let base = w.publish(&mut vfs, &probe).expect("publish base");
    let spec = *w.spec();
    probe.mark(100, TxnVerdict::Committed);
    assert_eq!((base.gen, base.manifest.parts.len()), (1, 1));
    assert_eq!(base.manifest.parts[0].dv_gen, 0);
    let files = snapshot(&mut vfs, &fx.dir);
    assert_eq!(
        verify_manifest(&files, &base.manifest, &fx).expect("base decodes"),
        10
    );

    let mut nowal = NoWal;

    // A compile in progress is invisible on both the writer and reader walks; duplicate
    // marks are idempotent and the payload carries the exact deletion set.
    probe.mark(150, TxnVerdict::InProgress);
    let first_rows: &[(u32, u16)] = &[(0, 2), (0, 2), (0, 3)];
    let first_marks = [(0u32, first_rows)];
    let c1 = publish_compile(
        &mut vfs,
        &mut nowal,
        &fx.dir,
        &spec,
        &first_marks,
        150,
        &probe,
        BaseStats::None,
    )
    .expect("compile")
    .expect("a compile that adds rows publishes");
    assert_eq!(c1.gen, 2);

    let eff = effective_manifest(&mut vfs, &fx.dir, &probe, None)
        .expect("writer walk")
        .expect("gen1");
    assert_eq!(eff.header.gen, 1, "in-progress DV compile is invisible");
    let files = snapshot(&mut vfs, &fx.dir);
    let rdir = memdir_of(&files);
    match resolve_effective(&rdir, &probe, &TableExpect::default()) {
        Ok(Some(r)) => {
            assert_eq!(r.manifest.header.gen, 1);
            assert_eq!(r.walked_past, 1);
        }
        other => panic!("reader walk must see gen1, got {other:?}"),
    }

    probe.mark(150, TxnVerdict::Committed);
    let eff = effective_manifest(&mut vfs, &fx.dir, &probe, None)
        .expect("writer walk")
        .expect("gen2");
    assert_eq!(eff.header.gen, 2);
    let rec = eff.parts[0];
    assert_eq!(rec.dv_gen, 2);
    let dv2_name = sidecar_file_name(0, SidecarKind::Dv, 2);
    let dv2_file = vfs
        .read_full(&format!("{}/{}", fx.dir, dv2_name))
        .expect("DV sidecar");
    let (hdr, payload) = SidecarFileHeader::validate_file(&dv2_file).expect("DV envelope");
    assert_eq!(hdr.kind, SidecarKind::Dv.as_u16());
    assert_eq!(payload.len() as u64, rec.dv_len);
    assert_eq!(crc32c(payload), rec.dv_crc);
    assert_eq!(dv_rows(payload, 0, 2, 2), vec![(0, vec![2, 3])]);

    // An aborted compile stays invisible and cleanup reclaims its manifest and sidecar while
    // leaving the committed generation untouched.
    probe.mark(200, TxnVerdict::InProgress);
    let abort_rows: &[(u32, u16)] = &[(0, 7)];
    let abort_marks = [(0u32, abort_rows)];
    let c_abort = publish_compile(
        &mut vfs,
        &mut nowal,
        &fx.dir,
        &spec,
        &abort_marks,
        200,
        &probe,
        BaseStats::None,
    )
    .expect("aborted compile")
    .expect("publishes before abort");
    assert_eq!(c_abort.gen, 3);
    probe.mark(200, TxnVerdict::Aborted);
    let eff = effective_manifest(&mut vfs, &fx.dir, &probe, None)
        .expect("writer walk")
        .expect("gen2");
    assert_eq!(eff.header.gen, 2, "aborted compile must be invisible");
    let rep = cleanup_dir(&mut vfs, &mut nowal, &fx.dir, &probe).expect("cleanup aborted");
    assert!(rep.current_repointed, "CURRENT must repoint to gen2");
    assert!(
        rep.removed.iter().any(|n| n == "manifest-3.pgrcm"),
        "aborted manifest not reclaimed: {:?}",
        rep.removed
    );
    assert!(
        rep.removed.iter().any(|n| n == "part-0-dv-3.pgrcs"),
        "aborted DV sidecar not reclaimed: {:?}",
        rep.removed
    );
    assert!(
        !rep.removed.iter().any(|n| n == "part-0-dv-2.pgrcs"),
        "committed DV sidecar reclaimed: {:?}",
        rep.removed
    );

    // The next compile is replace-not-stack: seeded with {2,3}, re-marking 2 adds nothing and
    // 7 is added, so the payload is exactly {2,3,7}.
    probe.mark(250, TxnVerdict::InProgress);
    let next_rows: &[(u32, u16)] = &[(0, 2), (0, 7)];
    let next_marks = [(0u32, next_rows)];
    let c2 = publish_compile(
        &mut vfs,
        &mut nowal,
        &fx.dir,
        &spec,
        &next_marks,
        250,
        &probe,
        BaseStats::None,
    )
    .expect("compile over existing DV")
    .expect("a compile that adds rows publishes");
    assert_eq!(c2.gen, 3);
    probe.mark(250, TxnVerdict::Committed);
    let eff = effective_manifest(&mut vfs, &fx.dir, &probe, None)
        .expect("writer walk")
        .expect("gen3");
    assert_eq!(eff.header.gen, 3);
    assert_eq!(eff.parts[0].dv_gen, 3);
    let dv3_file = vfs
        .read_full(&format!(
            "{}/{}",
            fx.dir,
            sidecar_file_name(0, SidecarKind::Dv, 3)
        ))
        .expect("DV sidecar gen3");
    let (_, payload) = SidecarFileHeader::validate_file(&dv3_file).expect("DV envelope");
    assert_eq!(dv_rows(payload, 0, 3, 3), vec![(0, vec![2, 3, 7])]);

    // Compaction after the deletes: the survivors are re-sealed into a fresh part and the
    // DV-marked input (with its triplet) is retired.
    let survivors: Vec<i64> = (0..10i64).filter(|i| ![2, 3, 7].contains(i)).collect();
    assert_eq!(survivors, vec![0, 1, 4, 5, 6, 8, 9]);
    let surv_fx = Fixture {
        name: "dml_compact_survivors",
        dir: fx.dir.clone(),
        spc: fx.spc,
        db: fx.db,
        relfilenumber: fx.relfilenumber,
        schema: fx.schema.clone(),
        oracle: vec![survivors
            .iter()
            .map(|v| Some(OracleVal::Word(*v as u64)))
            .collect()],
        plans: Vec::new(),
        policy: PartCutPolicy::default(),
    };
    probe.mark(300, TxnVerdict::InProgress);
    let mut cw = qa_open_writer(&surv_fx, 300).expect("open compaction writer");
    append_rows_with_sources(
        &mut vfs,
        &mut cw,
        &surv_fx,
        0,
        surv_fx.rows(),
        &[&ReferenceCandidates],
    )
    .expect("append survivors");
    finish_with_sources(&mut vfs, &mut cw, &[&ReferenceCandidates]).expect("finish compaction");
    let map =
        encode_runs(&[(ROWID_FIRST, survivors.len() as u32)], Opts::default()).expect("row-ID map");
    let ids = [(ROWID_FIRST, ROWID_FIRST + align_up(10))];
    let (comp, out_no) = cw
        .publish_compact(
            &mut vfs,
            &probe,
            BaseStats::None,
            &[(0, 3)],
            (PART_ROWMAP_GRANULES, &map),
            &ids,
        )
        .expect("publish compaction");
    assert_eq!((comp.gen, out_no), (4, Some(1)));

    let eff = effective_manifest(&mut vfs, &fx.dir, &probe, None)
        .expect("writer walk")
        .expect("gen3");
    assert_eq!(eff.header.gen, 3, "in-progress compaction is invisible");
    assert_eq!(eff.parts[0].dv_gen, 3);

    probe.mark(300, TxnVerdict::Committed);
    let eff = effective_manifest(&mut vfs, &fx.dir, &probe, None)
        .expect("writer walk")
        .expect("gen4");
    assert_eq!(eff.header.gen, 4);
    assert_eq!(eff.parts.len(), 1);
    let out = eff.parts[0];
    assert_eq!((out.part_no, out.rows, out.dv_gen), (1, 7, 0));
    assert_eq!(
        out.flags,
        PART_FLAG_ROWMAP | (PART_ROWMAP_GRANULES << PART_ROWMAP_FORM_SHIFT) | PART_FLAG_COMPACTED
    );
    let files = snapshot(&mut vfs, &fx.dir);
    assert_eq!(
        verify_manifest(&files, &eff, &surv_fx).expect("compacted survivors decode"),
        7
    );
    let rdir = memdir_of(&files);
    match resolve_effective(&rdir, &probe, &TableExpect::default()) {
        Ok(Some(r)) => assert_eq!(r.manifest.header.gen, 4),
        other => panic!("reader walk must see gen4, got {other:?}"),
    }

    // End-of-recovery cleanup reclaims the retired input part and its DV sidecar, keeping the
    // compacted output.
    let rep = cleanup_dir(&mut vfs, &mut nowal, &fx.dir, &probe).expect("cleanup compacted");
    assert!(
        rep.removed.iter().any(|n| n == "part-0.pgrc"),
        "retired input part not reclaimed: {:?}",
        rep.removed
    );
    assert!(
        rep.removed.iter().any(|n| n == "part-0-dv-3.pgrcs"),
        "retired DV sidecar not reclaimed: {:?}",
        rep.removed
    );
    let files = snapshot(&mut vfs, &fx.dir);
    assert!(!files.contains_key("part-0.pgrc"));
    assert!(!files.contains_key("part-0-dv-3.pgrcs"));
    assert!(files.contains_key(&part_file_name(1)));
    let rdir = memdir_of(&files);
    match resolve_effective(&rdir, &probe, &TableExpect::default()) {
        Ok(Some(r)) => assert_eq!(r.manifest.header.gen, 4),
        other => panic!("reader walk must still see gen4 after cleanup, got {other:?}"),
    }
}

struct NullDupOracle {
    schema: Vec<ColSchema>,
}

impl RowOracle for NullDupOracle {
    fn schema(&self) -> &[ColSchema] {
        &self.schema
    }

    fn value(&self, col: usize, row: u64) -> Option<OracleVal> {
        match col {
            0 => match row % 6 {
                0 => Some(OracleVal::Word(7)),
                1 => None,
                2 => Some(OracleVal::Word(7)),
                3 => Some(OracleVal::Word(0)),
                4 => None,
                _ => Some(OracleVal::Word(u64::MAX)),
            },
            1 => match row % 5 {
                0 => Some(OracleVal::Bytes(b"dup".to_vec())),
                1 => None,
                2 => Some(OracleVal::Bytes(Vec::new())),
                3 => Some(OracleVal::Bytes(b"dup".to_vec())),
                _ => Some(OracleVal::Bytes(b"other".to_vec())),
            },
            _ => None,
        }
    }
}

#[test]
fn null_duplicate_and_empty_batch_roundtrip() {
    let schema = vec![int8_col(1), text_col(2), f64_col(3)];
    let oracle = NullDupOracle {
        schema: schema.clone(),
    };
    let fx = Fixture {
        name: "null_dup_empty",
        dir: "/qa/t912".to_string(),
        spc: 1663,
        db: 5,
        relfilenumber: 912,
        schema,
        oracle: Vec::new(),
        plans: Vec::new(),
        policy: PartCutPolicy {
            max_rows: 4,
            max_bytes: u64::MAX,
            cut_granule_rows: 1,
        },
    };
    // The fixture is non-vacuous: duplicates, NULL rows, an empty string and an all-NULL column.
    assert_eq!(oracle.value(0, 0), oracle.value(0, 2));
    assert!(oracle.value(0, 1).is_none());
    assert_eq!(oracle.value(1, 0), oracle.value(1, 3));
    assert_eq!(oracle.value(1, 2), Some(OracleVal::Bytes(Vec::new())));
    assert!((0..12).all(|r| oracle.value(2, r).is_none()));

    let mut vfs = SimVfs::new();
    vfs.mkdir_path(&fx.dir).expect("mkdir");
    let mut probe = Probe::new(TxnVerdict::Aborted);
    probe.mark(900, TxnVerdict::InProgress);
    let mut w = qa_open_writer(&fx, 900).expect("open writer");
    append_rows_with_sources(&mut vfs, &mut w, &oracle, 0, 12, &[&ReferenceCandidates])
        .expect("append rows");
    finish_with_sources(&mut vfs, &mut w, &[&ReferenceCandidates]).expect("finish");
    let out = w.publish(&mut vfs, &probe).expect("publish");
    probe.mark(900, TxnVerdict::Committed);
    assert!(
        out.manifest.parts.len() > 1,
        "the cut policy must produce several parts: {:?}",
        out.manifest
            .parts
            .iter()
            .map(|p| p.rows)
            .collect::<Vec<_>>()
    );
    assert_eq!(out.manifest.parts.iter().map(|p| p.rows).sum::<u64>(), 12);
    let files = snapshot(&mut vfs, &fx.dir);
    assert_eq!(
        verify_manifest(&files, &out.manifest, &oracle).expect("round-trip"),
        12
    );

    // A zero-row writer seals nothing and publish refuses typed before creating any file.
    let empty_fx = Fixture {
        name: "empty_batch",
        dir: "/qa/t913".to_string(),
        spc: 1663,
        db: 5,
        relfilenumber: 913,
        schema: vec![int8_col(1)],
        oracle: Vec::new(),
        plans: Vec::new(),
        policy: PartCutPolicy::default(),
    };
    let mut evfs = SimVfs::new();
    evfs.mkdir_path(&empty_fx.dir).expect("mkdir");
    let mut ew = qa_open_writer(&empty_fx, 950).expect("open empty writer");
    finish_with_sources(&mut evfs, &mut ew, &[&ReferenceCandidates]).expect("finish empty");
    assert!(ew.sealed_parts().is_empty());
    let err = ew
        .publish(&mut evfs, &Probe::new(TxnVerdict::Committed))
        .expect_err("an empty publish must refuse");
    match err {
        WriteError::Contract { detail } => {
            assert_eq!(detail, "publish with zero sealed parts")
        }
        other => panic!("unexpected empty-publish error: {other:?}"),
    }
    assert!(
        evfs.list_dir(&empty_fx.dir).expect("list").is_empty(),
        "an empty publish must leave no files"
    );
}

fn append_two(w: &mut TableWriter, vfs: &mut dyn WriteVfs, kit: &mut Kit, a: i64, b: i64) {
    let sources: [&dyn pgrc_write::elect::CandidateSource; 1] = [&kit.cands];
    let mut env = SealEnv {
        vfs,
        sources: &sources,
        resolver: &kit.resolver,
        shred: &mut kit.shred,
        shred_opts: &kit.opts,
    };
    w.append_row(
        &[RawDatum::Word(a as u64), RawDatum::Word(b as u64)],
        &mut kit.ext,
        &mut env,
    )
    .expect("append two-column row");
}

fn spec_for(cols: &[ColSchema]) -> PartSpec {
    PartSpec {
        spc: SPC,
        db: DB,
        relfilenumber: RELFILENUMBER,
        schema_fingerprint: schema_fingerprint(cols),
    }
}

#[test]
fn ddl_add_drop_column_manifest_evolution() {
    let one = vec![int8_col(1)];
    let two = vec![int8_col(1), int8_col(2)];
    let (fp1, fp2) = (schema_fingerprint(&one), schema_fingerprint(&two));
    let mut vfs = mem_with_dir();
    let mut kit = Kit::new();
    let probe = Probe::new(TxnVerdict::Committed);
    let mut nowal = NoWal;

    let mut w1 = open_writer(one.clone(), stamp(100, 1));
    append_int8_rows(&mut w1, &mut vfs, &mut kit, 4, |i| Some(10 + i as i64));
    let p1 = finish_and_publish(&mut w1, &mut vfs, &mut kit, &probe);
    assert_eq!(p1.manifest.header.schema_fingerprint, fp1);
    assert_eq!(p1.manifest.parts.len(), 1);

    // Metadata-only ADD COLUMN: publish the new schema and describe the old one.
    let mut edit_add = |_: Option<&Manifest>, b: &mut PlanBuilder<'_>| -> WriteResult<()> {
        b.describe(one.clone());
        Ok(())
    };
    let add = publish_ext(
        &mut vfs,
        &mut nowal,
        DIR,
        &spec_for(&two),
        200,
        &probe,
        BaseStats::None,
        &mut edit_add,
    )
    .expect("alter add publish");
    let m = &add.manifest;
    assert_eq!(m.header.schema_fingerprint, fp2);
    assert_ne!(m.header.flags & MANIFESTF_SCHEMAS, 0);
    let entries = schemas(m).expect("schemas record");
    assert_eq!(entries.len(), 1);
    assert_eq!(
        (entries[0].fingerprint, entries[0].runs.clone()),
        (fp1, vec![(0, 0)])
    );
    assert!(entries[0]
        .cols
        .iter()
        .all(|c| c.semantics == TypeSemantics::Opaque));
    assert_eq!(part_fingerprints(m).expect("part fingerprints"), vec![fp1]);

    // A part written after the ALTER takes the new schema; the old part keeps fp1.
    let mut w2 = open_writer(two.clone(), stamp(300, 1));
    for i in 0..3i64 {
        append_two(&mut w2, &mut vfs, &mut kit, 20 + i, 200 + i);
    }
    let p2 = finish_and_publish(&mut w2, &mut vfs, &mut kit, &probe);
    let m = &p2.manifest;
    assert_eq!(m.header.schema_fingerprint, fp2);
    assert_eq!(
        m.parts.iter().map(|p| p.part_no).collect::<Vec<_>>(),
        vec![0, 1]
    );
    assert_eq!(
        part_fingerprints(m).expect("part fingerprints"),
        vec![fp1, fp2]
    );
    assert_eq!(part_fingerprint(m, 1).expect("part 1 fingerprint"), fp2);
    assert_eq!(schemas(m).expect("schemas")[0].runs, vec![(0, 0)]);

    // Each part decodes under the schema it was written with.
    let b0 = vfs
        .read_full(&format!("{DIR}/{}", part_file_name(0)))
        .expect("part 0");
    let c0 = decode_part(&b0, &one, 100).expect("decode old-schema part");
    assert_eq!(c0.len(), 1);
    for (r, v) in c0[0].iter().enumerate() {
        assert_eq!(v, &Some(OracleVal::Word(10 + r as u64)));
    }
    let b1 = vfs
        .read_full(&format!("{DIR}/{}", part_file_name(1)))
        .expect("part 1");
    let c1 = decode_part(&b1, &two, 101).expect("decode new-schema part");
    assert_eq!(c1.len(), 2);
    for r in 0..3usize {
        assert_eq!(c1[0][r], Some(OracleVal::Word(20 + r as u64)));
        assert_eq!(c1[1][r], Some(OracleVal::Word(200 + r as u64)));
    }

    // The reader validates the header schema fingerprint against the table's expected schema.
    let files = snapshot(&mut vfs, DIR);
    let rdir = memdir_of(&files);
    match resolve_effective(
        &rdir,
        &probe,
        &TableExpect {
            relfilenumber: Some(RELFILENUMBER),
            schema_fingerprint: Some(fp2),
        },
    ) {
        Ok(Some(r)) => assert_eq!(r.manifest.header.gen, p2.gen),
        other => panic!("expected gen {} at fp2, got {other:?}", p2.gen),
    }
    match resolve_effective(
        &rdir,
        &probe,
        &TableExpect {
            relfilenumber: Some(RELFILENUMBER),
            schema_fingerprint: Some(fp1),
        },
    ) {
        Err(ReadError::OpenMismatch { field }) => {
            assert_eq!(field, "manifest schema_fingerprint")
        }
        other => panic!("expected OpenMismatch for stale schema, got {other:?}"),
    }

    // Metadata-only DROP COLUMN back to one column: header fp1, the two-column part is listed
    // under fp2, and the one-column part is back under the header schema.
    let mut edit_drop = |_: Option<&Manifest>, b: &mut PlanBuilder<'_>| -> WriteResult<()> {
        b.describe(two.clone());
        Ok(())
    };
    let drop = publish_ext(
        &mut vfs,
        &mut nowal,
        DIR,
        &spec_for(&one),
        400,
        &probe,
        BaseStats::None,
        &mut edit_drop,
    )
    .expect("alter drop publish");
    let m = &drop.manifest;
    assert_eq!(m.header.schema_fingerprint, fp1);
    assert_eq!(
        m.parts.iter().map(|p| p.part_no).collect::<Vec<_>>(),
        vec![0, 1]
    );
    assert_eq!(
        part_fingerprints(m).expect("part fingerprints"),
        vec![fp1, fp2]
    );
    let entries = schemas(m).expect("schemas");
    assert_eq!(entries.len(), 1);
    assert_eq!(
        (entries[0].fingerprint, entries[0].runs.clone()),
        (fp2, vec![(1, 1)])
    );
}
