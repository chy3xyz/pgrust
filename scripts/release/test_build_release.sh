#!/usr/bin/env bash
# test_build_release.sh — offline fixture tests for scripts/release/build_release.sh.
#
# W260/W263/W264 coverage: packages a temporary fixture git repo whose operator
# payload is copied from this checkout's deploy/, docs/runbooks/ and
# scripts/ops/, then verifies tarball layout, BUILD_INFO.json, SHA256SUMS,
# file/directory modes, packaged preflight --help/default deploy-dir
# resolution, packaged upgrade-preflight tests with tarball bin/share
# fallback, HA unit Documentation= only referencing the packaged runbook,
# explicit repo-only SKIP behavior for packaged Python contract tests, W264
# static payload audit (check_packaged_payload.sh --skip-shell-suites), absence
# of official PostgreSQL 18 client/backup tools, byte-identical rerun, and
# fail-closed missing-payload/symlink rejection. No network, no compiled
# pgrust binaries, no host PG18 installation, and no writes to the repository.
#
# Usage: scripts/release/test_build_release.sh [--help]
# Exit status: 0 all tests passed, 1 failure, 2 usage error.

set -euo pipefail

export LC_ALL=C
export TZ=UTC

SCRIPT_NAME="$(basename "$0")"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
BUILD="$ROOT/scripts/release/build_release.sh"

usage() {
    cat <<'USAGE_EOF'
usage: scripts/release/test_build_release.sh [--help]

Run offline fixture tests for scripts/release/build_release.sh (W260 operator
payload: scripts/ops/, deploy/, docs/runbooks/). Creates and removes a
temporary git repository and temporary binaries/share tree under TMPDIR; writes
no repository files and requires no network, compiled pgrust binaries, or
official PostgreSQL 18 tools.
USAGE_EOF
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

if [ ! -f "$BUILD" ]; then
    printf '%s: error: missing %s\n' "$SCRIPT_NAME" "$BUILD" >&2
    exit 1
fi
for tool in git tar gzip sha256sum; do
    if [ "$tool" = "sha256sum" ]; then
        if ! command -v sha256sum >/dev/null 2>&1 && ! command -v shasum >/dev/null 2>&1; then
            printf '%s: error: need sha256sum or shasum\n' "$SCRIPT_NAME" >&2
            exit 1
        fi
    elif ! command -v "$tool" >/dev/null 2>&1; then
        printf '%s: error: required tool %s not found\n' "$SCRIPT_NAME" "$tool" >&2
        exit 1
    fi
done

sha256_file() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" | awk '{print $1}'
    else
        shasum -a 256 "$1" | awk '{print $1}'
    fi
}

file_mode() {
    if stat -c '%a' "$1" >/dev/null 2>&1; then
        stat -c '%a' "$1"
    else
        stat -f '%Lp' "$1"
    fi
}

PASS=0
FAIL=0
ok() {
    PASS=$((PASS + 1))
    printf 'PASS: %s\n' "$1"
}
bad() {
    FAIL=$((FAIL + 1))
    printf 'FAIL: %s\n' "$1" >&2
}

check_file() {
    if [ -f "$1" ]; then
        ok "$2"
    else
        bad "$2 (missing file: $1)"
    fi
}

check_exec() {
    if [ -x "$1" ]; then
        ok "$2"
    else
        bad "$2 (missing or not executable: $1)"
    fi
}

check_absent() {
    if [ ! -e "$1" ]; then
        ok "$2"
    else
        bad "$2 (unexpected path: $1)"
    fi
}

check_mode() {
    actual="$(file_mode "$1")"
    if [ "$actual" = "$2" ]; then
        ok "$3"
    else
        bad "$3 (mode $actual, want $2: $1)"
    fi
}

TMP="$(mktemp -d "${TMPDIR:-/tmp}/pgrust-build-release-test.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT
trap 'exit 1' HUP INT TERM

# --- fixture repository ------------------------------------------------------
# build_release.sh derives ROOT from its own path, so copy it into a temporary
# repository whose payload dirs contain the real checkout files. This exercises
# recursive packaging and required-file checks without touching the checkout.
FIXTURE="$TMP/repo"
mkdir -p "$FIXTURE/scripts/release"
cp "$BUILD" "$FIXTURE/scripts/release/build_release.sh"
chmod 0755 "$FIXTURE/scripts/release/build_release.sh"
for doc in README.md LICENSE NOTICE ACKNOWLEDGEMENTS.md CHANGELOG.md; do
    [ -f "$ROOT/$doc" ] || {
        printf '%s: error: missing repository doc %s\n' "$SCRIPT_NAME" "$doc" >&2
        exit 1
    }
    cp "$ROOT/$doc" "$FIXTURE/$doc"
