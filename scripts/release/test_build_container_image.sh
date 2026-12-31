#!/usr/bin/env bash
# test_build_container_image.sh — offline tests for the container image
# packaging/SBOM/smoke scripts (no Docker daemon, no network, no real build).
#
# Covers --check and --dry-run plans, argument validation, fixture tarball
# checksum/layout/ELF/architecture rejection, fail-closed missing tools, and
# the container SBOM/smoke --help/arg-validation paths.
#
# Usage: scripts/release/test_build_container_image.sh [--help]
# Exit status: 0 all tests passed, 1 failure, 2 usage error.

set -euo pipefail

export LC_ALL=C
export TZ=UTC

SCRIPT_NAME="$(basename "$0")"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
BUILD_SCRIPT="$ROOT/scripts/release/build_container_image.sh"
SMOKE_SCRIPT="$ROOT/scripts/release/smoke_container_image.sh"
SBOM_SCRIPT="$ROOT/scripts/release/generate_container_sbom.sh"

usage() {
    cat <<'EOF'
usage: scripts/release/test_build_container_image.sh [--help]

Run offline fixture tests for:
  * scripts/release/build_container_image.sh --check/--dry-run, argument
    validation, tarball/SHA256SUMS/BUILD_INFO/ELF validation, output-flag
    validation, unpinned base rejection, and missing docker/python3 failures
  * scripts/release/smoke_container_image.sh and
    scripts/release/generate_container_sbom.sh --help/arg validation

No Docker daemon, network, real image build, or repository writes. Temporary
fixtures live under a mktemp directory removed on exit.
EOF
}

case "${1:-}" in
    -h|--help)
        usage
        exit 0
        ;;
    '')
        ;;
    *)
        printf '%s: error: unknown argument %s (try --help)\n' "$SCRIPT_NAME" "$1" >&2
        exit 2
        ;;
esac

[ -f "$BUILD_SCRIPT" ] || { echo "$SCRIPT_NAME: missing $BUILD_SCRIPT" >&2; exit 1; }
[ -f "$SMOKE_SCRIPT" ] || { echo "$SCRIPT_NAME: missing $SMOKE_SCRIPT" >&2; exit 1; }
[ -f "$SBOM_SCRIPT" ] || { echo "$SCRIPT_NAME: missing $SBOM_SCRIPT" >&2; exit 1; }

BASH_BIN="$(command -v bash)"
PYTHON_BIN="$(command -v python3)"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/pgrust-container-test.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT
trap 'exit 1' HUP INT TERM

# Minimal PATH for the target scripts: no dependency on host docker for
# check/dry-run; a fake docker stub fails loudly if accidentally invoked.
TESTBIN="$TMP/bin"
mkdir -p "$TESTBIN"
for tool in basename dirname mkdir mktemp rm python3; do
    tool_path="$(command -v "$tool")"
    ln -s "$tool_path" "$TESTBIN/$tool"
done
cat > "$TESTBIN/docker" <<'STUB'
#!/bin/sh
echo "fake-docker: unexpected Docker invocation in offline test" >&2
exit 99
STUB
chmod +x "$TESTBIN/docker"

NODOCKER_BIN="$TMP/bin-nodocker"
mkdir -p "$NODOCKER_BIN"
for tool in basename dirname mkdir mktemp rm python3; do
    ln -s "$(command -v "$tool")" "$NODOCKER_BIN/$tool"
done
NOPYTHON_BIN="$TMP/bin-nopython"
mkdir -p "$NOPYTHON_BIN"
for tool in basename dirname mkdir mktemp rm; do
    ln -s "$(command -v "$tool")" "$NOPYTHON_BIN/$tool"
done
ln -s "$TESTBIN/docker" "$NOPYTHON_BIN/docker"

VERSION="0.4-beta"
COMMIT="f1f6ea6c2e23d1c32b43e26bc33e9bb0c806820b"

