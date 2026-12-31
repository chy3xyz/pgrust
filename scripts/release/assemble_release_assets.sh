#!/usr/bin/env bash
# assemble_release_assets.sh — validate packaged release artifacts plus the
# source CycloneDX SBOM and deterministically write aggregate SHA256SUMS and
# MANIFEST.txt for the draft GitHub Release.
#
# This script does not build or sign anything. It fails closed if a platform
# artifact, checksum sidecar, BUILD_INFO.json, or SBOM is missing, malformed,
# or inconsistent (including the W260 operator payload directories recorded in
# BUILD_INFO.json). It never contacts the network.
#
# See --help for usage. Compatible with macOS bash 3.2 and Linux bash.

set -euo pipefail

export LC_ALL=C
export TZ=UTC

SCRIPT_NAME="$(basename "$0")"

usage() {
    cat <<'EOF'
usage:
  scripts/release/assemble_release_assets.sh --version VERSION --commit COMMIT \
      --sbom FILE [options]

Validate packaged pgrust release artifacts and the source CycloneDX SBOM,
then deterministically write aggregate SHA256SUMS and MANIFEST.txt for the
draft GitHub Release. Does not build, sign, or use the network.

Modes:
  (default)              Validate inputs and write/refresh SHA256SUMS and
                         MANIFEST.txt in --dist-dir.
  --verify-only          Validate inputs and require existing SHA256SUMS and
                         MANIFEST.txt to match the deterministic output
                         byte-for-byte. Writes nothing.

Required:
  --version VERSION      Release version, e.g. 0.4-beta or 0.4.0 (a leading
                         "v" is not accepted; the tag is v<version>).
  --commit COMMIT        Git commit SHA (7-40 hex characters).
  --sbom FILE            Validated source SBOM from the supply-chain job,
                         named pgrust-<version>-source.cdx.json. It is copied
                         into --dist-dir if it is not already there.

Options:
  --tag TAG              Release tag (default: v<version>; must equal
                         v<version>).
  --dist-dir DIR         Directory containing platform artifacts and output
                         files (default: dist/release).
  --platform LABEL       Expected platform label, repeatable (e.g.
                         linux-x86_64). If omitted, platforms are discovered
                         from pgrust-<version>-*.tar.gz. If provided, missing
                         or unexpected tarballs fail validation.
  --lockfile FILE        Cargo.lock used to cross-check SBOM components and
                         record its SHA-256 in MANIFEST.txt.
  --sbom-generator-version VERSION
                         Expected cargo-cyclonedx version in SBOM metadata
                         (default: 0.5.10).
  -h, --help             Show this help and exit.

Expected inputs in --dist-dir per platform:
  pgrust-<version>-<platform>.tar.gz
  pgrust-<version>-<platform>.tar.gz.sha256
  pgrust-<version>-<platform>.BUILD_INFO.json
Plus the source SBOM:
  pgrust-<version>-source.cdx.json

Outputs written to --dist-dir:
  SHA256SUMS             # sorted tarball + source SBOM checksums
  MANIFEST.txt           # release identity, SBOM hash/metadata, platform rows

Exit status: 0 success, 1 validation/runtime error, 2 usage error.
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

MODE="assemble"
VERSION=""
TAG=""
COMMIT=""
DIST_DIR="dist/release"
SBOM=""
LOCKFILE=""
GENERATOR_VERSION="0.5.10"
PLATFORMS_RAW=""

while [ "$#" -gt 0 ]; do
    case "$1" in
        -h|--help)
            usage
            exit 0
            ;;
        --verify-only)
            MODE="verify"
            shift
            ;;
        --version)
            need_arg "$1" "$#"
            VERSION="$2"
            shift 2
            ;;
        --tag)
            need_arg "$1" "$#"
            TAG="$2"
            shift 2
            ;;
        --commit)
            need_arg "$1" "$#"
            COMMIT="$2"
            shift 2
            ;;
        --dist-dir)
            need_arg "$1" "$#"
            DIST_DIR="$2"
            shift 2
            ;;
        --sbom)
            need_arg "$1" "$#"
            SBOM="$2"
            shift 2
            ;;
        --lockfile)
            need_arg "$1" "$#"
            LOCKFILE="$2"
            shift 2
            ;;
        --platform)
            need_arg "$1" "$#"
            PLATFORMS_RAW="${PLATFORMS_RAW}${2}"$'\n'
            shift 2
            ;;
        --sbom-generator-version)
            need_arg "$1" "$#"
            GENERATOR_VERSION="$2"
            shift 2
            ;;
        -*) usage_error "unknown option: $1" ;;
        *) usage_error "unexpected argument: $1" ;;
    esac