done
for rel in deploy docs/runbooks scripts/ops; do
    [ -d "$ROOT/$rel" ] || {
        printf '%s: error: missing repository directory %s\n' "$SCRIPT_NAME" "$rel" >&2
        exit 1
    }
    mkdir -p "$FIXTURE/$(dirname "$rel")"
    cp -R "$ROOT/$rel" "$FIXTURE/$rel"
done

git -C "$FIXTURE" init -q
git -C "$FIXTURE" config user.name "pgrust fixture"
git -C "$FIXTURE" config user.email "pgrust-fixture@example.invalid"
git -C "$FIXTURE" config commit.gpgsign false
git -C "$FIXTURE" config core.hooksPath /dev/null
git -C "$FIXTURE" add -A
if ! git -C "$FIXTURE" commit -q --no-verify -m "W260 fixture" >/dev/null 2>&1; then
    printf '%s: error: could not create fixture git commit\n' "$SCRIPT_NAME" >&2
    exit 1
fi
COMMIT="$(git -C "$FIXTURE" rev-parse HEAD)"

# --- synthetic binaries and share tree --------------------------------------
BIN="$TMP/bin"
mkdir -p "$BIN/share/timezone" "$BIN/share/extension"
for name in postgres initdb psql pg_controldata pg_checksums pg_waldump; do
    printf '#!/bin/sh\necho fixture-%s\n' "$name" > "$BIN/$name"
    chmod 0755 "$BIN/$name"
done
printf 'bki fixture\n' > "$BIN/share/postgres.bki"
printf 'UTC\n' > "$BIN/share/timezone/UTC"
printf '# fixture extension\n' > "$BIN/share/extension/fixture.control"

VERSION="0.4-beta"
PLATFORM="macos-arm64"
TARGET="aarch64-apple-darwin"
OUT="$TMP/out"
TAR_NAME="pgrust-${VERSION}-${PLATFORM}.tar.gz"
TARBALL="$OUT/$TAR_NAME"
INFO_OUT="$OUT/pgrust-${VERSION}-${PLATFORM}.BUILD_INFO.json"

run_build() {
    "$FIXTURE/scripts/release/build_release.sh" \
        --version "$VERSION" \
        --commit "$COMMIT" \
        --target "$TARGET" \
        --platform "$PLATFORM" \
        --bin-dir "$BIN" \
        --share-dir "$BIN/share" \
        --out-dir "$OUT" \
        --source-date-epoch 1798000000 \
        --rustc "rustc 1.96.0 (fixture)" \
        --cargo "cargo 1.96.0 (fixture)" \
        "$@"
}

# 1. Help works without fixture paths.
if "$BUILD" --help >"$TMP/help.out" 2>&1 && grep -q '^usage:' "$TMP/help.out"; then
    ok "build_release.sh --help"
else
    bad "build_release.sh --help"
    cat "$TMP/help.out" >&2
fi

# 2. Package the clean fixture tree.
if run_build >"$TMP/build.out" 2>"$TMP/build.err"; then
    ok "fixture build succeeds on clean git tree"
else
    bad "fixture build failed"
    cat "$TMP/build.out" "$TMP/build.err" >&2
    printf '%s: %d passed, %d failed\n' "$SCRIPT_NAME" "$PASS" "$FAIL"
    exit 1
fi
check_file "$TARBALL" "tarball exists"
check_file "$TARBALL.sha256" "tarball sidecar exists"
check_file "$INFO_OUT" "out-dir BUILD_INFO.json exists"
check_file "$OUT/SHA256SUMS" "out-dir aggregate SHA256SUMS exists"
if [ -f "$TARBALL" ]; then
    tar_hash="$(sha256_file "$TARBALL")"
    if [ "$(cat "$TARBALL.sha256")" = "$tar_hash  $TAR_NAME" ]; then
        ok "sidecar matches tarball SHA-256"
    else
        bad "sidecar mismatch"
    fi
    if grep -Fq "$tar_hash  $TAR_NAME" "$OUT/SHA256SUMS"; then
        ok "out-dir SHA256SUMS includes tarball"
    else
        bad "out-dir SHA256SUMS lacks tarball entry"
    fi
fi

