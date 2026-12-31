#!/usr/bin/env bash
# build_release.sh — deterministic-ish pgrust release tarball builder.
#
# Packages already-built binaries (postgres, initdb, psql, pg_controldata,
# pg_checksums, pg_waldump), the staged share tree, repository docs, and the
# repository operator payload (scripts/ops/, deploy/, docs/runbooks/) into
# pgrust-<version>-<platform>.tar.gz
# with SHA-256 checksums and BUILD_INFO.json. It never builds binaries and never
# touches the network. Official PostgreSQL 18 tools are not staged.
#
# Build prerequisites (run separately; heavy fat-LTO workspace build):
#   rustup toolchain install 1.96.0     # pinned by rust-toolchain.toml
#   # Linux: build-essential pkg-config libre2-dev perl
#   # macOS: brew install re2 pkg-config
#   cargo build --profile dist --locked --target <triple> \
#     -p main_main -p initdb -p psql -p pg_controldata_cli \
#     -p pg_checksums_cli -p pg_waldump_cli --features main_main/full
# The build stages the share tree at target/<triple>/<profile>/share.
#
# See --help for usage and output layout.

set -euo pipefail

export LC_ALL=C
export TZ=UTC

SCRIPT_NAME="$(basename "$0")"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

usage() {
    cat <<'EOF'
usage:
  scripts/release/build_release.sh --version VERSION --commit COMMIT \
      --target TRIPLE --bin-dir DIR [options]

Package already-built pgrust binaries and the staged share tree into a
release tarball with SHA-256 checksums and BUILD_INFO.json. This script does
not build binaries and does not use the network.

Required:
  --version VERSION       Release version, e.g. 0.4-beta or 0.4.0 (a leading
                          "v" is stripped). Must be a SemVer-like token:
                          [0-9A-Za-z._+-], not starting with "-" or ".".
  --commit COMMIT         Git commit SHA (7-40 hex characters).
  --target TRIPLE         Rust target triple, e.g. x86_64-unknown-linux-gnu,
                          aarch64-unknown-linux-gnu, aarch64-apple-darwin.
  --bin-dir DIR           Directory containing executable postgres, initdb,
                          psql, pg_controldata, pg_checksums and pg_waldump
                          (built into target/<triple>/<profile>/).
                          Alternatively pass --bin NAME=PATH for each binary.

Binary / share overrides:
  --bin NAME=PATH         Override one binary: postgres, initdb, psql,
                          pg_controldata, pg_checksums or pg_waldump. May be
                          repeated; overrides --bin-dir entries.
  --share-dir DIR         Staged share tree (default: DIR/share beside the
                          postgres binary). Must contain postgres.bki,
                          timezone/ and extension/.

Packaging options:
  --platform LABEL        Artifact platform label, e.g. linux-x86_64 or
                          macos-arm64. Default derived from --target:
                          x86_64-unknown-linux-gnu   -> linux-x86_64
                          aarch64-unknown-linux-gnu  -> linux-aarch64
                          aarch64-apple-darwin       -> macos-arm64
                          x86_64-apple-darwin        -> macos-x86_64
                          Unknown triples require --platform.
  --out-dir DIR           Output directory (default: target/release-artifacts).
  --profile NAME          Cargo profile recorded in BUILD_INFO.json
                          (default: dist).
  --features LIST         Cargo features recorded in BUILD_INFO.json
                          (default: main_main/full).
  --source-date-epoch N   Unix epoch for normalized mtimes and metadata.
                          Default: SOURCE_DATE_EPOCH, else HEAD commit time.
  --rustc STRING          rustc version string for BUILD_INFO.json.
                          Default: output of `rustc --version` or "unknown".
  --cargo STRING          cargo version string for BUILD_INFO.json.
                          Default: output of `cargo --version` or "unknown".
  --allow-dirty           Permit packaging from a dirty/non-git worktree or
                          with --commit not matching HEAD. Without this flag
                          a dirty tree, a non-git tree, or a commit/HEAD
                          mismatch is an error. The dirty state is recorded
                          in BUILD_INFO.json (true, false, or null).
  -h, --help              Show this help and exit.

Output layout (inside pgrust-<version>-<platform>.tar.gz):
  pgrust-<version>-<platform>/
    README.md LICENSE NOTICE ACKNOWLEDGEMENTS.md CHANGELOG.md
    BUILD_INFO.json
    SHA256SUMS                    # payload checksums, relative to this dir
    bin/postgres bin/initdb bin/psql bin/pg_controldata bin/pg_checksums
    bin/pg_waldump
    bin/share/...                 # postgres.bki, timezone/, extension/, ...
    deploy/...                    # systemd/backup/security/supervisor/monitoring
    docs/runbooks/...             # operation/backup/PITR/upgrade/HA runbooks
    scripts/ops/...               # preflight + backup/PITR/upgrade tooling

The operator payload (deploy/, docs/runbooks/, scripts/ops/) is copied from
the matching repository checkout with symlinks rejected, directories 0755,
executable scripts 0755, and other files 0644. Official PostgreSQL 18
client/backup/restore tools are NOT included in the tarball.

Files written to --out-dir:
  pgrust-<version>-<platform>.tar.gz
  pgrust-<version>-<platform>.tar.gz.sha256
  pgrust-<version>-<platform>.BUILD_INFO.json
  SHA256SUMS                      # aggregate tarball checksums (updated)

Build command prerequisites (heavy; not run by this script):
  cargo build --profile dist --locked --target <triple> \
    -p main_main -p initdb -p psql -p pg_controldata_cli \
    -p pg_checksums_cli -p pg_waldump_cli --features main_main/full
  Requires the pinned Rust 1.96.0 toolchain (rust-toolchain.toml), RE2
  (libre2-dev on Debian/Ubuntu, `brew install re2` on macOS), pkg-config,
  and a C toolchain/perl. The build stages share/ at
  target/<triple>/<profile>/share.

Exit status: 0 success, 1 runtime/validation error, 2 usage error.
EOF
}

