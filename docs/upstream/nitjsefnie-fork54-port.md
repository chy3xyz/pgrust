# W267: trial port of Group 1 backup/PITR tooling to Nitjsefnie/pgrust `v0.4-beta-fork.54`

Date: 2027-01-02. Status: **assessment only**. The trial branch below is
local evidence and was not pushed to Nitjsefnie/pgrust. No issue or PR was
opened there; the drafts are in
[the issue draft](nitjsefnie-fork54-issue-draft.md) and
[the PR draft](nitjsefnie-fork54-pr-draft.md).

## Verdict

The Group 1 host-side backup/PITR bundle is **functionally portable as copied**
— all 13 standalone offline test suites pass on the Nit baseline with 2,334
assertions and no source edits — but it is **not submittable as-is** because it
trips Nit's repository gates and assumes a host/systemd layout that the Nit
baseline does not ship.

- **Tests**: 13/13 standalone offline suites PASS, 0 FAIL, 2,334 assertions.
  `bash -n` passes 31/31 shell files, `shellcheck` returns 0 on the 31 shell
  files, and `perl -c` passes 3/3 Perl files. `test_offsite_worm_fixture_provider.sh`
  is a fixture-provider CLI, not a standalone test; its 45 fixture cases pass
  inside `test_offsite_worm.sh` (300 passed, 0 failed). The raw first log
  recorded a standalone invocation of it as rc=2 because it exits 2 on a
  missing subcommand by design; see `results/group1-tests-summary.txt` in the
  evidence directory.
- **Size gate (Nit `size-ratchet` v5.0.0)**: 28 of 31 `.sh` files exceed the
  500-line ceiling for new `source` files (14 production scripts and 14 test
  scripts). Even a naive 500-line slice needs at least 106 shell files (75
  additional files) before shared helpers; the three `.sh` files at or under
  500 lines still fail the comment gate below.
- **Comment gate (Nit `comment-ratchet` v3.2.0)**: 17 of 31 `.sh` files make
  the shell lexer refuse measurement (`[[ =~ ]] regex operand refuses`), which
  fails the whole measurement run. Of the 14 measurable files, 13 are between
  3.34% and 7.30%, and `scripts/ops/mac_key_lib.sh` is 19.69%, above the 15%
  target for an unrecorded file.
- **Nit contributor gates**: no claim issue yet, PR template requires `Fixes #N`
  with the issue assigned to the PR author, and Nit's CI has no job that runs a
  `scripts/ops` shell test suite. The trial branch is pinned to the tag, while a
  real PR must be rebased onto current main per the freshness check.
- **Runtime/layout mismatch**: `deploy/backup` and the runbook assume a host
  install at `/opt/pgrust`, `/etc/pgrust/backup.env`, and
  `/var/lib/pgrust-backup`, with systemd timers. Nit is Docker-first with
  pgrust binaries under `/usr/local/pgrust/bin` and official PostgreSQL 18.7
  tools under `/usr/lib/postgresql/18/bin`; its runtime image does not install
  `python3`, `perl`, or the `openssl` CLI.