make_fixture() {
    # make_fixture OUT_DIR PLATFORM MACHINE [extra python args...]
    python3 - "$PYTHON_BIN" "$VERSION" "$COMMIT" "$@" <<'PY'
import hashlib
import json
import os
import struct
import sys
import tarfile

python_bin, version, commit = sys.argv[1:4]
out_dir = sys.argv[4]
platform = sys.argv[5]
machine = int(sys.argv[6])
options = set(sys.argv[7:])

dirty = "dirty" in options
profile = "release" if "profile-release" in options else "dist"
features = "main_main/fast" if "features-fast" in options else "main_main/full"
missing_build_info = "missing-build-info" in options
missing_binary = "missing-binary" in options
bad_machine = "bad-machine" in options
if bad_machine:
    machine = 62 if machine == 183 else 183

if platform == "linux-aarch64":
    target = "aarch64-unknown-linux-gnu"
else:
    target = "x86_64-unknown-linux-gnu"

name = f"pgrust-{version}-{platform}"
root = os.path.join(out_dir, name)
os.makedirs(os.path.join(root, "bin", "share", "timezone"), exist_ok=True)
os.makedirs(os.path.join(root, "bin", "share", "extension"), exist_ok=True)
docs = {
    "README.md": "# pgrust fixture\n",
    "LICENSE": "GNU AFFERO GENERAL PUBLIC LICENSE fixture\n",
    "NOTICE": "pgrust notice fixture\n",
    "ACKNOWLEDGEMENTS.md": "acknowledgements fixture\n",
    "CHANGELOG.md": "changelog fixture\n",
}
for doc, content in docs.items():
    with open(os.path.join(root, doc), "w", encoding="utf-8") as handle:
        handle.write(content)
binaries = [
    "postgres",
    "initdb",
    "psql",
    "pg_controldata",
    "pg_checksums",
    "pg_waldump",
]
for binary in binaries:
    if missing_binary and binary == "psql":
        continue
    path = os.path.join(root, "bin", binary)
    header = b"\x7fELF\x02\x01\x01" + b"\x00" * 9 + struct.pack("<HH", 2, machine)
    payload = header + (f"fixture-{binary}\n".encode() * 4)
    with open(path, "wb") as handle:
        handle.write(payload)
    os.chmod(path, 0o755)
with open(os.path.join(root, "bin", "share", "postgres.bki"), "w", encoding="utf-8") as handle:
    handle.write("# pgrust fixture postgres.bki\n")
with open(os.path.join(root, "bin", "share", "timezone", "UTC"), "w", encoding="utf-8") as handle:
    handle.write("UTC fixture\n")
with open(os.path.join(root, "bin", "share", "extension", "fixture.control"), "w", encoding="utf-8") as handle:
    handle.write("comment = 'fixture'\n")
payload_files = {
    "scripts/ops/single_node_preflight.sh": "#!/usr/bin/env bash\nexit 0\n",
    "deploy/systemd/pgrust.service": "[Unit]\nDescription=fixture\n",
    "docs/runbooks/operations.md": "# fixture runbook\n",
}
for rel, content in payload_files.items():
    path = os.path.join(root, *rel.split("/"))
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8") as handle:
        handle.write(content)
    if rel.endswith(".sh"):
        os.chmod(path, 0o755)

info = {
    "schema_version": 1,
    "name": "pgrust",
    "version": version,
    "tag": f"v{version}",
    "commit": commit,
    "target": target,
    "platform": platform,
    "profile": profile,
    "features": features,
    "dirty": dirty,
    "source_date_epoch": 1798000000,
    "source_date_utc": "2026-12-23T04:26:40Z",
    "rustc": "rustc 1.96.0 (fixture)",
    "cargo": "cargo 1.96.0 (fixture)",
    "binaries": binaries,
    "payload_dirs": ["deploy", "docs/runbooks", "scripts/ops"],
    "layout": "bin/{postgres,initdb,psql,pg_controldata,pg_checksums,pg_waldump,share/}, deploy/, docs/runbooks/, scripts/ops/",
}
if not missing_build_info:
    with open(os.path.join(root, "BUILD_INFO.json"), "w", encoding="utf-8") as handle:
        json.dump(info, handle, indent=2)
        handle.write("\n")


def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as handle:
        for chunk in iter(lambda: handle.read(65536), b""):
            h.update(chunk)
    return h.hexdigest()


sum_lines = []
for dirpath, dirnames, filenames in os.walk(root):
    dirnames.sort()
    filenames.sort()
    for filename in filenames:
        full = os.path.join(dirpath, filename)
        rel = os.path.relpath(full, root)
        if rel == "SHA256SUMS":
            continue
        sum_lines.append(f"{sha256_file(full)}  {rel}")
with open(os.path.join(root, "SHA256SUMS"), "w", encoding="utf-8") as handle:
    handle.write("\n".join(sorted(sum_lines, key=lambda line: line.split("  ", 1)[1])) + "\n")

os.makedirs(out_dir, exist_ok=True)
tarball = os.path.join(out_dir, name + ".tar.gz")
with tarfile.open(tarball, "w:gz") as tf:
    tf.add(root, arcname=name)
with open(tarball + ".sha256", "w", encoding="utf-8") as handle:
    handle.write(f"{sha256_file(tarball)}  {name}.tar.gz\n")
PY
}