die() {
    printf '%s: error: %s\n' "$SCRIPT_NAME" "$*" >&2
    exit 1
}

warn() {
    printf '%s: warning: %s\n' "$SCRIPT_NAME" "$*" >&2
}

usage_error() {
    printf '%s: %s\n' "$SCRIPT_NAME" "$*" >&2
    printf "Try '%s --help' for usage.\n" "$SCRIPT_NAME" >&2
    exit 2
}

need_arg() {
    if [ "$2" -lt 2 ]; then
        usage_error "option $1 requires an argument"
    fi
}

json_escape() {
    printf '%s' "$1" | tr -d '\r\n' | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'
}

sha256_file() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" | awk '{print $1}'
    elif command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "$1" | awk '{print $1}'
    else
        die "neither sha256sum nor shasum is available"
    fi
}

abs_file() {
    printf '%s/%s' "$(cd "$(dirname "$1")" && pwd)" "$(basename "$1")"
}

VERSION=""
COMMIT=""
TARGET=""
PLATFORM=""
BIN_DIR=""
BIN_POSTGRES=""
BIN_INITDB=""
BIN_PSQL=""
BIN_CONTROLDATA=""
BIN_CHECKSUMS=""
BIN_WALDUMP=""
SHARE_DIR=""
OUT_DIR="$ROOT/target/release-artifacts"
PROFILE="dist"
FEATURES="main_main/full"
RUSTC_VERSION=""
CARGO_VERSION=""
SOURCE_DATE_EPOCH_ARG=""
ALLOW_DIRTY=0

