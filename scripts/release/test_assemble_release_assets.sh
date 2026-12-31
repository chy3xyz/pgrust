#!/usr/bin/env bash
# test_assemble_release_assets.sh — self-contained local tests for
# scripts/release/assemble_release_assets.sh (no network, no builds).
#
# Usage: scripts/release/test_assemble_release_assets.sh [--help]
# Exit status: 0 all tests passed, 1 failure, 2 usage error.

set -euo pipefail

export LC_ALL=C
export TZ=UTC

SCRIPT_NAME="$(basename "$0")"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
ASSEMBLE="$ROOT/scripts/release/assemble_release_assets.sh"

usage() {
    cat <<'EOF'
usage: scripts/release/test_assemble_release_assets.sh [--help]

Run offline fixture tests for scripts/release/assemble_release_assets.sh:
deterministic assembly, --verify-only, and fail-closed rejection of missing
or tampered tarballs, sidecars, BUILD_INFO.json, SBOM, MANIFEST.txt, and
SHA256SUMS. Creates and removes a temporary directory; writes no repo files.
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

if [ ! -x "$ASSEMBLE" ] && [ ! -f "$ASSEMBLE" ]; then
    echo "test_assemble_release_assets: error: missing $ASSEMBLE" >&2
    exit 1
fi

sha256_file() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" | awk '{print $1}'
    elif command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "$1" | awk '{print $1}'
    else
        echo "test_assemble_release_assets: error: need sha256sum or shasum" >&2
        exit 1
    fi
}

TMP="$(mktemp -d "${TMPDIR:-/tmp}/pgrust-release-assets-test.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT
trap 'exit 1' HUP INT TERM

VERSION="0.4-beta"
TAG="v0.4-beta"
COMMIT="0123456789abcdef0123456789abcdef01234567"
DIST="$TMP/dist/release"
SBOM_DIR="$TMP/dist/sbom"
LOCK="$TMP/Cargo.lock"
mkdir -p "$DIST" "$SBOM_DIR"

cat > "$LOCK" <<'EOF'
version = 4

[[package]]
name = "serde"
version = "1.0.0"

[[package]]
name = "main_main"
version = "0.1.0"
EOF

for platform in linux-x86_64 linux-aarch64 macos-arm64; do
    tarball="pgrust-${VERSION}-${platform}.tar.gz"
    printf 'fixture tarball %s\n' "$platform" > "$DIST/$tarball"
    hash="$(sha256_file "$DIST/$tarball")"
    printf '%s  %s\n' "$hash" "$tarball" > "$DIST/$tarball.sha256"
    case "$platform" in
        linux-x86_64) target="x86_64-unknown-linux-gnu" ;;
        linux-aarch64) target="aarch64-unknown-linux-gnu" ;;
        macos-arm64) target="aarch64-apple-darwin" ;;
        *) echo "unexpected platform $platform" >&2; exit 1 ;;
    esac
    cat > "$DIST/pgrust-${VERSION}-${platform}.BUILD_INFO.json" <<EOF
{
  "schema_version": 1,
  "name": "pgrust",
  "version": "$VERSION",
  "tag": "$TAG",
  "commit": "$COMMIT",
  "target": "$target",
  "platform": "$platform",
  "profile": "dist",
  "features": "main_main/full",
  "dirty": false,
  "source_date_epoch": 1797937850,
  "source_date_utc": "2026-12-22T00:00:00Z",
  "rustc": "rustc 1.96.0 (fixture)",
  "cargo": "cargo 1.96.0 (fixture)",
  "binaries": ["postgres", "initdb", "psql", "pg_controldata", "pg_checksums", "pg_waldump"],
  "payload_dirs": ["deploy", "docs/runbooks", "scripts/ops"],
  "layout": "bin/{postgres,initdb,psql,pg_controldata,pg_checksums,pg_waldump,share/}, deploy/, docs/runbooks/, scripts/ops/"
}
EOF
done

cat > "$SBOM_DIR/pgrust-${VERSION}-source.cdx.json" <<'EOF'
{
  "bomFormat": "CycloneDX",
  "specVersion": "1.5",
  "metadata": {
    "timestamp": "2026-12-22T00:00:00.000000000Z",
    "tools": [{"vendor": "CycloneDX", "name": "cargo-cyclonedx", "version": "0.5.10"}],
    "component": {"type": "application", "name": "main_main", "version": "0.1.0"}
  },
  "components": [
    {"type": "library", "name": "serde", "version": "1.0.0"}
  ]
}
EOF

