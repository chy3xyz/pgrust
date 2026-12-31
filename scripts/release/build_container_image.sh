#!/usr/bin/env bash
# build_container_image.sh — package a prebuilt pgrust Linux release tarball
# into a non-root runtime container image, locally only.
#
# It validates the release tarball (sidecar checksum, internal SHA256SUMS,
# BUILD_INFO.json, six-binary layout, share tree, target architecture ELF
# headers, including W260 operator-payload checksums), stages a minimal
# runtime build context (operator payload dirs are not copied into the image),
# and runs `docker buildx build`
# against scripts/release/container/Dockerfile with a digest-pinned runtime
# base. It never pushes to a registry and never creates signatures or
# provenance attestations.
#
# Exit status: 0 success, 1 validation/build error, 2 usage error.

set -euo pipefail

export LC_ALL=C
export TZ=UTC

SCRIPT_NAME="$(basename "$0")"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
DOCKERFILE="$ROOT/scripts/release/container/Dockerfile"
ENTRYPOINT_SRC="$ROOT/docker/entrypoint.sh"
ENTRYPOINT_WRAPPER="$ROOT/scripts/release/container/entrypoint-wrapper.sh"
DEFAULT_BASE_IMAGE="postgres@sha256:5bf055c7e002b432aea71501b03b09c53097f68e4456a87529efb48637fae579"

usage() {
    cat <<'EOF'
usage:
  scripts/release/build_container_image.sh --tarball FILE --arch ARCH [options]

Package an already-built pgrust Linux release tarball into a non-root runtime
container image based on a digest-pinned PostgreSQL 18 image. Local only:
never pushes to a registry, never signs, never creates attestations.

Required:
  --tarball FILE          Release tarball pgrust-<version>-<platform>.tar.gz
                          plus its .sha256 sidecar, internal SHA256SUMS, and
                          BUILD_INFO.json from scripts/release/build_release.sh.
  --arch ARCH             arm64|aarch64 -> linux/arm64 (linux-aarch64 tarball)
                          x86_64|amd64  -> linux/amd64 (linux-x86_64 tarball)

Options:
  --tag TAG               Local image tag (default: pgrust-local:<version>-<arch>,
                          where <arch> is arm64 or amd64).
  --load                  Load the built image into the local Docker engine.
                          Default when no output option is given.
  --output-oci FILE       Save the reproducible OCI archive to FILE
                          (buildx type=oci, rewrite-timestamp=true).
  --docker-archive FILE   Load, then `docker save` the local image to FILE
                          (archive bytes are not reproducible; image/manifest
                          digests are the same).
  --metadata-out FILE     Write JSON build/digest/label metadata to FILE.
  --source-date-epoch N   Override the image epoch (default: BUILD_INFO.json
                          source_date_epoch).
  --base-image REF        Runtime base image; must be digest-pinned
                          (default: postgres@sha256:5bf055c7...fae579).
  --version VERSION       Assert BUILD_INFO.json version equals VERSION.
  --commit COMMIT         Assert BUILD_INFO.json commit starts with COMMIT.
  --allow-dirty           Permit BUILD_INFO.json dirty=true (default fails).
  --check                 Validate arguments, inputs, checksums, and required
                          tools; print the build plan without calling Docker
                          or writing outputs.
  --dry-run               Like --check plus staging the temporary build context
                          and printing the exact buildx command; no outputs
                          are written and Docker is not called.
  -h, --help              Show this help and exit.

Validation performed before any build:
  * sidecar .sha256 matches the tarball; internal SHA256SUMS entries match
  * BUILD_INFO.json schema, version/commit/platform/target, profile=dist,
    features=main_main/full, binaries list, dirty=false (unless allowed)
  * single top-level pgrust-<version>-<platform>/ layout, docs, six executable
    binaries (ELF64 + matching architecture), bin/share/{postgres.bki,
    timezone,extension}
  * BUILD_INFO.json layout must include the bin/...share/ contract and all six
    binary names; W260 operator payload dirs (deploy/, docs/runbooks/,
    scripts/ops/) are SHA256SUMS-verified if present but are not copied into
    the minimal runtime image
  * base image reference ends in @sha256:<64 hex>; Dockerfile/entrypoint exist
  * tools python3 and docker are present in PATH

Outputs:
  * OCI archive written with BUILDKIT `rewrite-timestamp=true` and
    SOURCE_DATE_EPOCH, so repeated builds from identical inputs are expected
    to produce the same manifest/config digest and archive bytes.
  * Local tag only; no `docker push` path exists in this script.

Exit status: 0 success, 1 validation/build error, 2 usage error.
EOF
}

