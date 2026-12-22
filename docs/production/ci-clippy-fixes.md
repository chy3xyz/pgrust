# CI clippy/portability fixes (run 50993207219)

Date: 2026-12-22. Scope: make the pinned Rust 1.96.0 `CI` jobs
`lint-fast` (`cargo lint-fast`) and `check-dev` portable between Linux
(x86_64 CI) and macOS arm64 without hiding lints or changing behavior.

## CI failures

### `lint-fast` (`cargo lint-fast`)

1. **macOS portability casts trigger Linux clippy lints.** The W24
   portability commit (`b655e5de86`) added explicit casts/`.into()` to
   satisfy macOS libc types (`mode_t`/`nlink_t` are `u16`, `dev_t` is
   `i32`, `blksize_t` and `suseconds_t` are `i32`). On Linux those types
   are already the target width, so clippy 1.96 reported
   `unnecessary_cast` / `useless_conversion`:
   - `crates/backend/storage/file/vfs/src/posix.rs`:
     `st_mode as u32`, `st_nlink.into()`, `st_dev as u64`,
     `st_blksize.into()`.
   - `crates/backend/storage/file/vfs/src/lib.rs`:
     `S_IFMT`/`S_IFDIR`/`S_IFREG`/`S_IFLNK as u32`.
   - `crates/backend/storage/file/vfs/src/sim.rs` (same W24 pattern):
     `S_IFREG`/`S_IFDIR as u32`.
   - Other W24 files with the same class of cast:
     `crates/backend/utils/misc/pg_rusage/src/lib.rs`,
     `crates/backend/libpq/be_secure_common/src/lib.rs`,
     `crates/backend/libpq/be_fsstubs/src/lib.rs`,
     `crates/backend/utils/init/miscinit/src/datadir.rs`,
     `crates/common/ip/src/lib.rs`,
     `crates/backend/utils/adt/pg_locale/src/icu.rs`,
     `crates/backend/postmaster/postmaster/src/supervisor.rs`.

2. **Unknown clippy lint in the pinned toolchain.**
   `manual_isolate_lowest_one` does not exist in clippy 0.1.96;
   `#[allow(clippy::manual_isolate_lowest_one)]` fails under `-D warnings`
   (`-D unknown-lints` implied). Occurrences:
   - `crates/_support/mempolicy/src/curve.rs` (3 attributes).
   - `crates/_support/types/nodes/src/bitmapset.rs` (1 attribute).
   - `crates/gravity/abi/tests/layout.rs` (1 attribute).
   A scan of all 103 distinct `clippy::*` names used in
   `allow`/`expect`/`deny`/`warn` attributes across `crates/` found this
   as the only unknown lint under clippy 1.96.0.

3. **Additional `lint-fast` blockers surfaced after the first fixes**
   (found by running the full local `cargo lint-fast` lane):
   - `crates/backend/utils/adt/xml/src/lib.rs`: W24's
     `b"...\0".as_ptr()` replacements trigger
     `clippy::manual_c_str_literals`.
   - `crates/backend/utils/adt/float/src/funcs.rs`: `datanh`'s
     `arg1 < -1.0 || arg1 > 1.0` triggers
     `clippy::manual_range_contains`. The clippy suggestion
     `!(-1.0..=1.0).contains(&arg1)` alone would reject NaN, so NaN is
     excluded explicitly to preserve C/PostgreSQL behavior.
   - `crates/backend/utils/adt/pg_locale/src/chklocale.rs`:
     macOS-only `PG_UTF8 as i32` (`unnecessary_cast`).
   - `crates/backend/tcop/postgres/src/stack_mem.rs`: macOS-only
     `return 0;` at the end of the `release_idle_stack` macOS block
     (`needless_return`).

### `check-dev` (`cargo check-dev`, Linux x86_64)

`crates/gravity/hosts/src/ops/scan/index_window/raw.rs:41` failed E0308:
the test passed `c"name".as_ptr()` (`*const c_char`, i.e. `*const i8` on
x86_64 Linux and macOS) to `copy_image(..., p: *const u8, ...)`.
The cached Linux container is aarch64 (`c_char = u8`) and cannot
reproduce the x86_64 signedness error, but macOS (`c_char = i8`)
validates the fix.