# 3. Unpack and inspect layout/payload/permissions.
UNPACK="$TMP/unpack"
mkdir -p "$UNPACK"
if tar -xzpf "$TARBALL" -C "$UNPACK" 2>"$TMP/untar.err"; then
    ok "tarball extracts with preserved modes"
else
    bad "tarball extraction failed"
    cat "$TMP/untar.err" >&2
    printf '%s: %d passed, %d failed\n' "$SCRIPT_NAME" "$PASS" "$FAIL"
    exit 1
fi
TOP="$UNPACK/pgrust-${VERSION}-${PLATFORM}"
TOPDIR="pgrust-${VERSION}-${PLATFORM}"
TOP="$(cd "$TOP" && pwd -P)"

for doc in README.md LICENSE NOTICE ACKNOWLEDGEMENTS.md CHANGELOG.md BUILD_INFO.json SHA256SUMS; do
    check_file "$TOP/$doc" "tarball doc present: $doc"
    check_mode "$TOP/$doc" 644 "tarball doc mode 0644: $doc"
done
for bin in postgres initdb psql pg_controldata pg_checksums pg_waldump; do
    check_exec "$TOP/bin/$bin" "tarball binary executable: bin/$bin"
    check_mode "$TOP/bin/$bin" 755 "tarball binary mode 0755: bin/$bin"
done
for absent in pg_dump pg_dumpall pg_restore pg_basebackup pg_verifybackup; do
    check_absent "$TOP/bin/$absent" "official PostgreSQL tool not bundled: bin/$absent"
done

check_file "$TOP/bin/share/postgres.bki" "share tree postgres.bki"
check_file "$TOP/bin/share/timezone/UTC" "share tree timezone/UTC"
check_file "$TOP/bin/share/extension/fixture.control" "share tree extension"

check_exec "$TOP/scripts/ops/single_node_preflight.sh" "operator preflight packaged executable"
check_exec "$TOP/scripts/ops/test_single_node_preflight.sh" "operator preflight test packaged executable"
check_exec "$TOP/scripts/ops/preflight_upgrade.sh" "operator upgrade preflight packaged executable"
check_exec "$TOP/scripts/ops/hmac_sha256_file.pl" "operator Perl helper packaged executable"
check_file "$TOP/scripts/ops/fsync_fault_shim.c" "operator C shim packaged"
check_mode "$TOP/scripts/ops/single_node_preflight.sh" 755 "operator preflight mode 0755"
check_mode "$TOP/scripts/ops/test_single_node_preflight.sh" 755 "operator preflight test mode 0755"
check_mode "$TOP/scripts/ops/fsync_fault_shim.c" 644 "non-executable operator file mode 0644"
check_file "$TOP/scripts/ops/fixtures/w211-test-share/extension/w211_fixture_ext.control" "nested operator fixture packaged"
check_exec "$TOP/deploy/monitoring/healthcheck.sh" "deploy monitoring script packaged executable"
check_mode "$TOP/deploy/monitoring/healthcheck.sh" 755 "deploy executable script mode 0755"
check_file "$TOP/deploy/monitoring/dashboards/pgrust-overview.json" "nested deploy dashboard packaged"
check_mode "$TOP/deploy/monitoring/dashboards/pgrust-overview.json" 644 "nested deploy file mode 0644"
check_file "$TOP/deploy/systemd/pgrust.service" "deploy systemd unit packaged"
check_mode "$TOP/deploy/systemd/pgrust.service" 644 "deploy systemd unit mode 0644"
check_file "$TOP/deploy/backup/pgrust-backup.service" "deploy backup service packaged"
check_file "$TOP/deploy/backup/pgrust-backup.env.example" "deploy backup env example packaged"
check_file "$TOP/docs/runbooks/operations.md" "docs operations runbook packaged"
check_mode "$TOP/docs/runbooks/operations.md" 644 "docs runbook mode 0644"
check_file "$TOP/docs/runbooks/backup-restore-pitr.md" "docs backup/PITR runbook packaged"
for dir in deploy deploy/monitoring deploy/systemd deploy/backup docs/runbooks scripts/ops scripts/ops/fixtures; do
    check_mode "$TOP/$dir" 755 "payload directory mode 0755: $dir"