run_assemble() {
    "$ASSEMBLE" \
        --version "$VERSION" \
        --tag "$TAG" \
        --commit "$COMMIT" \
        --dist-dir "$DIST" \
        --sbom "$SBOM_DIR/pgrust-${VERSION}-source.cdx.json" \
        --lockfile "$LOCK" \
        --platform linux-x86_64 \
        --platform linux-aarch64 \
        --platform macos-arm64
}

run_verify() {
    "$ASSEMBLE" \
        --verify-only \
        --version "$VERSION" \
        --tag "$TAG" \
        --commit "$COMMIT" \
        --dist-dir "$DIST" \
        --sbom "$DIST/pgrust-${VERSION}-source.cdx.json" \
        --lockfile "$LOCK" \
        --platform linux-x86_64 \
        --platform linux-aarch64 \
        --platform macos-arm64
}

expect_fail() {
    label="$1"
    shift
    if "$@" >"$TMP/out.log" 2>"$TMP/err.log"; then
        echo "test_assemble_release_assets: FAIL: $label unexpectedly succeeded" >&2
        exit 1
    fi
    if ! grep -Eq "error:|required|unknown option|Try '" "$TMP/err.log"; then
        echo "test_assemble_release_assets: FAIL: $label failed without diagnostic" >&2
        cat "$TMP/err.log" >&2
        exit 1
    fi
}

# 1. Deterministic assembly.
run_assemble > "$TMP/assemble.out"
test -f "$DIST/pgrust-${VERSION}-source.cdx.json"
test -f "$DIST/SHA256SUMS"
test -f "$DIST/MANIFEST.txt"
sbom_hash="$(sha256_file "$DIST/pgrust-${VERSION}-source.cdx.json")"
lock_hash="$(sha256_file "$LOCK")"
grep -q "  pgrust-${VERSION}-source.cdx.json\$" "$DIST/SHA256SUMS"
grep -q "$sbom_hash  pgrust-${VERSION}-source.cdx.json" "$DIST/SHA256SUMS"
grep -q "source sbom: pgrust-${VERSION}-source.cdx.json  sha256=$sbom_hash" "$DIST/MANIFEST.txt"
grep -q "cargo.lock: Cargo.lock  sha256=$lock_hash" "$DIST/MANIFEST.txt"
grep -q "pgrust-${VERSION}-linux-x86_64.tar.gz  platform=linux-x86_64" "$DIST/MANIFEST.txt"
grep -q "bin/{postgres,initdb,psql,pg_controldata,pg_checksums,pg_waldump,share/}," "$DIST/MANIFEST.txt"
grep -q "deploy/, docs/runbooks/ and scripts/ops/ (operator payload; official" "$DIST/MANIFEST.txt"
cp "$DIST/SHA256SUMS" "$TMP/SHA256SUMS.first"
cp "$DIST/MANIFEST.txt" "$TMP/MANIFEST.first"

# 2. Re-running assembly is byte-identical and verify-only passes.
run_assemble > /dev/null
cmp "$DIST/SHA256SUMS" "$TMP/SHA256SUMS.first"
cmp "$DIST/MANIFEST.txt" "$TMP/MANIFEST.first"
run_verify > "$TMP/verify.out"
grep -q "Release assets verified" "$TMP/verify.out"

# 3. Tampered tarball / sidecar / build info / SBOM / manifest fail closed.
cp "$DIST/pgrust-${VERSION}-linux-x86_64.tar.gz" "$TMP/tarball.bak"
printf 'tampered\n' >> "$DIST/pgrust-${VERSION}-linux-x86_64.tar.gz"
expect_fail "tampered tarball" run_assemble
cp "$TMP/tarball.bak" "$DIST/pgrust-${VERSION}-linux-x86_64.tar.gz"

cp "$DIST/pgrust-${VERSION}-linux-x86_64.tar.gz.sha256" "$TMP/sidecar.bak"
printf '0000000000000000000000000000000000000000000000000000000000000000  pgrust-%s-linux-x86_64.tar.gz\n' "$VERSION" \
    > "$DIST/pgrust-${VERSION}-linux-x86_64.tar.gz.sha256"