while [ "$#" -gt 0 ]; do
    case "$1" in
        -h|--help)
            usage
            exit 0
            ;;
        --version)
            need_arg "$1" "$#"
            VERSION="$2"
            shift 2
            ;;
        --commit)
            need_arg "$1" "$#"
            COMMIT="$2"
            shift 2
            ;;
        --target)
            need_arg "$1" "$#"
            TARGET="$2"
            shift 2
            ;;
        --platform)
            need_arg "$1" "$#"
            PLATFORM="$2"
            shift 2
            ;;
        --bin-dir)
            need_arg "$1" "$#"
            BIN_DIR="$2"
            shift 2
            ;;
        --bin)
            need_arg "$1" "$#"
            case "$2" in
                postgres=*) BIN_POSTGRES="${2#postgres=}" ;;
                initdb=*) BIN_INITDB="${2#initdb=}" ;;
                psql=*) BIN_PSQL="${2#psql=}" ;;
                pg_controldata=*) BIN_CONTROLDATA="${2#pg_controldata=}" ;;
                pg_checksums=*) BIN_CHECKSUMS="${2#pg_checksums=}" ;;
                pg_waldump=*) BIN_WALDUMP="${2#pg_waldump=}" ;;
                *) usage_error "invalid --bin '$2' (expected postgres=PATH, initdb=PATH, psql=PATH, pg_controldata=PATH, pg_checksums=PATH, or pg_waldump=PATH)" ;;
            esac
            shift 2
            ;;
        --share-dir)
            need_arg "$1" "$#"
            SHARE_DIR="$2"
            shift 2
            ;;
        --out-dir)
            need_arg "$1" "$#"
            OUT_DIR="$2"
            shift 2
            ;;
        --profile)
            need_arg "$1" "$#"
            PROFILE="$2"
            shift 2
            ;;
        --features)
            need_arg "$1" "$#"
            FEATURES="$2"
            shift 2
            ;;
        --source-date-epoch)
            need_arg "$1" "$#"
            SOURCE_DATE_EPOCH_ARG="$2"
            shift 2
            ;;
        --rustc)
            need_arg "$1" "$#"
            RUSTC_VERSION="$2"
            shift 2
            ;;
        --cargo)
            need_arg "$1" "$#"
            CARGO_VERSION="$2"
            shift 2
            ;;
        --allow-dirty)
            ALLOW_DIRTY=1
            shift
            ;;
        -*) usage_error "unknown option: $1" ;;
        *) usage_error "unexpected argument: $1" ;;
    esac
done

if [ -z "$VERSION" ]; then usage_error "--version is required"; fi
if [ -z "$COMMIT" ]; then usage_error "--commit is required"; fi
if [ -z "$TARGET" ]; then usage_error "--target is required"; fi
if [ -z "$BIN_DIR" ] && [ -z "$BIN_POSTGRES" ] && [ -z "$BIN_INITDB" ] && [ -z "$BIN_PSQL" ] && [ -z "$BIN_CONTROLDATA" ] && [ -z "$BIN_CHECKSUMS" ] && [ -z "$BIN_WALDUMP" ]; then
    usage_error "either --bin-dir DIR or --bin NAME=PATH overrides are required"
fi

case "$VERSION" in
    v*) VERSION="${VERSION#v}" ;;
esac
case "$VERSION" in
    ''|-*|.*|*[!0-9A-Za-z._+-]*)
        die "invalid --version '$VERSION' (use a SemVer-like token such as 0.4-beta or 0.4.0)"
        ;;
esac

case "$COMMIT" in
    ''|*[!0-9a-fA-F]*)
        die "invalid --commit '$COMMIT' (expected 7-40 hex characters)"
        ;;
esac
if [ "${#COMMIT}" -lt 7 ] || [ "${#COMMIT}" -gt 40 ]; then
    die "invalid --commit '$COMMIT' (expected 7-40 hex characters)"
fi
COMMIT="$(printf '%s' "$COMMIT" | tr 'ABCDEF' 'abcdef')"

case "$TARGET" in
    ''|*[!0-9A-Za-z._+-]*) die "invalid --target '$TARGET'" ;;
esac

if [ -z "$PLATFORM" ]; then
    case "$TARGET" in
        x86_64-unknown-linux-gnu) PLATFORM="linux-x86_64" ;;
        aarch64-unknown-linux-gnu) PLATFORM="linux-aarch64" ;;
        aarch64-apple-darwin) PLATFORM="macos-arm64" ;;
        x86_64-apple-darwin) PLATFORM="macos-x86_64" ;;
        *) die "unknown target triple '$TARGET'; pass --platform LABEL (e.g. linux-x86_64)" ;;
    esac
fi
case "$PLATFORM" in
    ''|*[!0-9A-Za-z._+-]*) die "invalid --platform '$PLATFORM'" ;;
esac

case "$PROFILE" in
    ''|*[!0-9A-Za-z._+-]*) die "invalid --profile '$PROFILE'" ;;
esac
case "$FEATURES" in
    ''|*[!0-9A-Za-z._+/,:-]*) die "invalid --features '$FEATURES'" ;;
esac