done
for rel in deploy docs/runbooks scripts/ops; do
    src_count="$(find "$ROOT/$rel" -type f | wc -l | tr -d '[:space:]')"
    tar_count="$(find "$TOP/$rel" -type f | wc -l | tr -d '[:space:]')"
    if [ "$src_count" = "$tar_count" ]; then
        ok "payload file count matches source: $rel ($tar_count files)"
    else
        bad "payload file count mismatch $rel: source=$src_count tarball=$tar_count"
    fi
done
if cmp -s "$ROOT/scripts/ops/single_node_preflight.sh" "$TOP/scripts/ops/single_node_preflight.sh" \
    && cmp -s "$ROOT/deploy/systemd/pgrust.service" "$TOP/deploy/systemd/pgrust.service" \
    && cmp -s "$ROOT/docs/runbooks/operations.md" "$TOP/docs/runbooks/operations.md"; then
    ok "packaged payload bytes match source checkout"
else
    bad "packaged payload bytes differ from source"
fi

# 4. SHA256SUMS coverage + verification.
if grep -Fq '  scripts/ops/single_node_preflight.sh' "$TOP/SHA256SUMS" \
    && grep -Fq '  deploy/systemd/pgrust.service' "$TOP/SHA256SUMS" \
    && grep -Fq '  docs/runbooks/operations.md' "$TOP/SHA256SUMS"; then
    ok "in-tarball SHA256SUMS lists operator payload entries"
else
    bad "in-tarball SHA256SUMS lacks operator payload entries"
fi
sum_lines="$(wc -l < "$TOP/SHA256SUMS" | tr -d '[:space:]')"
payload_files="$(find "$TOP" -type f ! -name SHA256SUMS | wc -l | tr -d '[:space:]')"
if [ "$sum_lines" = "$payload_files" ]; then
    ok "in-tarball SHA256SUMS covers every packaged file ($sum_lines entries)"
else
    bad "in-tarball SHA256SUMS line count $sum_lines != packaged files $payload_files"
fi
if (
    cd "$TOP"
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum -c SHA256SUMS
    else
        shasum -a 256 -c SHA256SUMS
    fi
) >"$TMP/sha-check.out" 2>&1; then
    ok "in-tarball SHA256SUMS verification passes"
else
    bad "in-tarball SHA256SUMS verification failed"
    tail -n 20 "$TMP/sha-check.out" >&2
fi

# 5. BUILD_INFO metadata.
if grep -Fq '"dirty": false,' "$TOP/BUILD_INFO.json" \
    && grep -Fq '"binaries": ["postgres", "initdb", "psql", "pg_controldata", "pg_checksums", "pg_waldump"]' "$TOP/BUILD_INFO.json" \
    && grep -Fq '"payload_dirs": ["deploy", "docs/runbooks", "scripts/ops"]' "$TOP/BUILD_INFO.json" \
    && grep -Fq '"layout": "bin/{postgres,initdb,psql,pg_controldata,pg_checksums,pg_waldump,share/}, deploy/, docs/runbooks/, scripts/ops/"' "$TOP/BUILD_INFO.json"; then
    ok "BUILD_INFO records clean state, binaries, payload_dirs, and new layout"
else
    bad "BUILD_INFO missing expected W260 metadata"
    sed -n '1,40p' "$TOP/BUILD_INFO.json" >&2
fi
if cmp -s "$TOP/BUILD_INFO.json" "$INFO_OUT"; then
    ok "out-dir BUILD_INFO matches in-tarball BUILD_INFO"
else
    bad "out-dir and in-tarball BUILD_INFO differ"
fi

# 6. Packaged operator preflight works from the tarball root and resolves the
#    tarball's deploy/ directory by default (no host PG18 or pgrust install).
if "$TOP/scripts/ops/single_node_preflight.sh" --help >"$TMP/preflight-help.out" 2>&1 \
    && grep -q 'Usage: single_node_preflight.sh' "$TMP/preflight-help.out"; then
    ok "packaged single_node_preflight.sh --help works"
else
    bad "packaged single_node_preflight.sh --help failed"
    cat "$TMP/preflight-help.out" >&2
fi
preflight_rc=0
"$TOP/scripts/ops/single_node_preflight.sh" --json \
    --pgrust-dir "$TMP/missing-pgrust-tree" \
    >"$TMP/preflight.json" 2>"$TMP/preflight.err" || preflight_rc=$?
if [ "$preflight_rc" -eq 1 ]; then
    ok "packaged preflight --json fails closed (exit 1) on missing pgrust tree"
else
    bad "packaged preflight --json expected exit 1, got $preflight_rc"
    cat "$TMP/preflight.err" >&2
