#!/usr/bin/env bash
# generate_container_sbom.sh — generate and validate a CycloneDX container
# image SBOM with pinned syft 1.58.0 in Docker.
#
# Scans an OCI or docker-save image archive (read-only mount), writes a
# CycloneDX JSON SBOM, and validates:
#   * CycloneDX JSON structure + generator syft 1.58.0
#   * root component pgrust <version>
#   * OS package components are present (dpkg/pkg:deb coverage)
#   * reports whether syft identified pgrust binaries as package components
#     (stripped Rust binaries normally are not; this is reported, not faked)
# Optionally compares against the source SBOM (component counts/overlap).
#
# No registry push/pull of the subject image, no signing, no attestations.
# Exit status: 0 success, 1 validation/syft error, 2 usage error.

set -euo pipefail

export LC_ALL=C
export TZ=UTC

SCRIPT_NAME="$(basename "$0")"
DEFAULT_SYFT_IMAGE="anchore/syft@sha256:1be4f32a53fdf0e20751603b88a26853044648089a017cc5cad7f5778a9fda03"
SYFT_VERSION="1.58.0"

usage() {
    cat <<'EOF'
usage:
  scripts/release/generate_container_sbom.sh --archive FILE \
      --archive-format oci|docker --version VERSION --output FILE [options]

Generate a CycloneDX JSON container-image SBOM with the pinned
anchore/syft 1.58.0 image and validate it. The subject archive is mounted
read-only; only the output directory is writable. No image is pulled/pushed
by this script (the pinned syft tool image must be available locally or
pullable by Docker). Local validation only; no attestation is created.

Required:
  --archive FILE          OCI archive (build_container_image.sh --output-oci)
                          or docker-save archive to scan.
  --archive-format FORMAT oci (syft oci-archive:) or docker (docker-archive:).
  --version VERSION       Release version recorded as the root component
                          pgrust <version>.
  --output FILE           CycloneDX JSON output path.

Options:
  --source-sbom FILE      Optional source SBOM (cargo-cyclonedx JSON) to
                          validate and compare counts/overlap against.
  --syft-image IMAGE      Digest-pinned syft image (default:
                          anchore/syft@sha256:1be4f32a...fda03, v1.58.0).
  --check                 Validate arguments/tools/input archive and print the
                          planned syft invocation only (no Docker call).
  -h, --help              Show help and exit.

Exit status: 0 success, 1 validation/syft error, 2 usage error.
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

ARCHIVE=""
ARCHIVE_FORMAT=""
VERSION=""
OUTPUT=""
SOURCE_SBOM=""
SYFT_IMAGE="${PGRUST_SBOM_SYFT_IMAGE:-$DEFAULT_SYFT_IMAGE}"
CHECK_MODE=0

while [ "$#" -gt 0 ]; do
    case "$1" in
        -h|--help)
            usage
            exit 0
            ;;
        --archive)
            need_arg "$1" "$#"
            ARCHIVE="$2"
            shift 2
            ;;
        --archive-format)
            need_arg "$1" "$#"
            ARCHIVE_FORMAT="$2"
            shift 2
            ;;
        --version)
            need_arg "$1" "$#"
            VERSION="$2"
            shift 2
            ;;
        --output)
            need_arg "$1" "$#"
            OUTPUT="$2"
            shift 2
            ;;
        --source-sbom)
            need_arg "$1" "$#"
            SOURCE_SBOM="$2"
            shift 2
            ;;
        --syft-image)
            need_arg "$1" "$#"
            SYFT_IMAGE="$2"
            shift 2
            ;;
        --check)
            CHECK_MODE=1
            shift
            ;;
        -*)
            usage_error "unknown option: $1"
            ;;
        *)
            usage_error "unexpected argument: $1"
            ;;
    esac
done

[ -n "$ARCHIVE" ] || usage_error "--archive is required"
[ -n "$ARCHIVE_FORMAT" ] || usage_error "--archive-format is required"
[ -n "$VERSION" ] || usage_error "--version is required"
[ -n "$OUTPUT" ] || usage_error "--output is required"
case "$ARCHIVE_FORMAT" in
    oci|docker) ;;
    *) usage_error "--archive-format must be oci or docker" ;;
esac
case "$VERSION" in
    ''|*[!0-9A-Za-z._+-]*)
        usage_error "invalid --version token"
        ;;
esac
case "$SYFT_IMAGE" in
    *@sha256:*)
        digest_part="${SYFT_IMAGE##*@}"
        if ! [[ "$digest_part" =~ ^sha256:[0-9a-f]{64}$ ]]; then
            usage_error "--syft-image must be digest-pinned as repo@sha256:<64 lowercase hex>"
        fi
        ;;
    *)
        usage_error "--syft-image must be digest-pinned (repo@sha256:<64 hex>)"
        ;;