ARM_DIR="$TMP/fixtures/arm"
X86_DIR="$TMP/fixtures/x86"
make_fixture "$ARM_DIR" linux-aarch64 183
make_fixture "$X86_DIR" linux-x86_64 62
ARM_TAR="$ARM_DIR/pgrust-${VERSION}-linux-aarch64.tar.gz"
X86_TAR="$X86_DIR/pgrust-${VERSION}-linux-x86_64.tar.gz"

passed=0
run_target() {
    env PATH="$1" "$BASH_BIN" "$2" "${@:3}"
}

expect_ok() {
    label="$1"
    path="$2"
    shift 2
    if ! run_target "$path" "$BUILD_SCRIPT" "$@" >"$TMP/out.log" 2>"$TMP/err.log"; then
        echo "$SCRIPT_NAME: FAIL: $label (exit nonzero)" >&2
        cat "$TMP/out.log" "$TMP/err.log" >&2
        exit 1
    fi
    passed=$((passed + 1))
}

expect_fail() {
    label="$1"
    path="$2"
    match="$3"
    shift 3
    if run_target "$path" "$BUILD_SCRIPT" "$@" >"$TMP/out.log" 2>"$TMP/err.log"; then
        echo "$SCRIPT_NAME: FAIL: $label unexpectedly succeeded" >&2
        cat "$TMP/out.log" >&2
        exit 1
    fi
    if ! grep -Eq -- "$match" "$TMP/out.log" "$TMP/err.log"; then
        echo "$SCRIPT_NAME: FAIL: $label missing diagnostic /$match/" >&2
        cat "$TMP/out.log" "$TMP/err.log" >&2
        exit 1
    fi
    passed=$((passed + 1))
}

# 1. --help.
if ! "$BASH_BIN" "$BUILD_SCRIPT" --help >"$TMP/help.log" 2>&1; then
    echo "$SCRIPT_NAME: FAIL: build_container_image.sh --help failed" >&2
    exit 1
fi
grep -q '^usage:' "$TMP/help.log"
passed=$((passed + 1))

# 2. Valid --check plans (arm64 + x86_64 aliases), no Docker invocation.
expect_ok "check arm64" "$TESTBIN" --check --tarball "$ARM_TAR" --arch arm64
grep -q 'check: OK' "$TMP/out.log"
grep -q 'version: 0.4-beta' "$TMP/out.log"
grep -q "commit: $COMMIT" "$TMP/out.log"
grep -q 'arch/platform: arm64 (linux/arm64)' "$TMP/out.log"
grep -q 'runtime base: postgres@sha256:5bf055c7e002b432aea71501b03b09c53097f68e4456a87529efb48637fae579' "$TMP/out.log"
grep -q 'local only; no registry push' "$TMP/out.log"
passed=$((passed + 1))

expect_ok "check x86_64 alias amd64" "$TESTBIN" --check --tarball "$X86_TAR" --arch amd64
grep -q 'arch/platform: amd64 (linux/amd64)' "$TMP/out.log"
grep -q 'image tag: pgrust-local:0.4-beta-amd64' "$TMP/out.log"
passed=$((passed + 1))

expect_ok "check with explicit assertions/epoch/tag" "$TESTBIN" \
    --check --tarball "$ARM_TAR" --arch aarch64 \
    --tag test/pgrust:local --version "$VERSION" --commit "${COMMIT:0:7}" \
    --source-date-epoch 1798000000
grep -q 'image tag: test/pgrust:local' "$TMP/out.log"
grep -q 'source date epoch: 1798000000 (2026-12-23T04:26:40Z)' "$TMP/out.log"
passed=$((passed + 1))

# 3. --dry-run stages context and prints the buildx plan without writes/Docker.
OUT_DIR="$TMP/not-created"
expect_ok "dry-run arm64" "$TESTBIN" --dry-run --tarball "$ARM_TAR" --arch arm64 \
    --output-oci "$OUT_DIR/image.oci.tar" --metadata-out "$OUT_DIR/meta.json"