done

if [ -z "$VERSION" ]; then usage_error "--version is required"; fi
if [ -z "$COMMIT" ]; then usage_error "--commit is required"; fi
if [ -z "$SBOM" ]; then usage_error "--sbom is required"; fi
if [ -z "$DIST_DIR" ]; then usage_error "--dist-dir must not be empty"; fi
if [ -z "$TAG" ]; then
    TAG="v$VERSION"
fi

if ! command -v python3 >/dev/null 2>&1; then
    die "python3 is required for release asset validation"
fi

if [ ! -d "$DIST_DIR" ]; then
    die "dist directory not found: $DIST_DIR"
fi
DIST_DIR="$(cd "$DIST_DIR" && pwd)"

if [ ! -f "$SBOM" ]; then
    die "source SBOM not found: $SBOM"
fi
SBOM_ABS="$(cd "$(dirname "$SBOM")" && pwd)/$(basename "$SBOM")"
SBOM_BASENAME="pgrust-${VERSION}-source.cdx.json"
if [ "$(basename "$SBOM_ABS")" != "$SBOM_BASENAME" ]; then
    die "source SBOM basename must be $SBOM_BASENAME (got $(basename "$SBOM_ABS"))"
fi
SBOM_DEST="$DIST_DIR/$SBOM_BASENAME"

if [ -n "$LOCKFILE" ]; then
    if [ ! -f "$LOCKFILE" ]; then
        die "lockfile not found: $LOCKFILE"
    fi
    LOCKFILE_ABS="$(cd "$(dirname "$LOCKFILE")" && pwd)/$(basename "$LOCKFILE")"
else
    LOCKFILE_ABS=""
fi

if ! python3 - "$MODE" "$VERSION" "$TAG" "$COMMIT" "$DIST_DIR" \
    "$SBOM_ABS" "$SBOM_DEST" "$LOCKFILE_ABS" "$GENERATOR_VERSION" \
    "$PLATFORMS_RAW" <<'PY'
import difflib
import hashlib
import json
import os
import re
import shutil
import sys
from pathlib import Path

(
    mode,
    version,
    tag,
    commit,
    dist_dir_s,
    sbom_src_s,
    sbom_dest_s,
    lockfile_s,
    generator_version,
    platforms_raw,
) = sys.argv[1:11]


def fail(message):
    print(f"assemble_release_assets: error: {message}", file=sys.stderr)
    raise SystemExit(1)


def sha256_file(path):
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


VERSION_RE = re.compile(r"^[0-9A-Za-z._+-]+$")
COMMIT_RE = re.compile(r"^[0-9a-f]{7,40}$")
PLATFORM_RE = re.compile(r"^[0-9A-Za-z][0-9A-Za-z._+-]*$")

if not VERSION_RE.match(version) or version.startswith(("-", ".")):
    fail(f"invalid --version {version!r}")
if tag != f"v{version}":
    fail(f"--tag {tag!r} must equal v{version} for release artifacts")
if not COMMIT_RE.match(commit):
    fail(f"invalid --commit {commit!r} (expected 7-40 lowercase hex characters)")
if not PLATFORM_RE.match(generator_version):
    fail(f"invalid --sbom-generator-version {generator_version!r}")

dist_dir = Path(dist_dir_s)
if not dist_dir.is_dir():
    fail(f"dist directory not found: {dist_dir}")

sbom_src = Path(sbom_src_s)
sbom_dest = Path(sbom_dest_s)
if not sbom_src.is_file():
    fail(f"source SBOM not found: {sbom_src}")

platforms = sorted({line.strip() for line in platforms_raw.splitlines() if line.strip()})
for platform in platforms:
    if not PLATFORM_RE.match(platform):
        fail(f"invalid --platform {platform!r}")