- **Recommendation**: do not open a PR with the 46-file copy. Open (after the
  owner's review) the issue draft to confirm scope and the preferred gate
  compliance route — splitting/rewriting shell modules, or a maintainer-approved
  gate change — and only then prepare small PRs that pass every gate from the
  first commit.

## Baseline and trial branch

- Nit baseline: annotated tag `v0.4-beta-fork.54`, commit
  `ae3eb7594dda2d200f0f367acd129c5cd1435a92` ("ci: tighten comment-ratchet
  records"). Version constants in `<nit>/crates/backend/utils/misc/guc_tables/src/consts.rs`:
  `PG_VERSION_NUM = 180007`, `PG_COMPAT_VERSION = "18.7"`,
  `PGRUST_VERSION = "0.4-beta"`.
- Trial clone/branch: local branch `w267/g1-deploy-backup-port` at commit
  `785e4f4f72a133b125df39c1370f2eda73a6210a`, one commit on top of the tag.
  No remote was updated.
- Trial branch manifest: 46 files, 52,248 inserted lines, byte-identical to
  `chy3xyz/pgrust` main `8ad34fa2c3c85778affbeb09c7e9b2740288629e` for all 46
  paths (SHA-256 manifest in `results/g1-files.sha256`; patch in
  `results/g1-trial-port.patch`, SHA-256
  `5e319fca73d69a2d8a397697db2321896d6baeadb1b10a2476f5c980fe14e416`).
- Evidence directory:
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w267-nit-port/`
  (`nit/` clone plus `results/`).

### Copied file set

| Category | Files | Lines | Notes |
| --- | ---: | ---: | --- |
| `deploy/backup` units/timer/env | 11 | 808 | 5 services (508), 5 timers (105), 1 env example (195) |
| production shell | 17 | 30,834 | includes 2 shared libs and 2 provider scripts |
| test shell | 14 | 15,934 | includes the fixture-provider helper |
| Perl helpers/fixture | 3 | 1,211 | `hmac_sha256_file.pl`, `offsite_worm_json.pl`, `scripts/ops/fixtures/fake_aws_s3api.pl` |
| `docs/runbooks/backup-restore-pitr.md` | 1 | 3,461 | heavily cross-referenced to repo-only docs and W266-era drills |
| **Total** | **46** | **52,248** | |

The copied set is exactly the Group 1 backup/PITR bundle from the fork:
`deploy/backup/*` (11 files), 17 production `.sh` scripts in `scripts/ops/`,
14 `scripts/ops/test_*.sh` suites, 2 Perl helpers plus one Perl fixture, and
the backup/PITR runbook.

## Offline verification on the Nit baseline

Every suite was run directly from the Nit trial clone with host tools only
(bash 3.2.57, OpenSSL 4.1.1, Perl 5.34.1, Python 3.9.6, `shasum`/`sha256sum`);
no server, Docker daemon, network, or Nit-built binary was used.

| Suite | Result |
| --- | --- |
| `scripts/ops/test_backup_cadence.sh` | 61 passed, 0 failed |
| `scripts/ops/test_backup_encryption.sh` | 70 passed, 0 failed |
| `scripts/ops/test_backup_keyring.sh` | 145 passed, 0 failed |
| `scripts/ops/test_backup_immutable_kms.sh` | 89 passed, 0 failed |
| `scripts/ops/test_basebackup_crypt.sh` | 317 passed, 0 failed |
| `scripts/ops/test_offsite_worm.sh` | 300 passed, 0 failed (45 fixture-provider cases) |
| `scripts/ops/test_offsite_worm_s3_provider.sh` | 272 passed, 0 failed |
| `scripts/ops/test_pitr_cadence.sh` | 141 passed, 0 failed |
| `scripts/ops/test_pitr_drill.sh` | 89 cases passed |
| `scripts/ops/test_pitr_encrypted_cadence.sh` | 341 passed, 0 failed |
| `scripts/ops/test_prune_backup_stores.sh` | 121 passed, 0 failed |
| `scripts/ops/test_prune_backup_systemd_units.sh` | 206 passed, 0 failed |
| `scripts/ops/test_wal_archive_crypt.sh` | 182 passed, 0 failed |
| **Total (13 standalone suites)** | **2,334 passed, 0 failed** |

Static checks on the copied files:

- `bash -n`: 31/31 shell files OK.
- `shellcheck` 0.12.0: all 31 shell files, rc=0 (no output).
- `perl -c`: 3/3 Perl files syntax OK.

The fixture-provider note matters for Nit review: our
`scripts/release/check_packaged_payload.sh` explicitly skips
`test_offsite_worm_fixture_provider.sh` when counting standalone test suites
(lines 213 and 228), because it is a helper with a `put|stat|get|list`
subcommand CLI and is invoked by `test_offsite_worm.sh`. Running it with no
arguments fails with exit 2 and `missing subcommand`; that was the only
non-zero result in the first raw run (`results/group1-tests.log`) and is not a
test failure. The corrected summary is in `results/group1-tests-summary.txt`.

This round did not build or start the Nit server, run Docker, or execute any
live backup/PITR drill. The passing suites use stubbed binaries and fixtures;
they establish shell/test portability, not runtime behavior of a Nit-built
server.

## Nit gate measurements

Both gates read Git-tracked files and run in the `ci-gate` aggregate. The
metrics below were computed on the 46 files staged in the trial clone using
the exact action code checked out locally: `size-ratchet` v5.0.0 and
`comment-ratchet` v3.2.0. For the comment gate, a full import needed Python
3.12; the Python 3.9 system interpreter cannot compile the action's Rust regex
definition, so the authoritative run used the available Python 3.12 with the
action's own `comment_share.measure_files`. The raw output is
`results/comment-share-python312.txt`.

### Size gate (`size-ratchet`)

Nit's size gate types `.sh` as `source` with a default 500-line ceiling;
Markdown, `.pl`, `.service`, `.timer`, and `.example` files have no type and
are ignored under `unclassified: ignore`. Baseline
`<nit>/.github/size-baseline.json`
has 1,707 records and only one `.sh` record
(`crates/_support/seams_init/tests/lint-alloc.sh`); new files get no relief
from the baseline.

- 28/31 `.sh` files exceed 500 lines: 14 production and 14 test files.
- The only three `.sh` files within 500 lines are `mac_key_lib.sh` (337),
  `offsite_worm_lib.sh` (425), and `prune_backup_stores_systemd.sh` (202);
  all three still fail the comment gate (below).
- A naive line split into ≤500-line files needs at least **106 shell files**
  from the current 31: 14 production over-limit files become at least 66
  segments (52 extra files), 14 test over-limit files become at least 37
  segments (23 extra files), plus the 3 under-limit files. This is a lower
  bound; real shell modules need function extraction and shared libraries.

Over-limit files and line counts:

```text
production (14):
  backup_cadence.sh            2595    backup_keyring.sh            4567
  backup_logical.sh            1991    basebackup_crypt.sh          2374
  offsite_worm.sh              1391    offsite_worm_local_provider.sh 688
  offsite_worm_s3_provider.sh  1591    pitr_cadence.sh              3330
  pitr_drill.sh                2183    pitr_encrypted_cadence.sh    3156
  prune_backup_stores.sh       1992    rekey_backup_envelope.sh      769
  restore_drill.sh             1352    wal_archive_crypt.sh         1891
tests (14):
  test_backup_cadence.sh       1237    test_backup_encryption.sh    1159
  test_backup_immutable_kms.sh 1251    test_backup_keyring.sh       1385
  test_basebackup_crypt.sh     1494    test_offsite_worm.sh         1124
  test_offsite_worm_fixture_provider.sh 831
  test_offsite_worm_s3_provider.sh 996
  test_pitr_cadence.sh         1488    test_pitr_drill.sh            534
  test_pitr_encrypted_cadence.sh 1652  test_prune_backup_stores.sh   957
  test_prune_backup_systemd_units.sh 856
  test_wal_archive_crypt.sh     970
```

### Comment gate (`comment-ratchet`)

Nit's comment gate measures comment bytes over non-whitespace UTF-8 bytes per
file, targets 15%, and treats it as a whole-run error when a tracked shell
file contains a construct its shell lexer refuses. The README states that
malformed source and refused constructs fail the run and the source must be
rewritten before retrying.

- **17/31 shell files refused** (`MeasurementError: ... [[ =~ ]] regex operand
  refuses`): `backup_cadence.sh`, `backup_keyring.sh`, `backup_logical.sh`,
  `basebackup_crypt.sh`, `offsite_worm_lib.sh`, `offsite_worm_s3_provider.sh`,
  `pitr_cadence.sh`, `pitr_drill.sh`, `pitr_encrypted_cadence.sh`,
  `prune_backup_stores.sh`, `prune_backup_stores_systemd.sh`,
  `rekey_backup_envelope.sh`, `restore_drill.sh`,
  `test_offsite_worm_fixture_provider.sh`, `test_prune_backup_stores.sh`,
  `test_prune_backup_systemd_units.sh`, `wal_archive_crypt.sh`.
  Because `comment_share.measure_files` raises on the first refusal, the check
  exits non-zero on the copied tree even before line-share evaluation.
- **14 measurable files**: 13 are 3.34%–7.30%; `scripts/ops/mac_key_lib.sh` is
  19.69% (`1733` comment bytes / `8802` non-whitespace bytes), above the 15%
  target. A new/unrecorded file above target cannot be fixed by adding a
  records entry for a PR ("trim the file, never record it"), and the baseline
  has no `.sh` entries under `scripts/ops`.

The authoritative per-file output is in `results/comment-share-python312.txt`.
Even the three ≤500-line shell files cannot pass as-is: `offsite_worm_lib.sh`
and `prune_backup_stores_systemd.sh` are refused, and `mac_key_lib.sh` is
over 15%. Only the 11 deploy unit/timer/env files, the 3 Perl files, and the
Markdown file are untyped or unsupported by these two gates — and the Markdown
file has stale repository references (see adaptation list).

## Adaptation checklist

### 1. Repository gates and contribution contract (blocking)

1. Do not port the 46 files in one commit. Split shell files and tests into
   modules of at most 500 lines; rewrite `[[ =~ ]]` uses (for example to
   `grep -Eq`, `case`, or a quoted helper) so the comment lexer can classify
   every file; keep each new file at or below 15% comment share. A naive line
   split is not enough because shell functions and CLI parsing need extracted
   shared modules.
2. Confirm with the maintainer whether the intended route is splitting
   everything under the gates, or a gate policy change (for example an
   `overrides`/`exclude` change in the Nit workflows). The latter changes
   `.github` files and should not be assumed.
3. Follow Nit's contribution contract: `/claim` an open issue first, ensure
   the issue is assigned to the PR author, put `Fixes #N` in the PR's
   "Related Issues and Pull Requests" section, use one logical change per
   commit with Conventional Commits, include the model trailer on every
   agent-written commit (`Co-Authored-By: <Model Name> <noreply@example.com>`),
   fill the fixed PR template sections, and rebase onto current main so the
   freshness check passes.
4. Note that Nit's CI has no shell test job today; `tests.yml` runs Rust tests
   and the only `shellcheck` invocation is for `.githooks`,
   `<nit>/.github/scripts`, and `<nit>/benchmarks/instructions/budget` in
   `<nit>/.github/workflows/actionlint.yml`. Adding tests to
   `scripts/ops` will not run in hosted CI unless a new lane is added or
   maintainers agree to add one. Local evidence must be reported honestly in
   the PR's Testing section.

### 2. Layout and deployment model

- The 11 `deploy/backup` files target a host-native install:
  `ExecStart=/opt/pgrust/scripts/ops/...`, `Documentation=file:/opt/pgrust/docs/runbooks/backup-restore-pitr.md`,
  config at `/etc/pgrust/backup.env`, state at `/var/lib/pgrust-backup`, and
  backup roots under `/var/backups/pgrust`. The env example and units also
  reference `/etc/pgrust-backup/*` secrets and `PG_BIN=/usr/lib/postgresql/18/bin`.
- Nit is Docker-first. `<nit>/docker/pgrust/Dockerfile` installs pgrust
  binaries under `/usr/local/pgrust/bin` (with `share` under
  `/usr/local/pgrust/bin/share`), copies official PostgreSQL 18.7 client and
  maintenance tools (including `pg_basebackup`, `pg_verifybackup`, `pg_waldump`,
  `pg_checksums`, `psql`, `pg_dump`, `pg_restore`) into
  `/usr/lib/postgresql/18/bin`, and uses `postgres` user/group 999 with data at
  `/var/lib/postgresql/data`. The server entrypoint is the pgrust image's
  `docker-entrypoint.sh`.
- Before porting units/runbook, decide whether they are documented as
  host-side systemd jobs operating on mounted/published volumes or adapted to
  container/sidecar deployment. At minimum, adapt `Documentation=` paths,
  `ExecStart`, env paths, mount requirements, and installation instructions;
  do not present the systemd units as working inside the pgrust runtime
  container.

### 3. Host tool requirements versus runtime image

The copied scripts assume a host or tools environment with bash 3.2+,
OpenSSL CLI, Perl core modules (`JSON::PP`, `Time::Local`, `IO::Handle`),
`sha256sum`/`shasum`, `tar`, and in several places `python3`. Usage in the
copied set:

- production shell: 11 scripts invoke `python3` (often as JSON/date/fsync
  helpers with shell fallbacks, but `pitr_cadence.sh` requires Python when the
  built-in manifest verifier is used without `pg_verifybackup`); 10 invoke
  `perl`; 7 invoke `openssl`; 12 use `sha256sum`/`shasum`; 5 use `tar`;
  `offsite_worm_s3_provider.sh` uses the `aws` CLI (configurable) and Perl.
- test suites: 7 invoke `python3`; 3 tests hard-require `python3`
  (`test_backup_cadence.sh`, `test_pitr_cadence.sh`,
  `test_pitr_encrypted_cadence.sh`), `test_basebackup_crypt.sh` skips its tar
  traversal fixtures without it; one test references `jq`; 7 invoke `perl`,
  6 invoke `openssl`.

The Nit runtime package list installs runtime libraries (`libssl3t64`,
`libicu76`, `libxml2`, etc.) but not `python3`, `perl`, the `openssl` CLI,
`jq`, or `aws`. Ported documentation must make the host-side tool requirement
explicit (or the scripts must be made dependency-free); they cannot be assumed
to run inside the shipped runtime image.

### 4. PostgreSQL 18.7 and pgrust-specific paths

- Native mode targets PostgreSQL major 18 (`REQUIRED_PG_MAJOR=18` in
  `pitr_drill.sh`, `pitr_encrypted_cadence.sh`, `backup_logical.sh`, and
  `restore_drill.sh`), so Nit's 18.7 version is accepted by the major-version
  checks. The copied tests already mix `18.6` and `18.7`/`180007` stub
  fixtures. The 8 `18.6` text occurrences are confined to test stubs and two
  runbook lines; they should be cleaned up for Nit consistency but are not
  runtime version pins.
- Experimental `--mode pgrust --experimental-pgrust-pitr` (gated, never
  production evidence) targets the fork's pgrust self-PITR/WALGEN/`.pgrc`
  expectations and a pgrust artifact layout. Nit's `crates/bin` contains
  `fuzzgen initdb pagemask pg_combinebackup pg_isready pg_walsummary psql
  waldesc`; it does not contain a pgrust `pg_checksums` binary. Nit has
  pgrcolumnar `WALGEN` and `pgrust.pgrc_archive_parts`/`pgrc_parts_in_wal`
  code, but the copied self-PITR cadence and its `.pgrc` record checks were
  not validated against Nit's implementation. Keep this mode explicitly
  gated/experimental and document that it is unvalidated on Nit; do not
  advertise production support.
- `test_pitr_drill.sh` can point `--target-flavor pgrust` at a share tree with
  `postgres.bki` and `timezone/` next to the target bin or via
  `--target-pgrust-sharedir`; Nit's container layout puts share under
  `/usr/local/pgrust/bin/share`. This looks structurally compatible but
  requires a live smoke test on a Nit-built image, which was not run here.
- `wal_archive_crypt.sh` filename validation accepts 24-hex segment names and
  24-hex + 8-hex `.pgrc` names; its tests exercise `.pgrc` acceptance and
  uppercase/8-hex rejection. This filename contract matches the GUC name
  surface in Nit but is not evidence that Nit produces/consumes the same
  archive parts.

### 5. Documentation and stale references

The runbook and script comments cite 11 paths that do not exist in the Nit
baseline: `docs/production/kms-hsm-key-rotation.md`,
`docs/production/offsite-worm-provider-contract.md`,
`docs/production/offsite-worm-s3-provider.md`,
`docs/production/pitr-pgrust-live-results.md`,
`docs/production/verification-gaps.md`,
`scripts/ci/live-pgrust-drills.sh`,
`scripts/ci/single_node_systemd_drill.sh`, `scripts/ci/verify-all.sh`,
`scripts/ops/filesystem_fault_drill.sh`,
`scripts/ops/walgen_fault_repair_drill.sh`,
`scripts/ops/test_walgen_fault_repair_drill.sh`,
`scripts/replication/walgen_lifecycle_drill.sh`, and
`scripts/replication/test_replication_drills.sh`. All references are in
comments, prose, or runbook tables; no copied script executes or sources a
missing path (the 13 test suites passed in isolation). The runbook also contains
38 distinct `W...` milestone tags and references W266-era repo-only drills, so
it should be reduced to a Nit-specific host/container runbook rather than
copied wholesale. The script comments/doc/runbook also mention `0.4-beta`
and `18.6` in 25 places; clean up versions and milestone references when
adapting.

### 6. What is intentionally not changed

- No payload file in `deploy/backup`, `scripts/ops`, or `docs/runbooks` was
  changed in the W267 documentation commit; W266 tarball payload counts and
  release evidence are unaffected.
- No Rust engine files were touched.
- No Nit issue/PR was submitted, and the trial branch was not pushed.

## Suggested staged path

1. Send the issue draft for owner review; ask whether host-side backup/PITR
   automation is in scope and whether gate compliance should be by splitting
   and rewriting shell files (preferred) or by an approved gate policy change.
2. If accepted and claimed, prepare a small first PR on current main:
   `deploy/backup` templates converted to the agreed host/container deployment
   model, Perl helpers, and the small shared libraries once they pass the size
   and comment gates. Keep it one logical change per commit and include the
   model trailer.
3. Follow with separate PRs for production scripts split to ≤500 lines with
   `[[ =~ ]]` removed and ≤15% comment share, then test suites split the same
   way (or a separately agreed test/CI lane). Keep native PostgreSQL 18.7 as
   the supported path; keep pgrust self-PITR experimental/gated until a
   Nit-built live validation exists.
4. Only after those gates and a maintainer-accepted live validation should the
   release line be revisited; beta labeling and non-production caveats remain.

## Reproduction commands and artifacts

Trial clone and results live in
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w267-nit-port/`:

```text
nit/                          shallow clone of Nit v0.4-beta-fork.54, branch
                              w267/g1-deploy-backup-port at 785e4f4f...
results/g1-files.sha256       46 copied paths, SHA-256 = source main
results/g1-trial-port.patch   format-patch export + .sha256
results/group1-tests.log      raw first test run (includes helper rc=2)
results/group1-tests-summary.txt  corrected 13-suite summary (2,334 assertions)
results/comment-share-python312.txt  full comment-ratchet measurement
results/doc-refs.txt          paths cited by copied files but absent in Nit
results/test_*.sh.log         per-suite logs
```

Commands used (bash 3.2 host):

```bash
# copy and commit (already done in evidence clone)
cd /Users/nx3/ws_outrepo/pgrust-linux-artifacts/w267-nit-port/nit
git show --stat --oneline HEAD

# 13 standalone suites (helper excluded; raw logs under results/)
for t in test_backup_cadence test_backup_encryption test_backup_keyring \
  test_backup_immutable_kms test_basebackup_crypt test_offsite_worm \
  test_offsite_worm_s3_provider test_pitr_cadence test_pitr_drill \
  test_pitr_encrypted_cadence test_prune_backup_stores \
  test_prune_backup_systemd_units test_wal_archive_crypt; do
  bash "scripts/ops/$t.sh" >"/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w267-nit-port/results/$t.sh.log" 2>&1
done

# static checks
bash -n scripts/ops/*.sh
shellcheck scripts/ops/*.sh
perl -c scripts/ops/hmac_sha256_file.pl
perl -c scripts/ops/offsite_worm_json.pl
perl -c scripts/ops/fixtures/fake_aws_s3api.pl
```

The comment measurement used Python 3.12 (available through `uv`) to import
the action's `<comment-ratchet>/scripts/ci/comment_share.py` and call
`measure_files` over the 31
copied shell files; the per-file output is in the evidence directory.