fi
if grep -Fq '"tool": "single_node_preflight.sh"' "$TMP/preflight.json" \
    && grep -Fq "\"deploy_dir\": \"$TOP/deploy\"" "$TMP/preflight.json" \
    && grep -Fq '"id": "deploy.pgrust_unit.baseline", "status": "PASS"' "$TMP/preflight.json" \
    && grep -Fq '"id": "deploy.backup_units", "status": "PASS"' "$TMP/preflight.json"; then
    ok "packaged preflight JSON resolves tarball deploy/ and deploy checks PASS"
else
    bad "packaged preflight JSON did not resolve/pass tarball deploy checks"
    sed -n '1,30p' "$TMP/preflight.json" >&2
fi

# 6b. W263 packaged standalone assertions: HA unit Documentation= points only
#     at the packaged runbook, packaged preflight tests resolve tarball
#     <root>/bin/share without a repo, and packaged repo-only Python contract
#     tests skip explicitly instead of failing on absent source trees.
unit_docs="$(grep -c '^Documentation=' "$TOP/deploy/ha/pgrust-ha.service" || true)"
unit_doc_lines="$(grep '^Documentation=' "$TOP/deploy/ha/pgrust-ha.service" || true)"
if [ "$unit_docs" = "1" ] \
    && [ "$unit_doc_lines" = "Documentation=file:/opt/pgrust/docs/runbooks/ha-production-deployment.md" ]; then
    ok "packaged HA unit Documentation only references packaged runbook"
else
    bad "packaged HA unit Documentation references unpackaged docs"
    grep -n 'Documentation=' "$TOP/deploy/ha/pgrust-ha.service" >&2 || true
fi

if command -v python3 >/dev/null 2>&1; then
    pkg_pre_rc=0
    pkg_pre_out="$(env -u PGRUST_BIN -u CURRENT_PGRUST_BIN -u PGRUST_PGSHAREDIR \
        bash "$TOP/scripts/ops/test_preflight_upgrade.sh" 2>&1)" || pkg_pre_rc=$?
    if [ "$pkg_pre_rc" -eq 0 ] \
        && grep -q '^test_preflight_upgrade.sh: all preflight ' <<<"$pkg_pre_out" \
        && grep -q 'PASS case=share-fallback share=.*/bin/share ' <<<"$pkg_pre_out"; then
        ok "packaged test_preflight_upgrade.sh passes using tarball bin/share fallback"
    else
        bad "packaged test_preflight_upgrade.sh failed or did not resolve tarball bin/share (rc=$pkg_pre_rc)"
        printf '%s\n' "$pkg_pre_out" >&2
    fi

    mem_rc=0
    mem_out="$(python3 "$TOP/scripts/ops/test_memory_views.py" 2>&1)" || mem_rc=$?
    if [ "$mem_rc" -eq 77 ] \
        && grep -q '^memory-views contract: SKIP (repo-only source inputs absent from packaged tarball:' <<<"$mem_out"; then
        ok "packaged test_memory_views.py skips explicitly as repo-only (exit 77)"
    else
        bad "packaged test_memory_views.py expected repo-only SKIP exit 77, got rc=$mem_rc"
        printf '%s\n' "$mem_out" >&2
    fi

    dash_rc=0
    dash_out="$(python3 "$TOP/scripts/ops/test_monitoring_dashboards.py" --json 2>&1)" || dash_rc=$?
    if [ "$dash_rc" -eq 77 ] \
        && grep -Fq '"status": "SKIP"' <<<"$dash_out" \
        && grep -Fq 'repo-only native metric source absent from packaged tarball' <<<"$dash_out"; then
        ok "packaged test_monitoring_dashboards.py --json reports repo-only SKIP (exit 77)"
    else
        bad "packaged test_monitoring_dashboards.py --json expected SKIP exit 77, got rc=$dash_rc"
        printf '%s\n' "$dash_out" >&2
    fi

    if dash_self="$(python3 "$TOP/scripts/ops/test_monitoring_dashboards.py" --self-test 2>&1)" \
        && grep -Eq '^monitoring dashboards self-test: [0-9]+ passed, 0 failed$' <<<"$dash_self"; then
        ok "packaged test_monitoring_dashboards.py --self-test passes"
    else
        bad "packaged test_monitoring_dashboards.py --self-test failed"
        printf '%s\n' "${dash_self:-}" >&2
    fi

    unit_rc=0
    unit_out="$(cd "$TOP" && python3 -m unittest discover -s deploy/monitoring/tests -p 'test_*.py' -v 2>&1)" || unit_rc=$?
    if [ "$unit_rc" -eq 0 ] && grep -q '^OK (skipped=1)$' <<<"$unit_out"; then
        ok "packaged deploy/monitoring unittest suite passes with repo-only dashboard test skipped"
    else
        bad "packaged deploy/monitoring unittest suite failed or skip count changed (rc=$unit_rc)"
        printf '%s\n' "$unit_out" >&2
    fi

    audit_rc=0
    audit_out="$(bash "$ROOT/scripts/release/check_packaged_payload.sh" \
        --root "$TOP" --skip-shell-suites 2>&1)" || audit_rc=$?
    if [ "$audit_rc" -eq 0 ] \
        && grep -Eq '^check_packaged_payload\.sh: [0-9]+ passed, 0 failed$' <<<"$audit_out"; then
        ok "packaged static payload audit passes (check_packaged_payload.sh --skip-shell-suites)"
    else
        bad "packaged static payload audit failed (rc=$audit_rc)"
        printf '%s\n' "$audit_out" >&2
    fi