prefix = f"pgrust-{version}-"
suffix = ".tar.gz"
discovered = []
for path in sorted(dist_dir.glob(f"{prefix}*.tar.gz")):
    if not path.is_file():
        continue
    name = path.name
    platform = name[len(prefix):-len(suffix)]
    if PLATFORM_RE.match(platform):
        discovered.append(platform)
discovered = sorted(set(discovered))

if platforms:
    missing = sorted(set(platforms) - set(discovered))
    unexpected = sorted(set(discovered) - set(platforms))
    if missing:
        fail(f"missing platform tarball(s): {', '.join(missing)}")
    if unexpected:
        fail(f"unexpected platform tarball(s): {', '.join(unexpected)}")
else:
    if not discovered:
        fail(f"no platform tarballs matching {prefix}*.tar.gz in {dist_dir}")
    platforms = discovered

if mode == "assemble":
    if sbom_src.resolve() != sbom_dest.resolve():
        tmp_sbom = sbom_dest.with_name(f".{sbom_dest.name}.tmp.{os.getpid()}")
        shutil.copyfile(sbom_src, tmp_sbom)
        os.replace(tmp_sbom, sbom_dest)
else:
    if not sbom_dest.is_file():
        fail(f"source SBOM missing from dist directory: {sbom_dest}")
    if sbom_src.resolve() != sbom_dest.resolve() and sha256_file(sbom_src) != sha256_file(sbom_dest):
        fail("--sbom and dist SBOM differ")

if not sbom_dest.is_file():
    fail(f"source SBOM not found in dist directory: {sbom_dest}")

lockfile = Path(lockfile_s) if lockfile_s else None
if lockfile is not None and not lockfile.is_file():
    fail(f"lockfile not found: {lockfile}")

build_rows = []
for platform in platforms:
    tarball_name = f"pgrust-{version}-{platform}.tar.gz"
    tarball = dist_dir / tarball_name
    sidecar = dist_dir / f"{tarball_name}.sha256"
    build_info_path = dist_dir / f"pgrust-{version}-{platform}.BUILD_INFO.json"
    for path in (tarball, sidecar, build_info_path):
        if not path.is_file():
            fail(f"required release artifact missing: {path}")

    tarball_hash = sha256_file(tarball)
    sidecar_lines = [line for line in sidecar.read_text(encoding="utf-8").splitlines() if line.strip()]
    if len(sidecar_lines) != 1:
        fail(f"{sidecar.name} must contain exactly one checksum line")
    match = re.match(r"^([0-9a-fA-F]{64})\s+\*?(.+?)\s*$", sidecar_lines[0])
    if not match:
        fail(f"{sidecar.name} has invalid checksum format")
    sidecar_hash = match.group(1).lower()
    sidecar_name = match.group(2)
    if sidecar_name != tarball_name:
        fail(f"{sidecar.name} names {sidecar_name!r}, expected {tarball_name!r}")
    if sidecar_hash != tarball_hash:
        fail(f"{sidecar.name} SHA-256 does not match {tarball_name}")

    try:
        info = json.loads(build_info_path.read_text(encoding="utf-8"))
    except json.JSONDecodeError as exc:
        fail(f"{build_info_path.name} is not valid JSON: {exc}")
    if not isinstance(info, dict):
        fail(f"{build_info_path.name} must contain a JSON object")
    expected_fields = {
        "schema_version": 1,
        "name": "pgrust",
        "version": version,
        "tag": tag,
        "platform": platform,
        "profile": "dist",
        "features": "main_main/full",
    }
    for key, expected in expected_fields.items():
        if info.get(key) != expected:
            fail(
                f"{build_info_path.name}: {key} is {info.get(key)!r}, "
                f"expected {expected!r}"
            )
    info_commit = str(info.get("commit", "")).lower()
    if not info_commit or not (
        info_commit == commit
        or (len(commit) < 40 and info_commit.startswith(commit))
        or (len(info_commit) < 40 and commit.startswith(info_commit))
    ):
        fail(f"{build_info_path.name}: commit {info_commit!r} does not match {commit!r}")
    if info.get("dirty") is not False:
        fail(f"{build_info_path.name}: dirty must be false (got {info.get('dirty')!r})")
    expected_binaries = [
        "postgres",
        "initdb",
        "psql",
        "pg_controldata",
        "pg_checksums",
        "pg_waldump",
    ]
    if info.get("binaries") != expected_binaries:
        fail(
            f"{build_info_path.name}: binaries is {info.get('binaries')!r}, "
            f"expected {expected_binaries!r}"
        )
    expected_payload_dirs = ["deploy", "docs/runbooks", "scripts/ops"]
    if info.get("payload_dirs") != expected_payload_dirs:
        fail(
            f"{build_info_path.name}: payload_dirs is {info.get('payload_dirs')!r}, "
            f"expected {expected_payload_dirs!r}"
        )
    expected_layout = (
        "bin/{postgres,initdb,psql,pg_controldata,pg_checksums,pg_waldump,share/}, "
        "deploy/, docs/runbooks/, scripts/ops/"
    )
    if info.get("layout") != expected_layout:
        fail(
            f"{build_info_path.name}: layout is {info.get('layout')!r}, "
            f"expected {expected_layout!r}"
        )
    target = info.get("target")
    rustc = info.get("rustc")
    if not isinstance(target, str) or not target.strip():
        fail(f"{build_info_path.name}: target is missing")
    if not isinstance(rustc, str) or not rustc.strip():
        fail(f"{build_info_path.name}: rustc is missing")
    build_rows.append(
        {
            "tarball": tarball_name,
            "platform": platform,
            "target": target,
            "rustc": rustc,
            "dirty": "true" if info.get("dirty") else "false",
            "sha256": tarball_hash,
        }
    )

