# macOS build portability notes

Scope: compiling the pgrust workspace on macOS arm64 (Darwin, Rust 1.96.0)
with Linux behavior unchanged. These changes are type-portability fixes only:
macOS libc exposes several `stat`/socket/character types at different widths
or signedness than Linux (`mode_t` is `u16`, `dev_t` is `i32`,
`sockaddr_un.sun_path` and `c_char` are `i8`, `tv_usec` is `i32`).

## Fixes

- `crates/common/ip/src/lib.rs`: cast `libc::NI_MAXHOST` to `usize`; convert
  `sun_path` / `c_char` byte buffers into `Vec<u8>` via explicit per-byte
  casts, matching the previous byte values on Linux.
- `crates/backend/storage/file/vfs/src/lib.rs`: cast `S_IFMT`/`S_IFDIR`/
  `S_IFREG`/`S_IFLNK` to `u32` when testing `FileInfo::mode`.
- `crates/backend/storage/file/vfs/src/posix.rs`: cast `st_mode` to `u32` and
  `st_dev` to `u64` when filling `FileInfo`.
- `crates/backend/utils/misc/pg_rusage/src/lib.rs`: cast `timeval.tv_sec` and
  `tv_usec` to `i64` in `pg_rusage_init`.
- `crates/backend/libpq/be_secure_common/src/lib.rs`: cast permission mask
  constants (`S_IRWXG`, `S_IRWXO`, `S_IWGRP`, `S_IXGRP`) to `u32` before
  masking against `st_mode as u32`.
- `crates/backend/utils/init/miscinit/src/datadir.rs`: normalize `st_mode` to
  `u32` once and cast `S_IFMT`/`S_IFDIR` for the directory check.
- `crates/backend/utils/adt/pg_locale/src/icu.rs`: convert `c_char` language
  buffers to `u8` explicitly for UTF-8 conversion and language comparison.
- `crates/backend/utils/adt/xml/src/lib.rs`: pass `*const u8` byte strings
  (`b"...\0"`) to `libxml2` entry points that expect `xmlChar` (`c_uchar`)
  arguments; same bytes and NUL termination as the previous C-string literals.
- `crates/backend/tsearch/ts_locale/src/public.rs`: cast `wchar_t` to `u32`
  for the `iswalpha`/`iswalnum` signature.
- `crates/backend/tsearch/wparser_def/src/parser.rs`: map `wchar_t` results to
  `u32` in `char2wchar_default`.
- `crates/backend/libpq/be_fsstubs/src/lib.rs`: cast the create-mode mask
  `(S_IRUSR | S_IWUSR)` to `u32` for `OpenTransientFilePerm`.
- `crates/backend/postmaster/postmaster/src/supervisor.rs`: convert
  `sockaddr_un.sun_path` bytes (`i8` on macOS) to `Vec<u8>` in
  `unix_path_of`.

No cfg-specific branches, new dependencies, or lint suppressions were added;
casts are identity conversions on Linux.

## Verification on macOS

From a checkout on macOS arm64 with Cargo dependencies available:

```bash
cargo check --locked --offline -p ip -p vfs -p pg_rusage
cargo check --locked --offline -p main_main --no-default-features --features main_main/pagepool-global
cargo check --locked --offline -p main_main -p initdb -p psql
```

Observed with Rust 1.96.0 on macOS arm64 (2026-12-22):

- `cargo check --locked --offline -p ip -p vfs -p pg_rusage`: pass (~1.8 s).
- `cargo check --locked --offline -p main_main --no-default-features --features main_main/pagepool-global`:
  pass (~1.5 s incremental after the iterative crate fixes).
- `cargo check --locked --offline -p main_main -p initdb -p psql`: pass (~1.0 s
  incremental; full default-feature `main_main` check pass ~24 s).
- `cargo build --locked --offline -p main_main -p initdb -p psql`: pass (~65 s,
  builds and links all three binaries on the dev profile).
- `cargo build --locked --offline --profile fast-profile -p main_main -p initdb -p psql`:
  blocked in `regexp_alt`'s build script (`crates/backend/utils/adt/regexp_alt/build.rs`)
  because `libre2` is not installed on the host. Release-family profiles refuse
  to silently fall back to the Spencer-only engine (the dev-profile
  `PGRUST_FORCE_NO_RE2=1` hatch is explicitly rejected there). Install
  `libre2` + `pkg-config` (e.g. `brew install re2 pkg-config`) on the build
  host to run the release-family build; this is an environment dependency, not
  a Rust compile error.

Known non-blocking warning on macOS: `regexp_alt` does not find `libre2`
unless installed via the platform package manager, so dev-profile builds use
the Spencer-only regex engine. This is a feature/performance warning, not a
compile error.