esac

case "$ARCHIVE" in
    /*) ARCHIVE_ABS="$ARCHIVE" ;;
    *) ARCHIVE_ABS="$PWD/$ARCHIVE" ;;
esac
if [ ! -f "$ARCHIVE_ABS" ]; then
    die "image archive not found: $ARCHIVE"
fi
if [ -n "$SOURCE_SBOM" ]; then
    case "$SOURCE_SBOM" in
        /*) SOURCE_SBOM_ABS="$SOURCE_SBOM" ;;
        *) SOURCE_SBOM_ABS="$PWD/$SOURCE_SBOM" ;;
    esac
    if [ ! -f "$SOURCE_SBOM_ABS" ]; then
        die "source SBOM not found: $SOURCE_SBOM"
    fi
else
    SOURCE_SBOM_ABS=""
fi
case "$OUTPUT" in
    /*) OUTPUT_ABS="$OUTPUT" ;;
    *) OUTPUT_ABS="$PWD/$OUTPUT" ;;
esac
OUT_DIR="$(cd "$(dirname "$OUTPUT_ABS")" 2>/dev/null && pwd || true)"
if [ -z "$OUT_DIR" ]; then
    die "output directory does not exist: $(dirname "$OUTPUT_ABS")"
fi
OUT_NAME="$(basename "$OUTPUT_ABS")"
OUTPUT_ABS="$OUT_DIR/$OUT_NAME"
case "$OUT_NAME" in
    *','*|*'
'*)
        die "--output basename must not contain a comma or newline (syft CSV)"
        ;;
esac

if ! command -v python3 >/dev/null 2>&1; then
    die "required tool 'python3' not found in PATH"
fi
if ! command -v docker >/dev/null 2>&1; then
    die "required tool 'docker' not found in PATH"
fi

if [ "$ARCHIVE_FORMAT" = "oci" ]; then
    SYFT_REF="oci-archive:/in/archive.tar"
else
    SYFT_REF="docker-archive:/in/archive.tar"
fi

if [ "$CHECK_MODE" = "1" ]; then
    printf 'container SBOM plan:\n'
    printf '  archive: %s (%s -> %s)\n' "$ARCHIVE_ABS" "$ARCHIVE_FORMAT" "$SYFT_REF"
    printf '  syft image: %s (v%s)\n' "$SYFT_IMAGE" "$SYFT_VERSION"
    printf '  output: %s\n' "$OUTPUT_ABS"
    if [ -n "$SOURCE_SBOM_ABS" ]; then
        printf '  source SBOM comparison: %s\n' "$SOURCE_SBOM_ABS"
    fi
    printf '  catalogs: image OS packages (file-only cataloger disabled)\n'
    printf 'check: OK\n'
    exit 0
fi

if ! version_out="$(docker run --rm "$SYFT_IMAGE" version 2>/dev/null)"; then
    die "pinned syft image $SYFT_IMAGE is unavailable or Docker is not reachable"
fi
if ! grep -qE "^Version:[[:space:]]+$SYFT_VERSION$" <<< "$version_out"; then
    die "pinned syft image $SYFT_IMAGE is not v$SYFT_VERSION"
fi

rm -f "$OUTPUT_ABS"
printf 'generating container SBOM: %s -> %s (syft %s)\n' "$ARCHIVE_ABS" "$OUTPUT_ABS" "$SYFT_VERSION"
if ! docker run --rm --user "$(id -u):$(id -g)" \
    --tmpfs /tmp:rw,mode=1777 \
    -e HOME=/tmp -e TMPDIR=/tmp \
    -v "$ARCHIVE_ABS:/in/archive.tar:ro" \
    -v "$OUT_DIR:/out" \
    "$SYFT_IMAGE" scan "$SYFT_REF" \
        --source-name pgrust \
        --source-version "$VERSION" \
        --select-catalogers=-file \
        -o "cyclonedx-json=/out/$OUT_NAME" \
        -q; then
    rm -f "$OUTPUT_ABS"
    die "syft container SBOM generation failed"
fi
if [ ! -s "$OUTPUT_ABS" ]; then
    rm -f "$OUTPUT_ABS"
    die "syft did not produce a non-empty SBOM"
fi

python3 - "$OUTPUT_ABS" "$VERSION" "$SYFT_VERSION" "$SOURCE_SBOM_ABS" <<'PY'
import hashlib
import json
import os
import sys

path, version, syft_version, source_path = sys.argv[1:5]


def fail(message):
    raise SystemExit(f"container SBOM validation FAILED: {message}")


def sha256_file(file_path):
    h = hashlib.sha256()
    with open(file_path, "rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


with open(path, encoding="utf-8") as handle:
    try:
        doc = json.load(handle)
    except json.JSONDecodeError as exc:
        fail(f"invalid JSON: {exc}")

if doc.get("bomFormat") != "CycloneDX":
    fail(f"unexpected bomFormat: {doc.get('bomFormat')!r}")
spec_version = doc.get("specVersion")
if spec_version not in {"1.5", "1.6", "1.7"}:
    fail(f"unexpected specVersion: {spec_version!r}")

metadata = doc.get("metadata")
if not isinstance(metadata, dict):
    fail("metadata is missing or not an object")
root = metadata.get("component")
if not isinstance(root, dict):
    fail("metadata.component is missing")
if root.get("name") != "pgrust" or root.get("version") != version:
    fail(
        f"unexpected root component: {root.get('name')!r} {root.get('version')!r} "
        f"(expected pgrust {version})"
    )

tools_raw = metadata.get("tools")
tools = []
if isinstance(tools_raw, list):
    for entry in tools_raw:
        if isinstance(entry, dict) and isinstance(entry.get("components"), list):
            tools.extend(entry["components"])
        elif isinstance(entry, dict):
            tools.append(entry)
elif isinstance(tools_raw, dict):
    tools.extend(tools_raw.get("components") or [])
if not any(
    isinstance(tool, dict)
    and tool.get("name") == "syft"
    and str(tool.get("version")) == syft_version
    for tool in tools
):
    fail(f"metadata.tools does not record syft {syft_version}")

components = doc.get("components")
if not isinstance(components, list) or not components:
    fail("components is missing or empty")

os_packages = []
binary_hits = []
missing_versions = 0
for index, component in enumerate(components):
    if not isinstance(component, dict):
        fail(f"component #{index} is not an object")
    name = component.get("name")
    if not isinstance(name, str) or not name.strip():
        fail(f"component #{index} has no name")
    comp_version = component.get("version")
    if not isinstance(comp_version, str) or not comp_version.strip():
        missing_versions += 1
    purl = component.get("purl") or ""
    if isinstance(purl, str) and purl.startswith("pkg:deb/"):
        os_packages.append((name, comp_version))
    lowered = json.dumps(component).lower()
    if "pgrust" in lowered:
        binary_hits.append(component.get("name"))
if missing_versions:
    fail(f"{missing_versions} components have no version")
if not os_packages:
    fail("no OS package components (pkg:deb/) found in the container SBOM")

# Debian base OS packages should include dpkg's package database entries.
if len(os_packages) < 20:
    fail(f"OS package coverage suspiciously small: {len(os_packages)} pkg:deb components")

pairs = {
    (component.get("name"), component.get("version"))
    for component in components
    if isinstance(component, dict)
}
print("container SBOM validation OK")
print(f"  CycloneDX {spec_version}; components={len(components)}; unique={len(pairs)}")
print(f"  root component: pgrust {version}")
print(f"  OS packages (pkg:deb): {len(os_packages)}")
pgrust_named = sorted(set(name for name in binary_hits if name))
if pgrust_named:
    print(f"  pgrust-named components: {', '.join(pgrust_named)}")
else:
    print(
        "  pgrust binary package components: not identified by syft "
        "(stripped Rust binaries; image labels + BUILD_INFO carry version/revision)"
    )

if source_path:
    with open(source_path, encoding="utf-8") as handle:
        source_doc = json.load(handle)
    if source_doc.get("bomFormat") != "CycloneDX":
        fail("source SBOM is not CycloneDX JSON")
    source_components = source_doc.get("components")
    if not isinstance(source_components, list) or not source_components:
        fail("source SBOM has no components")
    source_pairs = {
        (c.get("name"), c.get("version"))
        for c in source_components
        if isinstance(c, dict)
    }
    overlap = source_pairs & pairs
    source_root = (source_doc.get("metadata") or {}).get("component") or {}
    print(
        f"  source SBOM: {source_path} sha256={sha256_file(source_path)} "
        f"components={len(source_components)} unique={len(source_pairs)}"
    )
    print(
        f"  source root component: {source_root.get('name')} {source_root.get('version')}"
    )
    print(
        f"  overlap with container SBOM (name,version): {len(overlap)} "
        "(expected 0: Rust source deps vs Debian OS packages/client tools)"
    )

print(f"  container SBOM sha256={sha256_file(path)} bytes={os.path.getsize(path)}")
PY

printf 'container SBOM OK: %s\n' "$OUTPUT_ABS"