## Fixes

### Portable cast pattern

Where a cast is real on macOS and a no-op on Linux, use `as _` with the
target type fixed by the surrounding annotation/field/closure return.
Clippy 1.96 does not flag `as _` even when source and target resolve to
the same type, while rustc still converts on macOS:
- `FileInfo` fields in vfs `posix.rs`: `mode`, `nlink`, `dev`,
  `blksize` now use `as _` (covers macOS and Linux aarch64/x86_64 width
  differences, e.g. `nlink_t`/`blksize_t` differ between Linux arches).
- vfs `lib.rs`/`sim.rs`: `let ifmt: u32 = libc::S_IFMT as _;` etc.
- `pg_rusage`: all six `timeval` fields use `as _` into the `PgRUsage`
  fields (`tv_usec` is `i32` on macOS, `i64` on Linux).
- `datadir.rs`: test file type in native `libc::mode_t`
  (`st_mode & S_IFMT != S_IFDIR`, no cast), then widen once
  (`let mode: u32 = st_mode as _;`) for the u32 permission masks.
- `be_secure_common`: keep `mode` and all `S_*` masks in native
  `libc::mode_t`; no casts needed on either platform.
- `be_fsstubs`: `(S_IRUSR | S_IWUSR) as _` for the `u32` mode argument.
- `c_char` -> `u8` conversions (`common/ip`, `pg_locale/icu`,
  `postmaster/supervisor`): use typed closures
  `.map(|&b| -> u8 { b as _ })`. This is a real sign conversion on
  macOS/x86_64 Linux (`c_char = i8`) and a no-op without a useless-cast
  lint on aarch64 Linux (`c_char = u8`).
- `adt_xml`: use `c"..."` literals and cast their pointer to
  `libxml::c_uchar` (`u8`): `c"content-root".as_ptr().cast::<libxml::c_uchar>()`.
  This keeps the NUL-terminated c-string recognition clean and supplies
  the `xmlChar` (`*const u8`) ABI type on both macOS and Linux.

W24 files `ts_locale` (`wchar_t as u32`) and `wparser_def`
(`wchar_t as u32`) were inspected; those are sign-changing conversions
needed on both platforms and were left unchanged.

### Unknown lint cleanup

Removed all five `#[allow(clippy::manual_isolate_lowest_one)]`
attributes (and their comments). The expressions are not linted by
clippy 1.96; no other unknown lint names remain.

### `check-dev` pointer portability

`crates/gravity/hosts/src/ops/scan/index_window/raw.rs`:
`c"name".as_ptr().cast::<u8>()` for the `*const u8` `copy_image`
argument. A grep of `c"...".as_ptr()` call sites found no other
mismatched custom `*const u8` callers; libc/xml/dlsym/PAM callers expect
`*const c_char` or already cast.

### Additional lint blockers

- `adt_float` `datanh`: `if !arg1.is_nan() && !(-1.0..=1.0).contains(&arg1)`
  (equivalent to C's out-of-range check including NaN pass-through;
  `adt_float` lib tests pass).
- `pg_locale` `chklocale`: `Ok(PG_UTF8)` without identity cast.
- `postgres` `stack_mem`: tail expression `0` instead of `return 0;`.

## Validation

Local host: macOS arm64, Rust 1.96.0 / clippy 0.1.96
(`aarch64-apple-darwin`), offline.

| Command | Result |
| --- | --- |
| `cargo fmt --all -- --check` | pass |
| `cargo clippy --locked --offline -p vfs -p mempolicy -- -D warnings` | pass |
| `cargo check --locked --offline -p vfs -p mempolicy -p types_nodes -p pg_rusage -p ip` | pass |
| `cargo test -p vfs --lib --locked --offline` | 13 passed, 0 failed |
| `cargo test -p mempolicy --lib --locked --offline` | 184 passed, 1 ignored |
| `cargo test --locked --offline -p adt_float --lib` | 28 passed, 0 failed |
| `cargo check --locked --offline -p gravity_hosts --tests` | pass |
| `cargo test --locked --offline -p gravity_hosts --lib a_by_reference_cell_is_copied_whole_and_aligned` | 1 passed |
| `cargo lint-fast` (`clippy -p main_main --no-default-features --features main_main/pagepool-global --locked -- -D warnings`) | pass (52.12s) |