grep -q 'planned command:' "$TMP/out.log"
grep -q 'dry-run: OK' "$TMP/out.log"
grep -q -- '--platform linux/arm64' "$TMP/out.log"
grep -q -- 'rewrite-timestamp=true' "$TMP/out.log"
grep -q -- '--build-arg POSTGRES_BASE=postgres@sha256:5bf055c7e002b432aea71501b03b09c53097f68e4456a87529efb48637fae579' "$TMP/out.log"
grep -q -- '--build-arg PGRUST_VERSION=0.4-beta' "$TMP/out.log"
grep -q -- '--build-arg PGRUST_COMMIT='"$COMMIT" "$TMP/out.log"
grep -q -- '--build-arg SOURCE_DATE_EPOCH=1798000000' "$TMP/out.log"
if grep -q -- '--push' "$TMP/out.log"; then
    echo "$SCRIPT_NAME: FAIL: dry-run plan mentions --push" >&2
    exit 1
fi
if [ -e "$OUT_DIR" ]; then
    echo "$SCRIPT_NAME: FAIL: dry-run created output directory" >&2
    exit 1
fi
passed=$((passed + 1))

expect_ok "dry-run x86_64 alias" "$TESTBIN" --dry-run --tarball "$X86_TAR" --arch x86_64
grep -q -- '--platform linux/amd64' "$TMP/out.log"
grep -q -- '--build-arg PGRUST_ARCH=amd64' "$TMP/out.log"
grep -q -- 'image tag: pgrust-local:0.4-beta-amd64' "$TMP/out.log"
passed=$((passed + 1))

# 4. Argument/input validation fail-closed cases.
expect_fail "missing tarball arg" "$TESTBIN" '--tarball is required'
expect_fail "missing arch arg" "$TESTBIN" '--arch is required' --tarball "$ARM_TAR"
expect_fail "unknown option" "$TESTBIN" 'unknown option' --tarball "$ARM_TAR" --arch arm64 --bogus
expect_fail "push rejected" "$TESTBIN" 'push is not supported' --tarball "$ARM_TAR" --arch arm64 --push
expect_fail "bad arch" "$TESTBIN" '--arch must be' --tarball "$ARM_TAR" --arch riscv64
expect_fail "unpinned base" "$TESTBIN" 'digest-pinned' --check --tarball "$ARM_TAR" --arch arm64 --base-image postgres:18
expect_fail "malformed base digest" "$TESTBIN" 'digest-pinned' --check --tarball "$ARM_TAR" --arch arm64 --base-image postgres@sha256:deadbeef
expect_fail "missing tarball file" "$TESTBIN" 'tarball not found' --check --tarball "$TMP/nope.tar.gz" --arch arm64
expect_fail "arch/platform mismatch" "$TESTBIN" 'platform mismatch' --check --tarball "$ARM_TAR" --arch x86_64
expect_fail "version mismatch" "$TESTBIN" 'version mismatch' --check --tarball "$ARM_TAR" --arch arm64 --version 9.9.9
expect_fail "commit mismatch" "$TESTBIN" 'commit mismatch' --check --tarball "$ARM_TAR" --arch arm64 --commit deadbeef
expect_fail "bad epoch" "$TESTBIN" 'non-negative integer' --check --tarball "$ARM_TAR" --arch arm64 --source-date-epoch abc
expect_fail "check+dry-run conflict" "$TESTBIN" 'cannot be combined' --check --dry-run --tarball "$ARM_TAR" --arch arm64

# Missing sidecar / tampered tarball / renamed tarball.
cp "$ARM_TAR" "$TMP/no-sidecar.tar.gz"
expect_fail "missing sidecar" "$TESTBIN" 'missing checksum sidecar' --check --tarball "$TMP/no-sidecar.tar.gz" --arch arm64
mkdir -p "$TMP/tampered"
cp "$ARM_TAR" "$TMP/tampered/$(basename "$ARM_TAR")"
cp "$ARM_TAR.sha256" "$TMP/tampered/$(basename "$ARM_TAR").sha256"
printf 'x' >> "$TMP/tampered/$(basename "$ARM_TAR")"
expect_fail "tampered tarball" "$TESTBIN" 'sha256 mismatch' --check --tarball "$TMP/tampered/$(basename "$ARM_TAR")" --arch arm64
cp "$ARM_TAR" "$TMP/renamed.tar.gz"
cp "$ARM_TAR.sha256" "$TMP/renamed.tar.gz.sha256"
expect_fail "noncanonical filename" "$TESTBIN" 'filename' --check --tarball "$TMP/renamed.tar.gz" --arch arm64