if [ -n "$BIN_DIR" ]; then
    [ -d "$BIN_DIR" ] || die "binary directory not found: $BIN_DIR"
    BIN_DIR="$(cd "$BIN_DIR" && pwd)"
    if [ -z "$BIN_POSTGRES" ]; then BIN_POSTGRES="$BIN_DIR/postgres"; fi
    if [ -z "$BIN_INITDB" ]; then BIN_INITDB="$BIN_DIR/initdb"; fi
    if [ -z "$BIN_PSQL" ]; then BIN_PSQL="$BIN_DIR/psql"; fi
    if [ -z "$BIN_CONTROLDATA" ]; then BIN_CONTROLDATA="$BIN_DIR/pg_controldata"; fi
    if [ -z "$BIN_CHECKSUMS" ]; then BIN_CHECKSUMS="$BIN_DIR/pg_checksums"; fi
    if [ -z "$BIN_WALDUMP" ]; then BIN_WALDUMP="$BIN_DIR/pg_waldump"; fi
fi

if [ -z "$BIN_POSTGRES" ]; then usage_error "postgres binary is required (--bin-dir or --bin postgres=PATH)"; fi
if [ -z "$BIN_INITDB" ]; then usage_error "initdb binary is required (--bin-dir or --bin initdb=PATH)"; fi
if [ -z "$BIN_PSQL" ]; then usage_error "psql binary is required (--bin-dir or --bin psql=PATH)"; fi
if [ -z "$BIN_CONTROLDATA" ]; then usage_error "pg_controldata binary is required (--bin-dir or --bin pg_controldata=PATH)"; fi
if [ -z "$BIN_CHECKSUMS" ]; then usage_error "pg_checksums binary is required (--bin-dir or --bin pg_checksums=PATH)"; fi
if [ -z "$BIN_WALDUMP" ]; then usage_error "pg_waldump binary is required (--bin-dir or --bin pg_waldump=PATH)"; fi

for pair in "postgres:$BIN_POSTGRES" "initdb:$BIN_INITDB" "psql:$BIN_PSQL" "pg_controldata:$BIN_CONTROLDATA" "pg_checksums:$BIN_CHECKSUMS" "pg_waldump:$BIN_WALDUMP"; do
    name="${pair%%:*}"
    path="${pair#*:}"
    [ -f "$path" ] || die "$name binary not found: $path"
    [ -x "$path" ] || die "$name binary is not executable: $path"
done
BIN_POSTGRES="$(abs_file "$BIN_POSTGRES")"
BIN_INITDB="$(abs_file "$BIN_INITDB")"
BIN_PSQL="$(abs_file "$BIN_PSQL")"
BIN_CONTROLDATA="$(abs_file "$BIN_CONTROLDATA")"
BIN_CHECKSUMS="$(abs_file "$BIN_CHECKSUMS")"
BIN_WALDUMP="$(abs_file "$BIN_WALDUMP")"

if [ -z "$SHARE_DIR" ]; then
    SHARE_DIR="$(dirname "$BIN_POSTGRES")/share"
fi
[ -d "$SHARE_DIR" ] || die "share directory not found: $SHARE_DIR"
[ -f "$SHARE_DIR/postgres.bki" ] || die "share directory lacks postgres.bki: $SHARE_DIR"
[ -d "$SHARE_DIR/timezone" ] || die "share directory lacks timezone/: $SHARE_DIR"
[ -d "$SHARE_DIR/extension" ] || die "share directory lacks extension/: $SHARE_DIR"
SHARE_DIR="$(cd "$SHARE_DIR" && pwd)"

if [ -z "$OUT_DIR" ]; then usage_error "--out-dir must not be empty"; fi

# --- source tree state -------------------------------------------------------
DIRTY_JSON="false"
if command -v git >/dev/null 2>&1 && git -C "$ROOT" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    STATUS="$(git -C "$ROOT" status --porcelain --untracked-files=all)"
    HEAD_COMMIT="$(git -C "$ROOT" rev-parse HEAD 2>/dev/null || true)"
    if [ -n "$STATUS" ]; then
        DIRTY_JSON="true"
        if [ "$ALLOW_DIRTY" -ne 1 ]; then
            printf '%s: refusing to package from a dirty git worktree (pass --allow-dirty to override):\n' "$SCRIPT_NAME" >&2
            printf '%s\n' "$STATUS" | sed -n '1,20p' >&2
            exit 1
        fi
        warn "packaging from a dirty worktree (--allow-dirty); BUILD_INFO.json records dirty=true"
    fi
    if [ -n "$HEAD_COMMIT" ]; then
        MATCH=0
        case "$HEAD_COMMIT" in "$COMMIT"*) MATCH=1 ;; esac
        case "$COMMIT" in "$HEAD_COMMIT"*) MATCH=1 ;; esac
        if [ "$MATCH" -ne 1 ]; then
            if [ "$ALLOW_DIRTY" -ne 1 ]; then
                die "--commit $COMMIT does not match checked-out HEAD $HEAD_COMMIT (pass --allow-dirty to override)"
            fi
            warn "--commit $COMMIT does not match checked-out HEAD $HEAD_COMMIT (allowed by --allow-dirty)"
        fi
    fi