die() {
    printf '%s: error: %s\n' "$SCRIPT_NAME" "$*" >&2
    exit 1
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

TARBALL=""
ARCH_RAW=""
TAG=""
OUTPUT_OCI=""
DOCKER_ARCHIVE=""
METADATA_OUT=""
SOURCE_DATE_EPOCH_OVERRIDE=""
BASE_IMAGE="$DEFAULT_BASE_IMAGE"
ALLOW_DIRTY=0
CHECK_MODE=0
DRY_RUN=0
LOAD_FLAG=0
EXPECT_VERSION=""
EXPECT_COMMIT=""

while [ "$#" -gt 0 ]; do
    case "$1" in
        -h|--help)
            usage
            exit 0
            ;;
        --tarball)
            need_arg "$1" "$#"
            TARBALL="$2"
            shift 2
            ;;
        --arch)
            need_arg "$1" "$#"
            ARCH_RAW="$2"
            shift 2
            ;;
        --tag)
            need_arg "$1" "$#"
            TAG="$2"
            shift 2
            ;;
        --load)
            LOAD_FLAG=1
            shift
            ;;
        --output-oci)
            need_arg "$1" "$#"
            OUTPUT_OCI="$2"
            shift 2
            ;;
        --docker-archive)
            need_arg "$1" "$#"
            DOCKER_ARCHIVE="$2"
            shift 2
            ;;
        --metadata-out)
            need_arg "$1" "$#"
            METADATA_OUT="$2"
            shift 2
            ;;
        --source-date-epoch)
            need_arg "$1" "$#"
            SOURCE_DATE_EPOCH_OVERRIDE="$2"
            shift 2
            ;;
        --base-image)
            need_arg "$1" "$#"
            BASE_IMAGE="$2"
            shift 2
            ;;
        --allow-dirty)
            ALLOW_DIRTY=1
            shift
            ;;
        --check)
            CHECK_MODE=1
            shift
            ;;
        --dry-run)
            DRY_RUN=1
            shift
            ;;
        --version)
            need_arg "$1" "$#"
            EXPECT_VERSION="$2"
            shift 2
            ;;
        --commit)
            need_arg "$1" "$#"
            EXPECT_COMMIT="$2"
            shift 2
            ;;
        --push|--push-image)
            usage_error "registry push is not supported by this local packager: $1"
            ;;
        -*)
            usage_error "unknown option: $1"
            ;;
        *)
            usage_error "unexpected argument: $1"
            ;;
    esac
done

if [ "$CHECK_MODE" = "1" ] && [ "$DRY_RUN" = "1" ]; then
    usage_error "--check and --dry-run cannot be combined"
fi
if [ -z "$TARBALL" ]; then
    usage_error "--tarball is required"
fi
if [ -z "$ARCH_RAW" ]; then
    usage_error "--arch is required"
fi

case "$ARCH_RAW" in
    arm64|aarch64)
        ARCH_CANON="arm64"
        DOCKER_PLATFORM="linux/arm64"
        PLATFORM="linux-aarch64"
        TARGET="aarch64-unknown-linux-gnu"
        ELF_MACHINE="183"
        ;;
    amd64|x86_64)
        ARCH_CANON="amd64"
        DOCKER_PLATFORM="linux/amd64"
        PLATFORM="linux-x86_64"
        TARGET="x86_64-unknown-linux-gnu"
        ELF_MACHINE="62"
        ;;
    *)
        usage_error "--arch must be arm64, aarch64, amd64, or x86_64 (got: $ARCH_RAW)"
        ;;
esac

case "$BASE_IMAGE" in
    *@sha256:*)
        BASE_REPO="${BASE_IMAGE%@*}"
        BASE_DIGEST="${BASE_IMAGE##*@}"
        if [ -z "$BASE_REPO" ]; then
            usage_error "--base-image must include a repository before @sha256:"
        fi
        if ! [[ "$BASE_DIGEST" =~ ^sha256:[0-9a-f]{64}$ ]]; then
            usage_error "--base-image must be digest-pinned as repo@sha256:<64 lowercase hex>"
        fi
        ;;
    *)
        usage_error "--base-image must be digest-pinned (repo@sha256:<64 hex>); unpinned tags are rejected"
        ;;
esac

if [ -n "$SOURCE_DATE_EPOCH_OVERRIDE" ]; then
    case "$SOURCE_DATE_EPOCH_OVERRIDE" in
        ''|*[!0-9]*)
            usage_error "--source-date-epoch must be a non-negative integer"
            ;;
    esac
fi

if [ -n "$TAG" ]; then
    case "$TAG" in
        -*|*[[:space:]]*)
            usage_error "--tag contains invalid whitespace or leading '-'"
            ;;
    esac
fi
for path_value in "$OUTPUT_OCI" "$DOCKER_ARCHIVE" "$METADATA_OUT"; do
    if [ -n "$path_value" ]; then
        case "$path_value" in
            *'
'*)
                usage_error "output paths must not contain newlines"
                ;;
        esac
    fi
done
if [ -n "$OUTPUT_OCI" ]; then
    case "$OUTPUT_OCI" in
        *','*)
            usage_error "--output-oci path must not contain a comma (buildx exporter CSV)"
            ;;
    esac
fi

