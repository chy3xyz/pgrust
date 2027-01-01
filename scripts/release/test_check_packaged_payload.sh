#!/usr/bin/env bash
# test_check_packaged_payload.sh — offline negative/usage tests for
# scripts/release/check_packaged_payload.sh (W264). Positive static audits are
# exercised by test_build_release.sh (fixture tarball with --skip-shell-suites)
# and real extracted-tarball runs; full shell-suite execution is not run here.

set -euo pipefail

export LC_ALL=C
export TZ=UTC

SCRIPT_NAME="$(basename "$0")"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
AUDIT="$SCRIPT_DIR/check_packaged_payload.sh"

if [ ! -f "$AUDIT" ]; then
    printf '%s: error: missing %s\n' "$SCRIPT_NAME" "$AUDIT" >&2
    exit 1
fi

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

case "${1:-}" in
    '') ;;
    -h|--help)
        printf 'usage: scripts/release/test_check_packaged_payload.sh [--help]\n'
        exit 0
        ;;
    *)
        printf '%s: error: unknown argument (try --help): %s\n' "$SCRIPT_NAME" "$1" >&2
        exit 2
        ;;
esac

TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/test-check-packaged-payload.XXXXXX")"
trap 'rm -rf "$TMP_ROOT"' EXIT INT TERM

out=""
rc=0
out="$(bash "$AUDIT" --help 2>&1)" || rc=$?
if [ "$rc" -eq 0 ] && grep -q -- '--root DIR' <<<"$out" && grep -q -- '--skip-shell-suites' <<<"$out"; then
    ok "audit --help documents --root and --skip-shell-suites"
else
    bad "audit --help failed (rc=$rc)"
fi

rc=0
out="$(bash "$AUDIT" 2>&1)" || rc=$?
if [ "$rc" -eq 2 ] && grep -q 'missing required --root' <<<"$out"; then
    ok "missing --root exits 2"
else
    bad "missing --root expected exit 2, got rc=$rc"
fi

rc=0
out="$(bash "$AUDIT" --bogus 2>&1)" || rc=$?
if [ "$rc" -eq 2 ] && grep -q 'unknown argument' <<<"$out"; then
    ok "unknown option exits 2"
else
    bad "unknown option expected exit 2, got rc=$rc"
fi

rc=0
out="$(bash "$AUDIT" --root "$TMP_ROOT/no-such-dir" 2>&1)" || rc=$?
if [ "$rc" -eq 2 ] && grep -q 'root directory not found' <<<"$out"; then
    ok "missing root directory exits 2"
else
    bad "missing root directory expected exit 2, got rc=$rc"
fi

mkdir -p "$TMP_ROOT/empty"
rc=0
out="$(bash "$AUDIT" --root "$TMP_ROOT/empty" --skip-shell-suites 2>&1)" || rc=$?
if [ "$rc" -eq 1 ] && grep -q 'not a packaged layout root' <<<"$out"; then
    ok "empty directory fails closed as non-packaged layout (exit 1)"
else
    bad "empty directory expected exit 1 with layout failure, got rc=$rc"
fi

mkdir -p "$TMP_ROOT/fake/bin" "$TMP_ROOT/fake/docs/runbooks" "$TMP_ROOT/fake/deploy" "$TMP_ROOT/fake/scripts/ops"
printf '{}\n' > "$TMP_ROOT/fake/BUILD_INFO.json"
printf '#!/bin/sh\n' > "$TMP_ROOT/fake/bin/postgres"
mkdir -p "$TMP_ROOT/fake/deploy/ha"
printf '[Unit]\nDescription=fake\n' > "$TMP_ROOT/fake/deploy/ha/pgrust-ha.service"
rc=0
out="$(bash "$AUDIT" --root "$TMP_ROOT/fake" --skip-shell-suites 2>&1)" || rc=$?
if [ "$rc" -eq 1 ] \
    && grep -q 'missing SHA256SUMS' <<<"$out" \
    && grep -q 'payload file count: deploy expected 43, got 1' <<<"$out" \
    && grep -q 'packaged HA unit Documentation= mismatch' <<<"$out" \
    && grep -q 'packaged scripts/ops shell test suite count expected 29, got 0' <<<"$out"; then
    ok "partial fake payload reports layout/payload/HA/suite-count failures (exit 1)"
else
    bad "partial fake payload expected multiple failures, got rc=$rc"
    printf '%s\n' "$out" >&2
fi

if [ "$FAIL" -eq 0 ]; then
    printf '%s: %d passed, 0 failed\n' "$SCRIPT_NAME" "$PASS"
    exit 0
fi
printf '%s: %d passed, %d failed\n' "$SCRIPT_NAME" "$PASS" "$FAIL" >&2
exit 1