# Validate the source SBOM (same core checks as generate_sbom.sh, plus lock
# coverage when --lockfile is supplied).
try:
    sbom_doc = json.loads(sbom_dest.read_text(encoding="utf-8"))
except json.JSONDecodeError as exc:
    fail(f"{sbom_dest.name} is not valid JSON: {exc}")
if not isinstance(sbom_doc, dict):
    fail(f"{sbom_dest.name} must contain a JSON object")
if sbom_doc.get("bomFormat") != "CycloneDX":
    fail(f"{sbom_dest.name}: unexpected bomFormat {sbom_doc.get('bomFormat')!r}")
if sbom_doc.get("specVersion") != "1.5":
    fail(f"{sbom_dest.name}: unexpected specVersion {sbom_doc.get('specVersion')!r} (expected '1.5')")
metadata = sbom_doc.get("metadata")
if not isinstance(metadata, dict):
    fail(f"{sbom_dest.name}: metadata is missing or not an object")
root_component = metadata.get("component")
if not isinstance(root_component, dict) or root_component.get("name") != "main_main":
    fail(f"{sbom_dest.name}: metadata.component.name must be 'main_main'")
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
    and tool.get("name") == "cargo-cyclonedx"
    and str(tool.get("version")) == generator_version
    for tool in tools
):
    fail(
        f"{sbom_dest.name}: metadata.tools does not record "
        f"cargo-cyclonedx {generator_version}"
    )
components = sbom_doc.get("components")
if not isinstance(components, list) or not components:
    fail(f"{sbom_dest.name}: components is missing or empty")
pairs = []
for index, component in enumerate(components):
    if not isinstance(component, dict):
        fail(f"{sbom_dest.name}: component #{index} is not an object")
    name = component.get("name")
    comp_version = component.get("version")
    if not isinstance(name, str) or not name.strip():
        fail(f"{sbom_dest.name}: component #{index} has no name")
    if not isinstance(comp_version, str) or not comp_version.strip():
        fail(f"{sbom_dest.name}: component {name!r} has no version")
    pairs.append((name, comp_version))
pair_set = set(pairs)

lock_hash = ""
lock_packages = 0
if lockfile is not None:
    lock_text = lockfile.read_text(encoding="utf-8")
    lock = set()
    for block in lock_text.split("[[package]]")[1:]:
        name_match = re.search(r'^name = "([^"]+)"', block, re.MULTILINE)
        version_match = re.search(r'^version = "([^"]+)"', block, re.MULTILINE)
        if name_match and version_match:
            lock.add((name_match.group(1), version_match.group(1)))
    if not lock:
        fail(f"no packages parsed from {lockfile}")
    not_in_lock = sorted(pair_set - lock)
    if not_in_lock:
        sample = ", ".join(f"{name} {ver}" for name, ver in not_in_lock[:5])
        fail(
            f"{sbom_dest.name}: {len(not_in_lock)} component(s) are not in "
            f"{lockfile.name} (e.g. {sample})"
        )
    lock_hash = sha256_file(lockfile)
    lock_packages = len(lock)