# BUILD_INFO/profile/ELF/layout fixture failures.
DIRTY_DIR="$TMP/fixtures/dirty"
make_fixture "$DIRTY_DIR" linux-aarch64 183 dirty
DIRTY_TAR="$DIRTY_DIR/pgrust-${VERSION}-linux-aarch64.tar.gz"
expect_fail "dirty build info rejected" "$TESTBIN" 'dirty=true' --check --tarball "$DIRTY_TAR" --arch arm64
expect_ok "dirty build info allowed with flag" "$TESTBIN" --check --allow-dirty --tarball "$DIRTY_TAR" --arch arm64

PROFILE_DIR="$TMP/fixtures/profile"
make_fixture "$PROFILE_DIR" linux-aarch64 183 profile-release
expect_fail "non-dist profile rejected" "$TESTBIN" 'expected dist profile' --check \
    --tarball "$PROFILE_DIR/pgrust-${VERSION}-linux-aarch64.tar.gz" --arch arm64

FEATURES_DIR="$TMP/fixtures/features"
make_fixture "$FEATURES_DIR" linux-aarch64 183 features-fast
expect_fail "non-full features rejected" "$TESTBIN" 'features=main_main/full' --check \
    --tarball "$FEATURES_DIR/pgrust-${VERSION}-linux-aarch64.tar.gz" --arch arm64

BADELF_DIR="$TMP/fixtures/badelf"
make_fixture "$BADELF_DIR" linux-aarch64 183 bad-machine
expect_fail "wrong ELF architecture" "$TESTBIN" 'ELF machine' --check \
    --tarball "$BADELF_DIR/pgrust-${VERSION}-linux-aarch64.tar.gz" --arch arm64

MISSINGBIN_DIR="$TMP/fixtures/missingbin"
make_fixture "$MISSINGBIN_DIR" linux-aarch64 183 missing-binary
expect_fail "missing binary" "$TESTBIN" 'missing|not list' --check \
    --tarball "$MISSINGBIN_DIR/pgrust-${VERSION}-linux-aarch64.tar.gz" --arch arm64

MISSINGINFO_DIR="$TMP/fixtures/missinginfo"
make_fixture "$MISSINGINFO_DIR" linux-aarch64 183 missing-build-info
expect_fail "missing BUILD_INFO" "$TESTBIN" 'BUILD_INFO.json' --check \
    --tarball "$MISSINGINFO_DIR/pgrust-${VERSION}-linux-aarch64.tar.gz" --arch arm64

# 5. Missing tools fail closed.
expect_fail "missing docker" "$NODOCKER_BIN" "required tool 'docker' not found" --check --tarball "$ARM_TAR" --arch arm64
expect_fail "missing python3" "$NOPYTHON_BIN" "required tool 'python3' not found" --check --tarball "$ARM_TAR" --arch arm64

# 6. Companion scripts: help + arg validation (no Docker needed).
for tool_script in "$SMOKE_SCRIPT" "$SBOM_SCRIPT"; do
    if ! "$BASH_BIN" "$tool_script" --help >"$TMP/tool-help.log" 2>&1; then
        echo "$SCRIPT_NAME: FAIL: $(basename "$tool_script") --help failed" >&2
        exit 1
    fi
    grep -q '^usage:' "$TMP/tool-help.log"
    passed=$((passed + 1))
    if "$BASH_BIN" "$tool_script" --bogus >"$TMP/tool-bad.log" 2>&1; then
        echo "$SCRIPT_NAME: FAIL: $(basename "$tool_script") accepted --bogus" >&2
        exit 1
    fi
    if ! grep -q 'unknown option' "$TMP/tool-bad.log"; then
        echo "$SCRIPT_NAME: FAIL: $(basename "$tool_script") missing unknown-option diagnostic" >&2
        cat "$TMP/tool-bad.log" >&2
        exit 1
    fi
    passed=$((passed + 1))
done

printf '%s: %s offline checks passed\n' "$SCRIPT_NAME" "$passed"
printf '%s: OK\n' "$SCRIPT_NAME"