else
    if [ "$ALLOW_DIRTY" -ne 1 ]; then
        die "not inside a git worktree; cannot verify a clean tree (pass --allow-dirty to package anyway)"
    fi
    DIRTY_JSON="null"
    warn "not inside a git worktree; BUILD_INFO.json records dirty=null (--allow-dirty)"
fi

# --- source date epoch / metadata -------------------------------------------
if [ -n "$SOURCE_DATE_EPOCH_ARG" ]; then
    SOURCE_DATE_EPOCH="$SOURCE_DATE_EPOCH_ARG"
elif [ -z "${SOURCE_DATE_EPOCH:-}" ]; then
    if command -v git >/dev/null 2>&1 && git -C "$ROOT" show -s --format=%ct HEAD >/dev/null 2>&1; then
        SOURCE_DATE_EPOCH="$(git -C "$ROOT" show -s --format=%ct HEAD)"
    else
        SOURCE_DATE_EPOCH="$(date +%s)"
        warn "no git commit timestamp available; using current time $SOURCE_DATE_EPOCH for SOURCE_DATE_EPOCH"
    fi
fi
case "$SOURCE_DATE_EPOCH" in
    ''|*[!0-9]*) die "invalid source date epoch '$SOURCE_DATE_EPOCH' (expected non-negative integer seconds)" ;;
esac

if SOURCE_DATE_UTC="$(date -u -d "@$SOURCE_DATE_EPOCH" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null)"; then
    :
elif SOURCE_DATE_UTC="$(date -u -r "$SOURCE_DATE_EPOCH" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null)"; then
    :
else
    SOURCE_DATE_UTC="unknown"
fi

TOUCH_STAMP=""
if TOUCH_STAMP="$(date -u -d "@$SOURCE_DATE_EPOCH" +%Y%m%d%H%M.%S 2>/dev/null)"; then
    :
elif TOUCH_STAMP="$(date -u -r "$SOURCE_DATE_EPOCH" +%Y%m%d%H%M.%S 2>/dev/null)"; then
    :
else
    TOUCH_STAMP=""
    warn "could not format source date epoch; staged file mtimes will not be normalized"
fi

if [ -z "$RUSTC_VERSION" ]; then
    if command -v rustc >/dev/null 2>&1; then
        RUSTC_VERSION="$(rustc --version 2>/dev/null | tr -d '\r\n')"
    else
        RUSTC_VERSION="unknown"
    fi
fi
if [ -z "$CARGO_VERSION" ]; then
    if command -v cargo >/dev/null 2>&1; then
        CARGO_VERSION="$(cargo --version 2>/dev/null | tr -d '\r\n')"
    else
        CARGO_VERSION="unknown"
    fi
fi

# Resolve the output directory only after the dirty-tree check: creating an
# untracked --out-dir inside the repository must not make the tree dirty.
mkdir -p "$OUT_DIR"
OUT_DIR="$(cd "$OUT_DIR" && pwd)"

