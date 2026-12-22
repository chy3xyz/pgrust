#!/usr/bin/env bash
# Generate a CycloneDX JSON SBOM for pgrust and validate its basic contents.
#
# Validated paths (W76, see docs/release/sbom-validation.md):
#   * cargo-cyclonedx 0.5.10: main_main/full source SBOM, CycloneDX 1.5.
#     cargo-cyclonedx emits one SBOM per workspace member next to each
#     Cargo.toml and always appends ".json" to --override-filename, so this
#     script runs it in a throwaway copy of the checkout, copies only the
#     main_main SBOM, and validates it against Cargo.lock.
#   * syft 1.58.0: whole-checkout inventory SBOM, CycloneDX JSON 1.7.
#     Syft is a cross-check/inventory tool, not a replacement for the shipped
#     main_main graph SBOM (see docs/release/sbom-validation.md).
#
# Docker mode mounts the checkout read-only and installs pinned tools into a
# cache directory outside the repository; it does not install anything on the
# host. Local mode requires the pinned tools already on PATH (or CARGO_BIN_DIR)
# and never installs them.

set -euo pipefail

usage() {
  cat <<'EOF'
Usage: scripts/release/generate_sbom.sh [OPTIONS]

Generate a CycloneDX JSON SBOM for the pgrust checkout and validate it.
Defaults to Docker mode with pinned images/tools and a cache outside the repo.

Options:
  --mode MODE               cargo-cyclonedx (default) or syft.
  --output FILE             Output CycloneDX JSON file (required).
  --repo DIR                pgrust checkout (default: repository root).
  --version VERSION         Release version for SBOM metadata/filenames
                            (default: $PGRUST_SBOM_VERSION, else git describe,
                            else 0.0.0; pass e.g. 0.4-beta in release automation).
  --target TARGET           cargo-cyclonedx target triple or 'all'
                            (default: all; consistent across hosts).
  --source-date-epoch SECS  SOURCE_DATE_EPOCH for reproducible cargo-cyclonedx
                            output (default: $SOURCE_DATE_EPOCH, else HEAD
                            commit time, else current time).
  --docker                  Run in Docker (default; env PGRUST_SBOM_RUN_MODE).
  --local                   Use tools already on PATH/CARGO_BIN_DIR (no installs).
  --cache-dir DIR           Docker tool/Cargo/Rustup cache
                            (default: ${TMPDIR:-/tmp}/pgrust-sbom-cache).
  --image IMAGE             Docker image for cargo-cyclonedx.
  --syft-image IMAGE        Docker image for syft.
  -h, --help                Show this help and exit.

Environment:
  PGRUST_SBOM_TOOL              cargo-cyclonedx|syft (same as --mode)
  PGRUST_SBOM_RUN_MODE          docker|local (same as --docker/--local)
  PGRUST_SBOM_CACHE_DIR
  PGRUST_SBOM_DOCKER_IMAGE
  PGRUST_SBOM_SYFT_IMAGE
  PGRUST_SBOM_VERSION
  PGRUST_SBOM_TARGET
  PGRUST_SBOM_SOURCE_DATE_EPOCH  Same as --source-date-epoch when set
  CARGO_BIN_DIR                 Prepended to PATH in --local mode.
  CARGO_CYCLONEDX_VERSION       Pinned version (default 0.5.10).
  SYFT_VERSION                  Pinned version (default 1.58.0).

Examples:
  scripts/release/generate_sbom.sh --mode cargo-cyclonedx \
    --version 0.4-beta --output target/sbom/pgrust-0.4-beta-source.cdx.json
  scripts/release/generate_sbom.sh --mode syft --version 0.4-beta \
    --output target/sbom/pgrust-0.4-beta-inventory.cdx.json
  scripts/release/generate_sbom.sh --local --mode cargo-cyclonedx ...

Validation performed after generation:
  * JSON parses and bomFormat is CycloneDX with the expected specVersion.
  * metadata.component has a name; metadata.tools records the pinned tool.
  * components is non-empty and every component has name and version.
  * cargo-cyclonedx: every component name/version is in Cargo.lock and the
    root component is main_main.
  * syft: every Cargo.lock package name/version is covered by the inventory.
EOF
}