else
    printf 'SKIP: python3 unavailable; packaged Python standalone checks not run\n'
fi

# 7. Repeated packaging is byte-identical for identical inputs.
OUT2="$TMP/out2"
if "$FIXTURE/scripts/release/build_release.sh" \
    --version "$VERSION" --commit "$COMMIT" --target "$TARGET" --platform "$PLATFORM" \
    --bin-dir "$BIN" --share-dir "$BIN/share" --out-dir "$OUT2" \
    --source-date-epoch 1798000000 \
    --rustc "rustc 1.96.0 (fixture)" --cargo "cargo 1.96.0 (fixture)" \
    >"$TMP/build2.out" 2>"$TMP/build2.err" \
    && cmp -s "$TARBALL" "$OUT2/$TAR_NAME"; then
    ok "second packaging run is byte-identical"
else
    bad "second packaging run differs or failed"
    cat "$TMP/build2.err" >&2
fi

# 8. Fail-closed rejection for missing payload files/directories and symlinks.
NEG_OUT="$TMP/neg-out"
rm -f "$FIXTURE/deploy/systemd/pgrust.service"
neg_rc=0
run_build --allow-dirty --out-dir "$NEG_OUT" >"$TMP/neg1.out" 2>"$TMP/neg1.err" || neg_rc=$?
if [ "$neg_rc" -eq 1 ] && grep -Fq 'required repository payload file missing: deploy/systemd/pgrust.service' "$TMP/neg1.err"; then
    ok "missing required payload file fails closed"
else
    bad "missing required payload file not rejected as expected (rc=$neg_rc)"
    cat "$TMP/neg1.err" >&2
fi
git -C "$FIXTURE" checkout -- deploy/systemd/pgrust.service

ln -s /etc/hosts "$FIXTURE/deploy/evil-symlink"
neg_rc=0
run_build --allow-dirty --out-dir "$NEG_OUT" >"$TMP/neg2.out" 2>"$TMP/neg2.err" || neg_rc=$?
if [ "$neg_rc" -eq 1 ] && grep -Fq 'refusing to package symlink in repository payload directory' "$TMP/neg2.err"; then
    ok "symlink in payload directory fails closed"
else
    bad "payload symlink not rejected as expected (rc=$neg_rc)"
    cat "$TMP/neg2.err" >&2
fi
rm -f "$FIXTURE/deploy/evil-symlink"

mv "$FIXTURE/deploy" "$FIXTURE/deploy.away"
neg_rc=0
run_build --allow-dirty --out-dir "$NEG_OUT" >"$TMP/neg3.out" 2>"$TMP/neg3.err" || neg_rc=$?
if [ "$neg_rc" -eq 1 ] && grep -Fq 'required repository payload directory missing' "$TMP/neg3.err"; then
    ok "missing payload directory fails closed"
else
    bad "missing payload directory not rejected as expected (rc=$neg_rc)"
    cat "$TMP/neg3.err" >&2
fi
mv "$FIXTURE/deploy.away" "$FIXTURE/deploy"

# Guard against fixture top-level prefix assumptions (anchored path checks).
if [ -d "$TOP/$TOPDIR" ]; then
    bad "unexpected nested top-level directory in tarball"
else
    ok "tarball has single top-level directory"
fi

printf '%s: %d passed, %d failed\n' "$SCRIPT_NAME" "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