# --- stage -------------------------------------------------------------------
WORK=""
TMP_OUT=""
cleanup() {
    if [ -n "${TMP_OUT:-}" ]; then
        rm -f "$TMP_OUT"
    fi
    if [ -n "${WORK:-}" ] && [ -d "$WORK" ]; then
        rm -rf "$WORK"
    fi
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

WORK="$(mktemp -d "${TMPDIR:-/tmp}/pgrust-release.XXXXXX")"
STAGE_PARENT="$WORK/stage"
BASE="pgrust-${VERSION}-${PLATFORM}"
STAGE="$STAGE_PARENT/$BASE"
mkdir -p "$STAGE/bin" "$STAGE/bin/share"

for doc in README.md LICENSE NOTICE; do
    [ -f "$ROOT/$doc" ] || die "required repository file missing: $ROOT/$doc"
    cp "$ROOT/$doc" "$STAGE/$doc"
    chmod 0644 "$STAGE/$doc"
done
for doc in ACKNOWLEDGEMENTS.md CHANGELOG.md; do
    if [ -f "$ROOT/$doc" ]; then
        cp "$ROOT/$doc" "$STAGE/$doc"
        chmod 0644 "$STAGE/$doc"
    else
        warn "repository file not found, not staged: $doc"
    fi
done

cp "$BIN_POSTGRES" "$STAGE/bin/postgres"
cp "$BIN_INITDB" "$STAGE/bin/initdb"
cp "$BIN_PSQL" "$STAGE/bin/psql"
cp "$BIN_CONTROLDATA" "$STAGE/bin/pg_controldata"
cp "$BIN_CHECKSUMS" "$STAGE/bin/pg_checksums"
cp "$BIN_WALDUMP" "$STAGE/bin/pg_waldump"
chmod 0755 "$STAGE" "$STAGE/bin" "$STAGE/bin/postgres" "$STAGE/bin/initdb" "$STAGE/bin/psql" "$STAGE/bin/pg_controldata" "$STAGE/bin/pg_checksums" "$STAGE/bin/pg_waldump"

cp -R "$SHARE_DIR/." "$STAGE/bin/share/"
find "$STAGE/bin/share" -type d -exec chmod 0755 {} +
find "$STAGE/bin/share" -type f -exec chmod 0644 {} +

# Repository operator payload: scripts/ops/, deploy/, docs/runbooks/. These
# make single_node_preflight.sh, deploy templates, and runbooks usable from
# the unpacked tarball root (preflight derives REPO_ROOT from its own path),
# while official PostgreSQL 18 tools remain a separate install.
PAYLOAD_DIRS=(deploy docs/runbooks scripts/ops)
PAYLOAD_REQUIRED_FILES=(
    scripts/ops/single_node_preflight.sh
    scripts/ops/test_single_node_preflight.sh
    deploy/systemd/pgrust.service
    deploy/systemd/pgrust.env.example
    deploy/backup/pgrust-backup.service
    deploy/backup/pgrust-backup.timer
    deploy/backup/pgrust-backup.env.example
    deploy/backup/pgrust-restore-verify.service
    deploy/backup/pgrust-restore-verify.timer
    deploy/backup/pgrust-pitr-verify.service
    deploy/backup/pgrust-pitr-verify.timer
    deploy/backup/pgrust-pitr-encrypted-verify.service
    deploy/backup/pgrust-pitr-encrypted-verify.timer
    deploy/backup/pgrust-backup-prune.service
    deploy/backup/pgrust-backup-prune.timer
    docs/runbooks/operations.md
    docs/runbooks/backup-restore-pitr.md
    docs/runbooks/upgrade.md
    docs/runbooks/replication-failover.md
    docs/runbooks/observability.md
    docs/runbooks/ha-production-deployment.md
    docs/runbooks/soak-host-wake-guard.md
)
for rel in "${PAYLOAD_DIRS[@]}"; do
    src="$ROOT/$rel"
    [ -d "$src" ] || die "required repository payload directory missing: $src"
    if [ -n "$(find "$src" -type l -print -quit 2>/dev/null)" ]; then
        die "refusing to package symlink in repository payload directory: $src"
    fi
    mkdir -p "$STAGE/$rel"
    cp -R "$src/." "$STAGE/$rel/"
    find "$STAGE/$rel" -type d -exec chmod 0755 {} +
    find "$STAGE/$rel" -type f ! -perm -u+x -exec chmod 0644 {} +
    find "$STAGE/$rel" -type f -perm -u+x -exec chmod 0755 {} +
done
for rel in "${PAYLOAD_REQUIRED_FILES[@]}"; do
    [ -f "$STAGE/$rel" ] || die "required repository payload file missing: $rel"
done
find "$STAGE" -type d -exec chmod 0755 {} +

cat > "$STAGE/BUILD_INFO.json" <<EOF
{
  "schema_version": 1,
  "name": "pgrust",
  "version": "$(json_escape "$VERSION")",
  "tag": "$(json_escape "v$VERSION")",
  "commit": "$(json_escape "$COMMIT")",
  "target": "$(json_escape "$TARGET")",
  "platform": "$(json_escape "$PLATFORM")",
  "profile": "$(json_escape "$PROFILE")",
  "features": "$(json_escape "$FEATURES")",
  "dirty": $DIRTY_JSON,
  "source_date_epoch": $SOURCE_DATE_EPOCH,
  "source_date_utc": "$(json_escape "$SOURCE_DATE_UTC")",
  "rustc": "$(json_escape "$RUSTC_VERSION")",
  "cargo": "$(json_escape "$CARGO_VERSION")",
  "binaries": ["postgres", "initdb", "psql", "pg_controldata", "pg_checksums", "pg_waldump"],
  "payload_dirs": ["deploy", "docs/runbooks", "scripts/ops"],
  "layout": "bin/{postgres,initdb,psql,pg_controldata,pg_checksums,pg_waldump,share/}, deploy/, docs/runbooks/, scripts/ops/"
}
EOF
chmod 0644 "$STAGE/BUILD_INFO.json"

(
    cd "$STAGE"
    find . -type f ! -name SHA256SUMS -print \
        | sed 's|^\./||' \
        | sort \
        | while IFS= read -r rel; do
            printf '%s  %s\n' "$(sha256_file "$rel")" "$rel"
        done > "$WORK/SHA256SUMS.stage"
)
mv "$WORK/SHA256SUMS.stage" "$STAGE/SHA256SUMS"
chmod 0644 "$STAGE/SHA256SUMS"

if [ -n "$TOUCH_STAMP" ]; then
    find "$STAGE" -type f -exec touch -t "$TOUCH_STAMP" {} +
    find "$STAGE" -type d -exec touch -t "$TOUCH_STAMP" {} +
fi

# --- tar + gzip --------------------------------------------------------------
LIST="$WORK/filelist.txt"
(
    cd "$STAGE_PARENT"
    find "$BASE" -print | sort > "$LIST"
)

TAR_NAME="pgrust-${VERSION}-${PLATFORM}.tar.gz"
TAR_WORK="$WORK/$TAR_NAME"
TAR_VERSION_OUT="$(tar --version 2>/dev/null || true)"
case "$TAR_VERSION_OUT" in
    *"GNU tar"*)
        (
            cd "$STAGE_PARENT"
            COPYFILE_DISABLE=1 tar \
                --format=ustar \
                --sort=name \
                --mtime="@${SOURCE_DATE_EPOCH}" \
                --owner=root:0 \
                --group=root:0 \
                --numeric-owner \
                --no-recursion \
                -T "$LIST" \
                -cf "$TAR_WORK"
        )
        ;;
    *)
        (
            cd "$STAGE_PARENT"
            COPYFILE_DISABLE=1 tar \
                --format ustar \
                --uid 0 \
                --gid 0 \
                --uname root \
                --gname root \
                --no-xattrs \
                --no-recursion \
                -T "$LIST" \
                -cf "$TAR_WORK"
        )
        ;;