SBOM_MODE="${PGRUST_SBOM_TOOL:-cargo-cyclonedx}"
RUN_MODE="${PGRUST_SBOM_RUN_MODE:-docker}"
OUTPUT=""
REPO=""
VERSION="${PGRUST_SBOM_VERSION:-}"
TARGET="${PGRUST_SBOM_TARGET:-all}"
SOURCE_DATE_EPOCH="${PGRUST_SBOM_SOURCE_DATE_EPOCH:-${SOURCE_DATE_EPOCH:-}}"
CACHE_DIR="${PGRUST_SBOM_CACHE_DIR:-${TMPDIR:-/tmp}/pgrust-sbom-cache}"
IMAGE="${PGRUST_SBOM_DOCKER_IMAGE:-rust@sha256:a339861ae23e9abb272cea45dfafde21760d2ce6577a70f8a926153677902663}"
SYFT_IMAGE="${PGRUST_SBOM_SYFT_IMAGE:-anchore/syft@sha256:1be4f32a53fdf0e20751603b88a26853044648089a017cc5cad7f5778a9fda03}"
CARGO_CYCLONEDX_VERSION="${CARGO_CYCLONEDX_VERSION:-0.5.10}"
SYFT_VERSION="${SYFT_VERSION:-1.58.0}"

while [ "$#" -gt 0 ]; do
  case "$1" in
    --mode)
      [ "$#" -ge 2 ] || { echo "error: --mode needs a value" >&2; exit 2; }
      SBOM_MODE="$2"
      shift
      ;;
    --output)
      [ "$#" -ge 2 ] || { echo "error: --output needs a value" >&2; exit 2; }
      OUTPUT="$2"
      shift
      ;;
    --repo)
      [ "$#" -ge 2 ] || { echo "error: --repo needs a value" >&2; exit 2; }
      REPO="$2"
      shift
      ;;
    --version)
      [ "$#" -ge 2 ] || { echo "error: --version needs a value" >&2; exit 2; }
      VERSION="$2"
      shift
      ;;
    --target)
      [ "$#" -ge 2 ] || { echo "error: --target needs a value" >&2; exit 2; }
      TARGET="$2"
      shift
      ;;
    --source-date-epoch)
      [ "$#" -ge 2 ] || { echo "error: --source-date-epoch needs a value" >&2; exit 2; }
      SOURCE_DATE_EPOCH="$2"
      shift
      ;;
    --docker) RUN_MODE=docker ;;
    --local) RUN_MODE=local ;;
    --cache-dir)
      [ "$#" -ge 2 ] || { echo "error: --cache-dir needs a value" >&2; exit 2; }
      CACHE_DIR="$2"
      shift
      ;;
    --image)
      [ "$#" -ge 2 ] || { echo "error: --image needs a value" >&2; exit 2; }
      IMAGE="$2"
      shift
      ;;
    --syft-image)
      [ "$#" -ge 2 ] || { echo "error: --syft-image needs a value" >&2; exit 2; }
      SYFT_IMAGE="$2"
      shift
      ;;
    -h|--help) usage; exit 0 ;;
    *)
      echo "error: unknown option '$1' (try --help)" >&2
      exit 2
      ;;
  esac
  shift
done

case "$SBOM_MODE" in
  cargo-cyclonedx|syft) ;;
  *) echo "error: invalid mode '$SBOM_MODE' (use cargo-cyclonedx or syft)" >&2; exit 2 ;;
esac
case "$RUN_MODE" in
  docker|local) ;;
  *) echo "error: invalid run mode '$RUN_MODE' (use docker or local)" >&2; exit 2 ;;
esac

if [ -z "$OUTPUT" ]; then
  echo "error: --output is required (try --help)" >&2
  exit 2