expect_fail "tampered sidecar" run_assemble
cp "$TMP/sidecar.bak" "$DIST/pgrust-${VERSION}-linux-x86_64.tar.gz.sha256"

cp "$DIST/pgrust-${VERSION}-macos-arm64.BUILD_INFO.json" "$TMP/buildinfo.bak"
sed 's/"dirty": false/"dirty": true/' "$TMP/buildinfo.bak" \
    > "$DIST/pgrust-${VERSION}-macos-arm64.BUILD_INFO.json"
expect_fail "dirty build info" run_assemble
sed 's/, "pg_controldata"//' "$TMP/buildinfo.bak" \
    > "$DIST/pgrust-${VERSION}-macos-arm64.BUILD_INFO.json"
expect_fail "build info missing pg_controldata" run_assemble
sed 's/,pg_controldata//' "$TMP/buildinfo.bak" \
    > "$DIST/pgrust-${VERSION}-macos-arm64.BUILD_INFO.json"
expect_fail "build info layout missing pg_controldata" run_assemble
sed 's/, "pg_checksums"//' "$TMP/buildinfo.bak" \
    > "$DIST/pgrust-${VERSION}-macos-arm64.BUILD_INFO.json"
expect_fail "build info missing pg_checksums" run_assemble
sed 's/,pg_checksums//' "$TMP/buildinfo.bak" \
    > "$DIST/pgrust-${VERSION}-macos-arm64.BUILD_INFO.json"
expect_fail "build info layout missing pg_checksums" run_assemble
sed 's/, "pg_waldump"//' "$TMP/buildinfo.bak" \
    > "$DIST/pgrust-${VERSION}-macos-arm64.BUILD_INFO.json"
expect_fail "build info missing pg_waldump" run_assemble
sed 's/,pg_waldump//' "$TMP/buildinfo.bak" \
    > "$DIST/pgrust-${VERSION}-macos-arm64.BUILD_INFO.json"
expect_fail "build info layout missing pg_waldump" run_assemble
sed 's/, scripts\/ops//' "$TMP/buildinfo.bak" \
    > "$DIST/pgrust-${VERSION}-macos-arm64.BUILD_INFO.json"
expect_fail "build info payload_dirs missing scripts/ops" run_assemble
sed 's/, scripts\/ops\///' "$TMP/buildinfo.bak" \
    > "$DIST/pgrust-${VERSION}-macos-arm64.BUILD_INFO.json"
expect_fail "build info layout missing scripts/ops" run_assemble
cp "$TMP/buildinfo.bak" "$DIST/pgrust-${VERSION}-macos-arm64.BUILD_INFO.json"

cp "$SBOM_DIR/pgrust-${VERSION}-source.cdx.json" "$TMP/sbom.bak"
sed 's/"version": "1.0.0"/"version": "9.9.9"/' "$TMP/sbom.bak" \
    > "$SBOM_DIR/pgrust-${VERSION}-source.cdx.json"
expect_fail "SBOM component not in Cargo.lock" run_assemble
cp "$TMP/sbom.bak" "$SBOM_DIR/pgrust-${VERSION}-source.cdx.json"

cp "$DIST/MANIFEST.txt" "$TMP/manifest.bak"
printf 'tampered\n' >> "$DIST/MANIFEST.txt"
expect_fail "tampered manifest verify-only" run_verify
cp "$TMP/manifest.bak" "$DIST/MANIFEST.txt"

# Restore deterministic outputs before missing-file checks.
run_assemble > /dev/null

mv "$DIST/pgrust-${VERSION}-linux-aarch64.tar.gz" "$TMP/linux-aarch64.bak"
expect_fail "missing platform tarball" run_assemble
mv "$TMP/linux-aarch64.bak" "$DIST/pgrust-${VERSION}-linux-aarch64.tar.gz"

mv "$SBOM_DIR/pgrust-${VERSION}-source.cdx.json" "$TMP/sbom-missing.bak"
expect_fail "missing source SBOM" run_assemble
mv "$TMP/sbom-missing.bak" "$SBOM_DIR/pgrust-${VERSION}-source.cdx.json"

# 4. Usage/help checks.
"$ASSEMBLE" --help >/dev/null
expect_fail "missing --version" "$ASSEMBLE" --commit "$COMMIT" --sbom "$DIST/pgrust-${VERSION}-source.cdx.json"
expect_fail "unknown option" "$ASSEMBLE" --bogus

echo "test_assemble_release_assets: OK"