esac

TMP_OUT="$OUT_DIR/.${TAR_NAME}.tmp.$$"
gzip -n -9 -c "$TAR_WORK" > "$TMP_OUT"
mv "$TMP_OUT" "$OUT_DIR/$TAR_NAME"
TMP_OUT=""

TAR_HASH="$(sha256_file "$OUT_DIR/$TAR_NAME")"
SIDECAR="$OUT_DIR/${TAR_NAME}.sha256"
printf '%s  %s\n' "$TAR_HASH" "$TAR_NAME" > "$SIDECAR"

BUILD_INFO_NAME="pgrust-${VERSION}-${PLATFORM}.BUILD_INFO.json"
cp "$STAGE/BUILD_INFO.json" "$OUT_DIR/$BUILD_INFO_NAME"

SUMS="$OUT_DIR/SHA256SUMS"
TMP_SUMS="$WORK/SHA256SUMS.new"
if [ -f "$SUMS" ]; then
    grep -Fv -- "  ${TAR_NAME}" "$SUMS" > "$TMP_SUMS" || true
else
    : > "$TMP_SUMS"
fi
printf '%s  %s\n' "$TAR_HASH" "$TAR_NAME" >> "$TMP_SUMS"
sort -k2 "$TMP_SUMS" > "$SUMS"

printf 'built %s\n' "$OUT_DIR/$TAR_NAME"
printf 'sha256 %s\n' "$TAR_HASH"
printf 'sidecar %s\n' "$SIDECAR"
printf 'build_info %s\n' "$OUT_DIR/$BUILD_INFO_NAME"
printf 'checksums %s\n' "$SUMS"
if [ "$DIRTY_JSON" != "false" ]; then
    warn "artifact is from a non-clean source tree (dirty=$DIRTY_JSON)"
fi