sbom_hash = sha256_file(sbom_dest)
sbom_size = sbom_dest.stat().st_size
spec_version = sbom_doc["specVersion"]

checksum_entries = [(row["sha256"], row["tarball"]) for row in build_rows]
checksum_entries.append((sbom_hash, sbom_dest.name))
checksum_entries.sort(key=lambda item: item[1])
sha256sums_text = "".join(f"{digest}  {name}\n" for digest, name in checksum_entries)

manifest_lines = [
    f"pgrust {version} ({tag})",
    f"commit: {commit}",
]
if lockfile is not None:
    manifest_lines.append(f"cargo.lock: {lockfile.name}  sha256={lock_hash}  packages={lock_packages}")
manifest_lines.append(
    f"source sbom: {sbom_dest.name}  sha256={sbom_hash}  size={sbom_size}  "
    f"format=CycloneDX {spec_version}  generator=cargo-cyclonedx {generator_version}  "
    f"components={len(components)}  unique_components={len(pair_set)}"
)
manifest_lines.append("")
for row in sorted(build_rows, key=lambda item: item["tarball"]):
    manifest_lines.append(
        f"{row['tarball']}  platform={row['platform']}  "
        f"target={row['target']}  rustc={row['rustc']}  dirty={row['dirty']}"
    )
manifest_lines.extend(
    [
        "",
        "Checksums: see SHA256SUMS and each <tarball>.sha256.",
        "Source SBOM is attached as pgrust-<version>-source.cdx.json and listed in SHA256SUMS.",
        "Tarballs contain README.md, LICENSE, NOTICE, ACKNOWLEDGEMENTS.md,",
        "CHANGELOG.md, BUILD_INFO.json, SHA256SUMS,",
        "bin/{postgres,initdb,psql,pg_controldata,pg_checksums,pg_waldump,share/},",
        "deploy/, docs/runbooks/ and scripts/ops/ (operator payload; official",
        "PostgreSQL 18 tools are not included).",
    ]
)
manifest_text = "\n".join(manifest_lines) + "\n"


def atomic_write(path, text):
    tmp = path.with_name(f".{path.name}.tmp.{os.getpid()}")
    with open(tmp, "w", encoding="utf-8", newline="\n") as handle:
        handle.write(text)
    os.replace(tmp, path)


sha_path = dist_dir / "SHA256SUMS"
manifest_path = dist_dir / "MANIFEST.txt"

if mode == "verify":
    for path, expected, label in (
        (sha_path, sha256sums_text, "SHA256SUMS"),
        (manifest_path, manifest_text, "MANIFEST.txt"),
    ):
        if not path.is_file():
            fail(f"missing {label}: {path}")
        actual = path.read_text(encoding="utf-8")
        if actual != expected:
            diff = "".join(
                difflib.unified_diff(
                    expected.splitlines(keepends=True),
                    actual.splitlines(keepends=True),
                    fromfile=f"expected/{label}",
                    tofile=str(path),
                )
            )
            if diff:
                print(diff, file=sys.stderr, end="")
            fail(f"{label} does not match deterministic release asset contents")
else:
    atomic_write(sha_path, sha256sums_text)
    atomic_write(manifest_path, manifest_text)

action = "verified" if mode == "verify" else "assembled"
print(f"Release assets {action}: pgrust {version} ({tag})")
print(f"  commit: {commit}")
print(f"  platforms: {', '.join(platforms)}")
print(
    f"  source SBOM: {sbom_dest.name} sha256={sbom_hash} size={sbom_size} "
    f"components={len(components)} unique={len(pair_set)}"
)
if lockfile is not None:
    print(f"  Cargo.lock: sha256={lock_hash} packages={lock_packages}")
print(f"  SHA256SUMS: {sha_path}")
print(f"  MANIFEST: {manifest_path}")
PY
then
    exit 1
fi