Unknown-lint scan: a temporary file containing `#[allow(clippy::X)]`
for every distinct `clippy::*` name found in `allow`/`expect`/`deny`/
`warn` attributes under `crates/` was compiled with
`clippy-driver --edition=2021 --crate-type lib -D warnings` on 1.96.0:
before removal it failed only on `manual_isolate_lowest_one`; after
removal it passed.

Linux-type simulation for clippy: a temporary single-file crate
reproducing the changed expressions against Linux x86_64 libc widths
(`mode_t = u32`, `dev_t = u64`, `nlink_t = u64`, `blksize_t = i64`,
`time_t/suseconds_t = i64`, `c_char = i8`) and aarch64 `c_char = u8` /
`nlink_t = u32` / `blksize_t = i32` variants was compiled with
`clippy-driver --edition=2021 --crate-type lib -D warnings` on 1.96.0:
exit 0.

Linux container (Docker `rust:1.96-bookworm`, offline):

```bash
docker run --rm --network none \
  -e RUSTUP_TOOLCHAIN=1.96.1-aarch64-unknown-linux-gnu \
  -v "$PWD:/src:ro" \
  -v "$HOME/.cargo/registry:/usr/local/cargo/registry:ro" \
  -v "$HOME/.cargo/git:/usr/local/cargo/git:ro" \
  -v /tmp/w56-linux-target:/target \
  -w /src -e CARGO_TARGET_DIR=/target \
  rust:1.96-bookworm cargo check --locked --offline ...
```

Observed results:

| Command | Result |
| --- | --- |
| `cargo check --locked --offline -p vfs -p mempolicy -p types_nodes -p pg_rusage -p ip -p be_fsstubs -p be_secure_common -p miscinit -p pg_locale -p ts_locale -p wparser_def -p adt_xml -p postmaster` | pass (35.66s) |
| `cargo check -p main_main --no-default-features --features main_main/pagepool-global --locked --offline` | pass (46.25s) |
| `cargo check --locked --offline -p gravity_hosts --tests` | pass (13.28s) |

Container caveat: the cached `rust:1.96-bookworm` image actually contains
toolchain `1.96.1-aarch64-unknown-linux-gnu` and **does not include the
clippy component** (or rustfmt); with no network, direct Linux `cargo
clippy` could not be run. `RUSTUP_TOOLCHAIN` was set to the installed
1.96.1 toolchain to avoid rustup trying to download pinned 1.96.0.
Registry/git mounts are read-only and the repo mount is read-only; only
the target directory is writable. One first run against the host
bind-mounted target directory hit a transient `E0463` missing-rmeta
race under parallel compilation; rerunning the same command passed (and
the full `main_main` check also passed).

## Remaining risks

- Direct `cargo lint-fast` on Linux x86_64 was not executed in this
  offline environment (missing Linux clippy component). Confidence
  comes from: full local macOS `cargo lint-fast` pass, Linux `cargo
  check` of `main_main` feature-minimal + targeted crates + gravity
  tests, and the 1.96 clippy Linux-type simulation above.
- Linux-only `cfg(target_os = "linux")` code is not checked by macOS
  clippy; no such warnings were observed in the checked Linux build, but
  clippy lints in those cfg branches would only appear in a Linux clippy
  run.
- `check-dev` was validated only for the reported `gravity_hosts`
  test target on Linux/macOS; the full broad workspace `cargo
  check-dev` was not rerun in this task.
- Recommended follow-up once a Linux x86_64 image with clippy 1.96.0 is
  available (or network permits installing it): run `cargo lint-fast`
  and `cargo check-dev` in CI and confirm green.