case "$TARBALL" in
    /*) TARBALL_ABS="$TARBALL" ;;
    *) TARBALL_ABS="$PWD/$TARBALL" ;;
esac
if [ ! -f "$TARBALL_ABS" ]; then
    die "tarball not found: $TARBALL"
fi
if [ ! -f "$DOCKERFILE" ]; then
    die "container Dockerfile not found: $DOCKERFILE"
fi
if [ ! -f "$ENTRYPOINT_SRC" ]; then
    die "entrypoint not found: $ENTRYPOINT_SRC"
fi
if [ ! -f "$ENTRYPOINT_WRAPPER" ]; then
    die "entrypoint wrapper not found: $ENTRYPOINT_WRAPPER"
fi

if ! command -v python3 >/dev/null 2>&1; then
    die "required tool 'python3' not found in PATH"
fi
if ! command -v docker >/dev/null 2>&1; then
    die "required tool 'docker' not found in PATH"
fi

if [ -n "$OUTPUT_OCI" ]; then
    case "$OUTPUT_OCI" in
        /*) OUTPUT_OCI_ABS="$OUTPUT_OCI" ;;
        *) OUTPUT_OCI_ABS="$PWD/$OUTPUT_OCI" ;;
    esac
else
    OUTPUT_OCI_ABS=""
fi
if [ -n "$DOCKER_ARCHIVE" ]; then
    case "$DOCKER_ARCHIVE" in
        /*) DOCKER_ARCHIVE_ABS="$DOCKER_ARCHIVE" ;;
        *) DOCKER_ARCHIVE_ABS="$PWD/$DOCKER_ARCHIVE" ;;
    esac
else
    DOCKER_ARCHIVE_ABS=""
fi
if [ -n "$METADATA_OUT" ]; then
    case "$METADATA_OUT" in
        /*) METADATA_OUT_ABS="$METADATA_OUT" ;;
        *) METADATA_OUT_ABS="$PWD/$METADATA_OUT" ;;
    esac
else
    METADATA_OUT_ABS=""
fi

TMP="$(mktemp -d "${TMPDIR:-/tmp}/pgrust-container-image.XXXXXX")"
cleanup() {
    rm -rf "$TMP"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

UNPACK="$TMP/unpack"
mkdir -p "$UNPACK"
VALIDATED="$TMP/validated.txt"

# Validate the tarball, extract it safely, and print token-safe metadata.
python3 - \
    "$TARBALL_ABS" "$UNPACK" "$ARCH_CANON" "$PLATFORM" "$TARGET" \
    "$ELF_MACHINE" "$EXPECT_VERSION" "$EXPECT_COMMIT" "$ALLOW_DIRTY" \
    "$SOURCE_DATE_EPOCH_OVERRIDE" > "$VALIDATED" <<'PY'
import datetime
import hashlib
import json
import os
import re
import struct
import sys
import tarfile
from pathlib import PurePosixPath

(
    tarball,
    unpack_root,
    arch,
    platform,
    target,
    elf_machine_s,
    expect_version,
    expect_commit,
    allow_dirty_s,
    epoch_override,
) = sys.argv[1:11]
elf_machine = int(elf_machine_s)
allow_dirty = allow_dirty_s == "1"
REQUIRED_BINARIES = [
    "postgres",
    "initdb",
    "psql",
    "pg_controldata",
    "pg_checksums",
    "pg_waldump",
]
REQUIRED_DOCS = [
    "README.md",
    "LICENSE",
    "NOTICE",
    "ACKNOWLEDGEMENTS.md",
    "CHANGELOG.md",
]
VERSION_RE = re.compile(r"^[0-9A-Za-z][0-9A-Za-z._+-]*$")
COMMIT_RE = re.compile(r"^[0-9a-f]{7,40}$")
HASH_RE = re.compile(r"^[0-9a-f]{64}$")


def fail(message):
    raise SystemExit(f"validation failed: {message}")


def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


if not os.path.isfile(tarball):
    fail(f"tarball not found: {tarball}")
sidecar = tarball + ".sha256"
if not os.path.isfile(sidecar):
    fail(f"missing checksum sidecar: {sidecar}")
with open(sidecar, encoding="utf-8") as handle:
    sidecar_lines = [line.strip() for line in handle if line.strip()]
if len(sidecar_lines) != 1:
    fail(f"sidecar must contain exactly one checksum line: {sidecar}")
sidecar_match = re.match(r"^([0-9a-fA-F]{64}) [ *](.+)$", sidecar_lines[0])
if not sidecar_match:
    fail(f"malformed sidecar line in {sidecar}")
expected_hash = sidecar_match.group(1).lower()
sidecar_name = sidecar_match.group(2).strip()
if os.path.basename(sidecar_name) != os.path.basename(tarball):
    fail(f"sidecar filename {sidecar_name!r} does not match tarball {os.path.basename(tarball)!r}")
actual_hash = sha256_file(tarball)
if actual_hash != expected_hash:
    fail(
        f"tarball sha256 mismatch: sidecar={expected_hash} actual={actual_hash}"
    )

# Extract only regular files/directories, rejecting links/special entries and
# path traversal, with a single top-level directory.
members = []
top_levels = set()
try:
    with tarfile.open(tarball, "r:gz") as tf:
        for member in tf.getmembers():
            name = member.name
            if name in ("", "."):
                continue
            pure = PurePosixPath(name)
            if pure.is_absolute() or ".." in pure.parts:
                fail(f"unsafe tar path: {name!r}")
            if member.issym() or member.islnk() or member.isdev() or member.isfifo():
                fail(f"unsupported tar entry type (links/devices rejected): {name!r}")
            if not (member.isdir() or member.isreg()):
                fail(f"unsupported tar entry type: {name!r}")
            top_levels.add(pure.parts[0])
            members.append((member, pure))
        if len(top_levels) != 1:
            fail(f"tarball must have exactly one top-level directory, got {sorted(top_levels)!r}")
        top = next(iter(top_levels))
        top_dir = os.path.join(unpack_root, top)
        for member, pure in members:
            dest = os.path.join(unpack_root, *pure.parts)
            if not (dest == unpack_root or dest.startswith(unpack_root + os.sep)):
                fail(f"unsafe extraction path: {member.name!r}")
            if member.isdir():
                os.makedirs(dest, exist_ok=True)
            else:
                os.makedirs(os.path.dirname(dest), exist_ok=True)
                source = tf.extractfile(member)
                if source is None:
                    fail(f"could not read tar member: {member.name!r}")
                with source, open(dest, "wb") as out:
                    while True:
                        chunk = source.read(1024 * 1024)
                        if not chunk:
                            break
                        out.write(chunk)
                mode = member.mode & 0o777
                os.chmod(dest, mode if mode else 0o644)
except tarfile.TarError as exc:
    fail(f"invalid tar.gz: {exc}")

info_path = os.path.join(top_dir, "BUILD_INFO.json")
if not os.path.isfile(info_path) or os.path.islink(info_path):
    fail("BUILD_INFO.json is missing from the tarball root")
try:
    with open(info_path, encoding="utf-8") as handle:
        info = json.load(handle)
except (OSError, json.JSONDecodeError) as exc:
    fail(f"invalid BUILD_INFO.json: {exc}")
if not isinstance(info, dict):
    fail("BUILD_INFO.json must be a JSON object")

if info.get("schema_version") != 1:
    fail(f"unsupported BUILD_INFO schema_version: {info.get('schema_version')!r}")
if info.get("name") != "pgrust":
    fail(f"unexpected BUILD_INFO name: {info.get('name')!r}")
version = info.get("version")
commit = info.get("commit")
if not isinstance(version, str) or not VERSION_RE.match(version):
    fail(f"invalid BUILD_INFO version: {version!r}")
if not isinstance(commit, str) or not COMMIT_RE.match(commit):
    fail(f"invalid BUILD_INFO commit: {commit!r}")
if expect_version and version != expect_version:
    fail(f"version mismatch: BUILD_INFO={version!r} --version={expect_version!r}")
if expect_commit and not (commit == expect_commit or commit.startswith(expect_commit)):
    fail(f"commit mismatch: BUILD_INFO={commit!r} --commit={expect_commit!r}")
if info.get("platform") != platform:
    fail(f"platform mismatch: BUILD_INFO={info.get('platform')!r} arch expects {platform!r}")
if info.get("target") != target:
    fail(f"target mismatch: BUILD_INFO={info.get('target')!r} arch expects {target!r}")
if info.get("profile") != "dist":
    fail(f"expected dist profile artifact, got profile={info.get('profile')!r}")
if info.get("features") != "main_main/full":
    fail(f"expected features=main_main/full, got {info.get('features')!r}")
dirty = info.get("dirty")
if not isinstance(dirty, bool):
    fail(f"BUILD_INFO dirty must be boolean, got {dirty!r}")
if dirty and not allow_dirty:
    fail("BUILD_INFO dirty=true (pass --allow-dirty for non-release local artifacts)")
binaries_meta = info.get("binaries")
if not isinstance(binaries_meta, list) or sorted(binaries_meta) != sorted(REQUIRED_BINARIES):
    fail(f"BUILD_INFO binaries must be exactly {REQUIRED_BINARIES}, got {binaries_meta!r}")
layout = info.get("layout")
if not isinstance(layout, str) or "share/" not in layout:
    fail("BUILD_INFO layout is missing the bin/.../share/ contract")
for required_bin in REQUIRED_BINARIES:
    if required_bin not in layout:
        fail(f"BUILD_INFO layout does not mention {required_bin}")

expected_top = f"pgrust-{version}-{platform}"
if top != expected_top:
    fail(f"tarball top-level directory {top!r} != expected {expected_top!r}")
expected_tarball_name = expected_top + ".tar.gz"
if os.path.basename(tarball) != expected_tarball_name:
    fail(
        f"tarball filename {os.path.basename(tarball)!r} != expected {expected_tarball_name!r}"
    )

for doc in REQUIRED_DOCS:
    doc_path = os.path.join(top_dir, doc)
    if not os.path.isfile(doc_path) or os.path.islink(doc_path):
        fail(f"required doc missing from tarball: {doc}")

for required_bin in REQUIRED_BINARIES:
    bin_path = os.path.join(top_dir, "bin", required_bin)
    if not os.path.isfile(bin_path) or os.path.islink(bin_path):
        fail(f"required binary missing from tarball: bin/{required_bin}")
    if not (os.stat(bin_path).st_mode & 0o111):
        fail(f"required binary is not executable: bin/{required_bin}")
    with open(bin_path, "rb") as handle:
        header = handle.read(64)
    if len(header) < 20 or header[:4] != b"\x7fELF":
        fail(f"bin/{required_bin} is not an ELF binary")
    if header[4] != 2 or header[5] != 1:
        fail(f"bin/{required_bin} is not a little-endian ELF64 binary")
    machine = struct.unpack_from("<H", header, 18)[0]
    if machine != elf_machine:
        fail(
            f"bin/{required_bin} ELF machine {machine} does not match {arch} (expected {elf_machine})"
        )

share_dir = os.path.join(top_dir, "bin", "share")
bki = os.path.join(share_dir, "postgres.bki")
if not os.path.isfile(bki) or os.path.islink(bki):
    fail("bin/share/postgres.bki is missing")
for required_dir in ("timezone", "extension"):
    if not os.path.isdir(os.path.join(share_dir, required_dir)):
        fail(f"bin/share/{required_dir}/ is missing")

sums_path = os.path.join(top_dir, "SHA256SUMS")
if not os.path.isfile(sums_path) or os.path.islink(sums_path):
    fail("SHA256SUMS is missing from the tarball root")
listed = {}
with open(sums_path, encoding="utf-8") as handle:
    for line_no, raw in enumerate(handle, 1):
        line = raw.rstrip("\n")
        if not line:
            continue
        match = re.match(r"^([0-9a-f]{64}) [ *](.+)$", line)
        if not match:
            fail(f"malformed SHA256SUMS line {line_no}: {line!r}")
        rel = match.group(2)
        pure = PurePosixPath(rel)
        if pure.is_absolute() or ".." in pure.parts:
            fail(f"unsafe path in SHA256SUMS line {line_no}: {rel!r}")
        target_path = os.path.join(top_dir, *pure.parts)
        if not os.path.isfile(target_path) or os.path.islink(target_path):
            fail(f"SHA256SUMS entry missing: {rel}")
        actual = sha256_file(target_path)
        if actual != match.group(1):
            fail(f"SHA256SUMS mismatch for {rel}: expected {match.group(1)} actual {actual}")
        listed[rel] = actual
for required_bin in REQUIRED_BINARIES:
    rel = f"bin/{required_bin}"
    if rel not in listed:
        fail(f"SHA256SUMS does not list required binary {rel}")
if "bin/share/postgres.bki" not in listed:
    fail("SHA256SUMS does not list bin/share/postgres.bki")

epoch_raw = epoch_override if epoch_override else info.get("source_date_epoch")
if not isinstance(epoch_raw, int) or isinstance(epoch_raw, bool) or epoch_raw < 0:
    if isinstance(epoch_raw, str) and epoch_raw.isdigit():
        epoch_raw = int(epoch_raw)
    else:
        fail(f"invalid source_date_epoch: {epoch_raw!r}")
epoch = epoch_raw
created = datetime.datetime.fromtimestamp(epoch, datetime.timezone.utc).strftime(
    "%Y-%m-%dT%H:%M:%SZ"
)

# Print only validated token-safe key=value lines.
print(f"VERSION={version}")
print(f"COMMIT={commit}")
print(f"PLATFORM={platform}")
print(f"TARGET={target}")
print(f"TOP_DIR={top}")
print(f"SOURCE_DATE_EPOCH={epoch}")
print(f"CREATED={created}")
print(f"ARTIFACT_SHA256={actual_hash}")
PY

VERSION=""
COMMIT=""
PLATFORM_VALIDATED=""
TARGET_VALIDATED=""
TOP_DIR=""
SOURCE_DATE_EPOCH=""
CREATED_UTC=""
TARBALL_SHA256=""
while IFS='=' read -r key value; do
    case "$key" in
        VERSION) VERSION="$value" ;;
        COMMIT) COMMIT="$value" ;;
        PLATFORM) PLATFORM_VALIDATED="$value" ;;
        TARGET) TARGET_VALIDATED="$value" ;;
        TOP_DIR) TOP_DIR="$value" ;;
        SOURCE_DATE_EPOCH) SOURCE_DATE_EPOCH="$value" ;;
        CREATED) CREATED_UTC="$value" ;;
        ARTIFACT_SHA256) TARBALL_SHA256="$value" ;;
        *) die "internal validation returned unexpected key: $key" ;;
    esac
done < "$VALIDATED"

if [ "$PLATFORM_VALIDATED" != "$PLATFORM" ] || [ "$TARGET_VALIDATED" != "$TARGET" ]; then
    die "internal validation platform/target mismatch"
fi
if [ -z "$VERSION" ] || [ -z "$COMMIT" ] || [ -z "$SOURCE_DATE_EPOCH" ] || [ -z "$TARBALL_SHA256" ]; then
    die "internal validation returned incomplete metadata"
fi
BUILD_ID="${COMMIT:0:7}"

if [ -z "$TAG" ]; then
    TAG="pgrust-local:${VERSION}-${ARCH_CANON}"
fi

UNPACKED_ROOT="$UNPACK/$TOP_DIR"
STAGE_DIR="$TMP/context"

# Runtime image only: copy bin/, bin/share/, root docs/checksums, and
# entrypoint files. The W260 tarball operator payload (scripts/ops/, deploy/,
# docs/runbooks/) stays in the release tarball and is not staged into the image.
stage_context() {
    python3 - \
        "$UNPACKED_ROOT" "$STAGE_DIR" "$ENTRYPOINT_SRC" "$ENTRYPOINT_WRAPPER" "$SOURCE_DATE_EPOCH" <<'PY'
import os
import shutil
import sys

root, stage, entrypoint, entrypoint_wrapper, epoch_s = sys.argv[1:6]
epoch = int(epoch_s)


def copy_file(src, dst, mode):
    os.makedirs(os.path.dirname(dst), exist_ok=True)
    with open(src, "rb") as handle, open(dst, "wb") as out:
        shutil.copyfileobj(handle, out)
    os.chmod(dst, mode)


def copy_tree(src_dir, dst_dir, file_mode):
    for dirpath, dirnames, filenames in os.walk(src_dir):
        dirnames.sort()
        filenames.sort()
        rel = os.path.relpath(dirpath, src_dir)
        target_dir = dst_dir if rel == "." else os.path.join(dst_dir, rel)
        os.makedirs(target_dir, exist_ok=True)
        for name in filenames:
            copy_file(os.path.join(dirpath, name), os.path.join(target_dir, name), file_mode)


if os.path.exists(stage):
    shutil.rmtree(stage)
os.makedirs(os.path.join(stage, "bin"), mode=0o755)
os.makedirs(os.path.join(stage, "docs"), mode=0o755)
for binary in (
    "postgres",
    "initdb",
    "psql",
    "pg_controldata",
    "pg_checksums",
    "pg_waldump",
):
    copy_file(
        os.path.join(root, "bin", binary),
        os.path.join(stage, "bin", binary),
        0o755,
    )
copy_tree(os.path.join(root, "bin", "share"), os.path.join(stage, "bin", "share"), 0o644)
for doc in (
    "README.md",
    "LICENSE",
    "NOTICE",
    "ACKNOWLEDGEMENTS.md",
    "CHANGELOG.md",
    "BUILD_INFO.json",
    "SHA256SUMS",
):
    copy_file(os.path.join(root, doc), os.path.join(stage, "docs", doc), 0o644)
copy_file(entrypoint, os.path.join(stage, "entrypoint.sh"), 0o755)
copy_file(entrypoint_wrapper, os.path.join(stage, "docker-entrypoint.sh"), 0o755)
for dirpath, dirnames, filenames in os.walk(stage):
    for name in dirnames:
        path = os.path.join(dirpath, name)
        os.chmod(path, 0o755)
        os.utime(path, (epoch, epoch))
    for name in filenames:
        path = os.path.join(dirpath, name)
        os.utime(path, (epoch, epoch))
os.chmod(stage, 0o755)
os.utime(stage, (epoch, epoch))
PY
}

print_plan() {
    printf 'container image build plan:\n'
    printf '  tarball: %s (sha256 %s)\n' "$TARBALL_ABS" "$TARBALL_SHA256"
    printf '  version: %s\n' "$VERSION"
    printf '  commit: %s (build id %s)\n' "$COMMIT" "$BUILD_ID"
    printf '  arch/platform: %s (%s)\n' "$ARCH_CANON" "$DOCKER_PLATFORM"
    printf '  runtime base: %s\n' "$BASE_IMAGE"
    printf '  image tag: %s (local only; no registry push)\n' "$TAG"
    printf '  runtime user: postgres (non-root)\n'
    printf '  source date epoch: %s (%s)\n' "$SOURCE_DATE_EPOCH" "$CREATED_UTC"
    printf '  Dockerfile: %s\n' "$DOCKERFILE"
    printf '  OCI archive: %s\n' "${OUTPUT_OCI_ABS:-<temporary; only if loading>}"
    printf '  OCI exporter: type=oci,rewrite-timestamp=true\n'
    if [ -n "$DOCKER_ARCHIVE_ABS" ]; then
        printf '  docker archive: %s\n' "$DOCKER_ARCHIVE_ABS"
    fi
    if [ "$LOAD_FLAG" = "1" ] || [ -z "$OUTPUT_OCI_ABS" ] || [ -n "$DOCKER_ARCHIVE_ABS" ]; then
        printf '  load into local Docker: yes\n'
    else
        printf '  load into local Docker: no\n'
    fi
    if [ -n "$METADATA_OUT_ABS" ]; then
        printf '  metadata JSON: %s\n' "$METADATA_OUT_ABS"
    fi
}

if [ "$CHECK_MODE" = "1" ]; then
    print_plan
    printf 'check: OK\n'
    exit 0
fi

if [ "$DRY_RUN" = "1" ]; then
    stage_context
    file_count="$(python3 - "$STAGE_DIR" <<'PY'
import os
import sys
count = 0
for _dirpath, _dirnames, filenames in os.walk(sys.argv[1]):
    count += len(filenames)
print(count)
PY
)"
    print_plan
    printf 'staged context: %s files under %s\n' "$file_count" "$STAGE_DIR"
    printf 'planned command:\n  docker'
    cmd=(buildx build
        --platform "$DOCKER_PLATFORM"
        --file "$DOCKERFILE"
        --progress=plain
        --provenance=false
        --sbom=false
        --build-arg "POSTGRES_BASE=$BASE_IMAGE"
        --build-arg "SOURCE_DATE_EPOCH=$SOURCE_DATE_EPOCH"
        --build-arg "PGRUST_VERSION=$VERSION"
        --build-arg "PGRUST_COMMIT=$COMMIT"
        --build-arg "PGRUST_BUILD_ID=$BUILD_ID"
        --build-arg "PGRUST_CREATED=$CREATED_UTC"
        --build-arg "PGRUST_PLATFORM=$PLATFORM"
        --build-arg "PGRUST_ARCH=$ARCH_CANON"
        --build-arg "PGRUST_BASE_DIGEST=$BASE_DIGEST"
        --build-arg "PGRUST_ARTIFACT_SHA256=$TARBALL_SHA256"
        --tag "$TAG"
        --output "type=oci,dest=$TMP/image.oci.tar,rewrite-timestamp=true"
        --metadata-file "$TMP/buildx-metadata.json"
        "$STAGE_DIR")
    for arg in "${cmd[@]}"; do
        printf ' %q' "$arg"
    done
    printf '\n'
    printf 'dry-run: OK (no Docker call, no outputs written)\n'
    exit 0
fi

# Actual local build.
stage_context
if [ -n "$OUTPUT_OCI_ABS" ]; then
    mkdir -p "$(dirname "$OUTPUT_OCI_ABS")"
fi
if [ -n "$DOCKER_ARCHIVE_ABS" ]; then
    mkdir -p "$(dirname "$DOCKER_ARCHIVE_ABS")"
fi
if [ -n "$METADATA_OUT_ABS" ]; then
    mkdir -p "$(dirname "$METADATA_OUT_ABS")"
fi

BUILD_OCI="$TMP/image.oci.tar"
BUILD_META="$TMP/buildx-metadata.json"
LOADED_IMAGE=0
if [ "$LOAD_FLAG" = "1" ] || [ -z "$OUTPUT_OCI_ABS" ] || [ -n "$DOCKER_ARCHIVE_ABS" ]; then
    LOADED_IMAGE=1
fi

cmd=(docker buildx build
    --platform "$DOCKER_PLATFORM"
    --file "$DOCKERFILE"
    --progress=plain
    --provenance=false
    --sbom=false
    --build-arg "POSTGRES_BASE=$BASE_IMAGE"
    --build-arg "SOURCE_DATE_EPOCH=$SOURCE_DATE_EPOCH"
    --build-arg "PGRUST_VERSION=$VERSION"
    --build-arg "PGRUST_COMMIT=$COMMIT"
    --build-arg "PGRUST_BUILD_ID=$BUILD_ID"
    --build-arg "PGRUST_CREATED=$CREATED_UTC"
    --build-arg "PGRUST_PLATFORM=$PLATFORM"
    --build-arg "PGRUST_ARCH=$ARCH_CANON"
    --build-arg "PGRUST_BASE_DIGEST=$BASE_DIGEST"
    --build-arg "PGRUST_ARTIFACT_SHA256=$TARBALL_SHA256"
    --tag "$TAG"
    --output "type=oci,dest=$BUILD_OCI,rewrite-timestamp=true"
    --metadata-file "$BUILD_META"
    "$STAGE_DIR")
if ! "${cmd[@]}"; then
    die "docker buildx build failed"
fi
if [ ! -s "$BUILD_OCI" ]; then
    die "buildx did not produce an OCI archive"
fi
if [ ! -s "$BUILD_META" ]; then
    die "buildx did not produce metadata JSON"
fi

if [ -n "$OUTPUT_OCI_ABS" ]; then
    python3 - "$BUILD_OCI" "$OUTPUT_OCI_ABS" <<'PY'
import shutil
import sys
shutil.copyfile(sys.argv[1], sys.argv[2])
PY
fi

if [ "$LOADED_IMAGE" = "1" ]; then
    load_out="$TMP/docker-load.out"
    if ! docker load -i "$BUILD_OCI" > "$load_out" 2>&1; then
        while IFS= read -r line; do
            printf '%s\n' "$line" >&2
        done < "$load_out"
        die "docker load failed"
    fi
    while IFS= read -r line; do
        printf '%s\n' "$line"
    done < "$load_out"
    if ! docker image inspect "$TAG" > "$TMP/image-inspect.json" 2>/dev/null; then
        manifest_digest="$(python3 - "$BUILD_META" <<'PY'
import json
import sys
with open(sys.argv[1], encoding="utf-8") as handle:
    meta = json.load(handle)
print(meta.get("containerimage.digest", ""))
PY
)"
        if [ -n "$manifest_digest" ] && docker image inspect "$manifest_digest" > "$TMP/image-inspect.json" 2>/dev/null; then
            docker tag "$manifest_digest" "$TAG"
            docker image inspect "$TAG" > "$TMP/image-inspect.json"
        else
            die "loaded image is not addressable as tag or manifest digest: $TAG"
        fi
    fi
fi

if [ -n "$DOCKER_ARCHIVE_ABS" ]; then
    if ! docker save -o "$DOCKER_ARCHIVE_ABS" "$TAG"; then
        die "docker save failed"
    fi
fi

if [ -n "$METADATA_OUT_ABS" ]; then
    python3 - \
        "$METADATA_OUT_ABS" "$TAG" "$DOCKER_PLATFORM" "$ARCH_CANON" \
        "$BASE_IMAGE" "$BASE_DIGEST" "$VERSION" "$COMMIT" "$BUILD_ID" \
        "$SOURCE_DATE_EPOCH" "$CREATED_UTC" "$TARBALL_ABS" "$TARBALL_SHA256" \
        "$OUTPUT_OCI_ABS" "$BUILD_OCI" "$BUILD_META" "$DOCKER_ARCHIVE_ABS" \
        "$LOADED_IMAGE" "$TMP/image-inspect.json" "$UNPACKED_ROOT" \
        "$ENTRYPOINT_SRC" "$ENTRYPOINT_WRAPPER" <<'PY'
import hashlib
import json
import os
import sys

(
    out_path,
    tag,
    docker_platform,
    arch,
    base_image,
    base_digest,
    version,
    commit,
    build_id,
    epoch_s,
    created,
    tarball_path,
    tarball_sha,
    output_oci,
    built_oci,
    meta_path,
    docker_archive,
    loaded_s,
    inspect_path,
    unpacked_root,
    entrypoint_src,
    entrypoint_wrapper,
) = sys.argv[1:23]


def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def file_info(path):
    if not path or not os.path.isfile(path):
        return None
    return {
        "path": path,
        "size_bytes": os.path.getsize(path),
        "sha256": sha256_file(path),
    }


with open(meta_path, encoding="utf-8") as handle:
    buildx_meta = json.load(handle)
with open(os.path.join(unpacked_root, "BUILD_INFO.json"), encoding="utf-8") as handle:
    build_info = json.load(handle)

inspected = None
if loaded_s == "1" and os.path.isfile(inspect_path) and os.path.getsize(inspect_path) > 0:
    with open(inspect_path, encoding="utf-8") as handle:
        raw = json.load(handle)
    if isinstance(raw, list) and raw:
        entry = raw[0]
        config = entry.get("Config") or {}
        inspected = {
            "image_id": entry.get("Id"),
            "architecture": entry.get("Architecture"),
            "os": entry.get("Os"),
            "size_bytes": entry.get("Size"),
            "user": config.get("User"),
            "labels": config.get("Labels"),
            "entrypoint": config.get("Entrypoint"),
            "cmd": config.get("Cmd"),
            "exposed_ports": config.get("ExposedPorts"),
            "volumes": config.get("Volumes"),
        }

binary_hashes = {}
for binary in (
    "postgres",
    "initdb",
    "psql",
    "pg_controldata",
    "pg_checksums",
    "pg_waldump",
):
    path = os.path.join(unpacked_root, "bin", binary)
    binary_hashes[binary] = {
        "size_bytes": os.path.getsize(path),
        "sha256": sha256_file(path),
    }

oci_info = file_info(output_oci) if output_oci else None
built_oci_info = file_info(built_oci) if built_oci else None
if oci_info is None:
    oci_info = None
archive_info = file_info(docker_archive) if docker_archive else None

metadata = {
    "schema_version": 1,
    "mode": "local-container-image-build",
    "local_only": True,
    "pushed": False,
    "signed": False,
    "attested": False,
    "image_sbom_generated": False,
    "tag": tag,
    "platform": docker_platform,
    "architecture": arch,
    "runtime_user": (inspected or {}).get("user") or "postgres",
    "runtime_non_root": True,
    "base_image": base_image,
    "base_digest": base_digest,
    "version": version,
    "commit": commit,
    "build_id": build_id,
    "source_date_epoch": int(epoch_s),
    "created": created,
    "source_artifact": {
        "path": tarball_path,
        "basename": os.path.basename(tarball_path),
        "sha256": tarball_sha,
        "build_info": build_info,
    },
    "oci_archive": oci_info,
    "built_oci_archive_sha256": (built_oci_info or {}).get("sha256"),
    "built_oci_archive_size_bytes": (built_oci_info or {}).get("size_bytes"),
    "docker_archive": archive_info,
    "buildx_metadata": {
        "manifest_digest": buildx_meta.get("containerimage.digest"),
        "config_digest": buildx_meta.get("containerimage.config.digest"),
        "descriptor": buildx_meta.get("containerimage.descriptor"),
    },
    "loaded": loaded_s == "1",
    "loaded_image": inspected,
    "binary_sha256": binary_hashes,
    "entrypoint_source_sha256": sha256_file(entrypoint_src),
    "entrypoint_wrapper_sha256": sha256_file(entrypoint_wrapper),
    "dockerfile": "scripts/release/container/Dockerfile",
}
with open(out_path, "w", encoding="utf-8") as handle:
    json.dump(metadata, handle, indent=2, sort_keys=True)
    handle.write("\n")
PY
fi

summary="$(python3 - "$BUILD_META" "$BUILD_OCI" "$OUTPUT_OCI_ABS" "$TAG" <<'PY'
import hashlib
import json
import os
import sys

meta_path, built_oci, output_oci, tag = sys.argv[1:5]
with open(meta_path, encoding="utf-8") as handle:
    meta = json.load(handle)


def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


print(f"image: {tag}")
print(f"manifest digest: {meta.get('containerimage.digest')}")
print(f"config digest: {meta.get('containerimage.config.digest')}")
print(f"built OCI sha256: {sha256_file(built_oci)} ({os.path.getsize(built_oci)} bytes)")
if output_oci and os.path.isfile(output_oci):
    print(f"output OCI: {output_oci} sha256 {sha256_file(output_oci)} ({os.path.getsize(output_oci)} bytes)")
PY
)"
printf '%s\n' "$summary"
if [ "$LOADED_IMAGE" = "1" ]; then
    printf 'loaded local image: %s\n' "$TAG"
fi
printf 'container image build: OK\n'