fi
if [ -z "$REPO" ]; then
  REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
fi
if [ ! -d "$REPO" ] || [ ! -f "$REPO/Cargo.lock" ] || [ ! -f "$REPO/crates/backend/main/main_main/Cargo.toml" ]; then
  echo "error: '$REPO' is not a pgrust checkout (missing Cargo.lock or main_main manifest)" >&2
  exit 2
fi
REPO="$(cd "$REPO" && pwd)"
if ! command -v python3 >/dev/null 2>&1; then
  echo "error: python3 is required for SBOM validation" >&2
  exit 2
fi
if [ -n "${CARGO_BIN_DIR:-}" ] && [ "$RUN_MODE" = "local" ]; then
  export PATH="$CARGO_BIN_DIR:$PATH"
fi

case "$OUTPUT" in
  /*) OUTPUT_ABS="$OUTPUT" ;;
  *) OUTPUT_ABS="$(pwd)/$OUTPUT" ;;
esac
OUT_DIR="$(dirname "$OUTPUT_ABS")"
OUT_NAME="$(basename "$OUTPUT_ABS")"
mkdir -p "$OUT_DIR"
OUT_DIR="$(cd "$OUT_DIR" && pwd)"
OUTPUT_ABS="$OUT_DIR/$OUT_NAME"

if [ -z "$VERSION" ]; then
  if command -v git >/dev/null 2>&1 && git -C "$REPO" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    VERSION="$(git -C "$REPO" describe --tags --always --dirty 2>/dev/null || true)"
    VERSION="${VERSION#v}"
  fi
fi
if [ -z "$VERSION" ]; then
  VERSION="0.0.0"
fi
case "$VERSION" in
  ''|*[!0-9A-Za-z._+-]*)
    echo "error: version '$VERSION' contains unsafe filename characters" >&2
    exit 2
    ;;
esac

if [ -z "$SOURCE_DATE_EPOCH" ]; then
  if command -v git >/dev/null 2>&1 && git -C "$REPO" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    SOURCE_DATE_EPOCH="$(git -C "$REPO" show -s --format=%ct HEAD 2>/dev/null || true)"
  fi
fi
if [ -z "$SOURCE_DATE_EPOCH" ]; then
  SOURCE_DATE_EPOCH="$(date +%s)"
fi
case "$SOURCE_DATE_EPOCH" in
  ''|*[!0-9]*)
    echo "error: SOURCE_DATE_EPOCH must be a non-negative integer, got '$SOURCE_DATE_EPOCH'" >&2
    exit 2
    ;;
esac

sha256_file() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | awk '{print $1}'
  else
    echo "error: need sha256sum or shasum for checksum reporting" >&2
    exit 2
  fi
}

copy_workspace() {
  local src="$1" dst="$2"
  mkdir -p "$dst"
  tar -C "$src" \
    --exclude ./target \
    --exclude ./.git \
    --exclude ./.cache \
    -cf - . | tar -C "$dst" -xf -
}

TMP_WORK=""
cleanup() {
  if [ -n "$TMP_WORK" ] && [ -d "$TMP_WORK" ]; then
    rm -rf "$TMP_WORK"
  fi
}
trap cleanup EXIT

rm -f "$OUTPUT_ABS"

validate_sbom() {
  local file="$1" mode="$2" lockfile="$3" expected_tool_version="$4"
  python3 - "$file" "$mode" "$lockfile" "$expected_tool_version" <<'PY'
import json
import re
import sys

path, mode, lockfile, expected_tool_version = sys.argv[1:5]


def fail(message):
    raise SystemExit(f"SBOM validation FAILED: {message}")


with open(path, encoding="utf-8") as handle:
    try:
        doc = json.load(handle)
    except json.JSONDecodeError as exc:
        fail(f"invalid JSON: {exc}")

if doc.get("bomFormat") != "CycloneDX":
    fail(f"unexpected bomFormat: {doc.get('bomFormat')!r}")

spec_version = doc.get("specVersion")
allowed_specs = {"cargo-cyclonedx": {"1.5"}, "syft": {"1.5", "1.6", "1.7"}}[mode]
if spec_version not in allowed_specs:
    fail(f"unexpected specVersion: {spec_version!r} (expected {sorted(allowed_specs)})")

metadata = doc.get("metadata")
if not isinstance(metadata, dict):
    fail("metadata is missing or not an object")
root_component = metadata.get("component")
if not isinstance(root_component, dict) or not root_component.get("name"):
    fail("metadata.component is missing a name")
if mode == "cargo-cyclonedx" and root_component.get("name") != "main_main":
    fail(f"unexpected root component: {root_component.get('name')!r} (expected 'main_main')")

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
tool_name = "cargo-cyclonedx" if mode == "cargo-cyclonedx" else "syft"
if not any(
    isinstance(tool, dict)
    and tool.get("name") == tool_name
    and str(tool.get("version")) == expected_tool_version
    for tool in tools
):
    fail(f"metadata.tools does not record {tool_name} {expected_tool_version}")

components = doc.get("components")
if not isinstance(components, list) or not components:
    fail("components is missing or empty")

pairs = []
for index, component in enumerate(components):
    if not isinstance(component, dict):
        fail(f"component #{index} is not an object")
    name = component.get("name")
    version = component.get("version")
    if not isinstance(name, str) or not name.strip():
        fail(f"component #{index} has no name")
    if not isinstance(version, str) or not version.strip():
        fail(f"component {name!r} has no version")
    pairs.append((name, version))

with open(lockfile, encoding="utf-8") as handle:
    lock_text = handle.read()
lock = set()
for block in lock_text.split("[[package]]")[1:]:
    name_match = re.search(r'^name = "([^"]+)"', block, re.MULTILINE)
    version_match = re.search(r'^version = "([^"]+)"', block, re.MULTILINE)
    if name_match and version_match:
        lock.add((name_match.group(1), version_match.group(1)))
if not lock:
    fail(f"no packages parsed from {lockfile}")

pair_set = set(pairs)
licensed = sum(1 for component in components if component.get("licenses"))

if mode == "cargo-cyclonedx":
    not_in_lock = sorted(pair_set - lock)
    if not_in_lock:
        sample = ", ".join(f"{name} {version}" for name, version in not_in_lock[:5])
        fail(f"{len(not_in_lock)} SBOM components are not in Cargo.lock (e.g. {sample})")
    path_components = sum(
        1 for component in components if "?download_url=file:" in (component.get("purl") or "")
    )
    registry_components = len(components) - path_components
else:
    missing_lock = sorted(lock - pair_set)
    if missing_lock:
        sample = ", ".join(f"{name} {version}" for name, version in missing_lock[:5])
        fail(f"Cargo.lock coverage incomplete: {len(missing_lock)} packages missing (e.g. {sample})")

print(f"SBOM validation OK ({mode})")
print(f"  bomFormat: CycloneDX {spec_version}")
print(f"  root component: {root_component.get('name')} {root_component.get('version', '')}".rstrip())
print(f"  generator: {tool_name} {expected_tool_version}")
print(f"  components: {len(components)} ({len(pair_set)} unique name/version)")
print(f"  licensed components: {licensed}")
print(f"  Cargo.lock packages: {len(lock)}")
if mode == "cargo-cyclonedx":
    print(
        f"  path/workspace components: {path_components}; "
        f"registry components: {registry_components}"
    )
    print(f"  lock check: all {len(pair_set)} SBOM components are present in Cargo.lock")
else:
    print(f"  lock check: all {len(lock)}/{len(lock)} Cargo.lock packages are covered")
PY
}

if [ "$SBOM_MODE" = "cargo-cyclonedx" ]; then
  OVERRIDE_STEM="pgrust-${VERSION}-source.cdx"
  SBOM_SRC_REL="crates/backend/main/main_main/${OVERRIDE_STEM}.json"

  if [ "$RUN_MODE" = "docker" ]; then
    if ! command -v docker >/dev/null 2>&1; then
      echo "error: docker not found; use --local or install Docker" >&2
      exit 2
    fi
    mkdir -p "$CACHE_DIR/cargo-home" "$CACHE_DIR/install" "$CACHE_DIR/rustup" "$CACHE_DIR/home"
    echo "== SBOM: cargo-cyclonedx ${CARGO_CYCLONEDX_VERSION} in ${IMAGE} (repo read-only) =="
    docker run --rm -i --user "$(id -u):$(id -g)" \
      -v "$REPO:/repo:ro" \
      -v "$CACHE_DIR:/cache" \
      -v "$OUT_DIR:/out" \
      -e HOME=/cache/home \
      -e RUSTUP_HOME=/cache/rustup \
      -e CARGO_HOME=/cache/cargo-home \
      -e CARGO_TARGET_DIR=/tmp/target \
      -e SOURCE_DATE_EPOCH="$SOURCE_DATE_EPOCH" \
      -e SBOM_VERSION="$VERSION" \
      -e SBOM_TARGET="$TARGET" \
      -e SBOM_OUT="$OUT_NAME" \
      -e CYCLONEDX_VERSION="$CARGO_CYCLONEDX_VERSION" \
      "$IMAGE" bash -s <<'INSIDE_DOCKER'
set -euo pipefail
export PATH="/cache/install/bin:/usr/local/cargo/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
rm -rf /tmp/sbom-work /tmp/target
mkdir -p /tmp/sbom-work /tmp/target
tar -C /repo --exclude ./target --exclude ./.git --exclude ./.cache -cf - . | tar -C /tmp/sbom-work -xf -
cd /tmp/sbom-work
echo "rustc: $(rustc --version)"
echo "cargo: $(cargo --version)"
current="$(cargo cyclonedx --version 2>/dev/null || true)"
case "$current" in
  *"$CYCLONEDX_VERSION"*) ;;
  *)
    cargo install --locked cargo-cyclonedx --version "$CYCLONEDX_VERSION" --root /cache/install
    ;;
esac
tool_version="$(cargo cyclonedx --version)"
case "$tool_version" in
  *"$CYCLONEDX_VERSION"*) ;;
  *)
    echo "error: cargo-cyclonedx version mismatch: '$tool_version' != $CYCLONEDX_VERSION" >&2
    exit 1
    ;;
esac
echo "tool: $tool_version"
SBOM_SRC="crates/backend/main/main_main/pgrust-${SBOM_VERSION}-source.cdx.json"
SOURCE_DATE_EPOCH="$SOURCE_DATE_EPOCH" cargo cyclonedx \
  --manifest-path crates/backend/main/main_main/Cargo.toml \
  --format json \
  --spec-version 1.5 \
  --features full \
  --target "$SBOM_TARGET" \
  --override-filename "pgrust-${SBOM_VERSION}-source.cdx"
if [ ! -f "$SBOM_SRC" ]; then
  echo "error: cargo-cyclonedx did not produce $SBOM_SRC" >&2
  exit 1
fi
cp "$SBOM_SRC" "/out/$SBOM_OUT"
INSIDE_DOCKER
  else
    if ! command -v cargo >/dev/null 2>&1; then
      echo "error: cargo not found in PATH${CARGO_BIN_DIR:+ or $CARGO_BIN_DIR}; use --docker" >&2
      exit 2
    fi
    current="$(cargo cyclonedx --version 2>/dev/null || true)"
    case "$current" in
      *"$CARGO_CYCLONEDX_VERSION"*) ;;
      *)
        echo "error: cargo-cyclonedx $CARGO_CYCLONEDX_VERSION not found on PATH (got: '${current}'); install it or use --docker" >&2
        exit 2
        ;;
    esac
    echo "== SBOM: cargo-cyclonedx ${CARGO_CYCLONEDX_VERSION} (local, throwaway workspace copy) =="
    echo "rustc: $(rustc --version)"
    echo "cargo: $(cargo --version)"
    echo "tool: $current"
    TMP_WORK="$(mktemp -d "${TMPDIR:-/tmp}/pgrust-sbom-work.XXXXXX")"
    copy_workspace "$REPO" "$TMP_WORK"
    (
      cd "$TMP_WORK"
      export CARGO_TARGET_DIR="$TMP_WORK/target"
      export SOURCE_DATE_EPOCH="$SOURCE_DATE_EPOCH"
      cargo cyclonedx \
        --manifest-path crates/backend/main/main_main/Cargo.toml \
        --format json \
        --spec-version 1.5 \
        --features full \
        --target "$TARGET" \
        --override-filename "pgrust-${VERSION}-source.cdx"
    )
    if [ ! -f "$TMP_WORK/$SBOM_SRC_REL" ]; then
      echo "error: cargo-cyclonedx did not produce $TMP_WORK/$SBOM_SRC_REL" >&2
      exit 1
    fi
    cp "$TMP_WORK/$SBOM_SRC_REL" "$OUTPUT_ABS"
  fi

  validate_sbom "$OUTPUT_ABS" "cargo-cyclonedx" "$REPO/Cargo.lock" "$CARGO_CYCLONEDX_VERSION"
else
  # syft mode
  if [ "$RUN_MODE" = "docker" ]; then
    if ! command -v docker >/dev/null 2>&1; then
      echo "error: docker not found; use --local or install Docker" >&2
      exit 2
    fi
    version_out="$(docker run --rm --user "$(id -u):$(id -g)" -e HOME=/tmp "$SYFT_IMAGE" version)"
    case "$version_out" in
      *"$SYFT_VERSION"*) ;;
      *)
        echo "error: syft version mismatch in ${SYFT_IMAGE}: expected $SYFT_VERSION" >&2
        exit 1
        ;;
    esac
    echo "== SBOM: syft ${SYFT_VERSION} in ${SYFT_IMAGE} (repo read-only) =="
    docker run --rm --user "$(id -u):$(id -g)" \
      -e HOME=/tmp \
      -v "$REPO:/repo:ro" \
      -v "$OUT_DIR:/out" \
      "$SYFT_IMAGE" scan dir:/repo \
        --source-name pgrust \
        --source-version "$VERSION" \
        --select-catalogers=-file \
        --exclude '**/target/**' \
        --exclude '**/.git/**' \
        -o "cyclonedx-json=/out/$OUT_NAME" \
        -q
  else
    if ! command -v syft >/dev/null 2>&1; then
      echo "error: syft not found in PATH${CARGO_BIN_DIR:+ or $CARGO_BIN_DIR}; use --docker" >&2
      exit 2
    fi
    version_out="$(syft version)"
    case "$version_out" in
      *"$SYFT_VERSION"*) ;;
      *)
        echo "error: syft version mismatch: expected $SYFT_VERSION" >&2
        exit 2
        ;;
    esac
    echo "== SBOM: syft ${SYFT_VERSION} (local) =="
    syft scan "dir:$REPO" \
      --source-name pgrust \
      --source-version "$VERSION" \
      --select-catalogers=-file \
      --exclude '**/target/**' \
      --exclude '**/.git/**' \
      -o "cyclonedx-json=$OUTPUT_ABS" \
      -q
  fi
  validate_sbom "$OUTPUT_ABS" "syft" "$REPO/Cargo.lock" "$SYFT_VERSION"
fi

if [ ! -f "$OUTPUT_ABS" ]; then
  echo "error: expected SBOM output was not produced: $OUTPUT_ABS" >&2
  exit 1
fi
echo "SBOM: $OUTPUT_ABS"
echo "SHA256: $(sha256_file "$OUTPUT_ABS")"
echo "SIZE: $(wc -c < "$OUTPUT_ABS" | tr -d ' ') bytes"
