#!/usr/bin/env bash
# test_sign_macos.sh — self-contained offline tests for
# scripts/release/sign_macos.sh and scripts/release/notarize_macos.sh
# (no network, no builds, no Apple credentials).
#
# Uses command shims for codesign/security/xcrun so the tests run on Linux and
# macOS bash 3.2 alike. When run on macOS with a C compiler it also performs a
# real ad-hoc codesign sign/verify round trip on a disposable tiny Mach-O.
#
# Usage: scripts/release/test_sign_macos.sh [--help]
# Exit status: 0 all tests passed, 1 failure, 2 usage error.

set -euo pipefail

export LC_ALL=C
export TZ=UTC

SCRIPT_NAME="$(basename "$0")"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SIGN="$ROOT/scripts/release/sign_macos.sh"
NOTARIZE="$ROOT/scripts/release/notarize_macos.sh"

usage() {
    cat <<'EOF'
usage: scripts/release/test_sign_macos.sh [--help]

Run offline shim-based tests for scripts/release/sign_macos.sh and
scripts/release/notarize_macos.sh plus a real ad-hoc codesign round trip on
macOS when a C compiler is available. Creates/removes a temporary directory;
writes no repo files and never uses real Apple credentials.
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

for script in "$SIGN" "$NOTARIZE"; do
    if [ ! -f "$script" ]; then
        echo "test_sign_macos: error: missing $script" >&2
        exit 1
    fi
done

TMP="$(mktemp -d "${TMPDIR:-/tmp}/pgrust-sign-test.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT
trap 'exit 1' HUP INT TERM

STUB_BIN="$TMP/stub-bin"
FIX_BIN="$TMP/bin"
LOG="$TMP/stub.log"
TMPROOT="$TMP/tmp"
mkdir -p "$STUB_BIN" "$FIX_BIN" "$TMPROOT"
: > "$LOG"

for name in postgres initdb psql pg_controldata pg_checksums pg_waldump; do
    printf '#!/bin/sh\nexit 0\n' > "$FIX_BIN/$name"
    chmod 0755 "$FIX_BIN/$name"
done

cat > "$STUB_BIN/codesign" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
if [ -n "${STUB_LOG:-}" ]; then
    {
        printf 'codesign'
        for a in "$@"; do
            printf ' %s' "$a"
        done
        printf '\n'
    } >> "$STUB_LOG"
fi
sub="${1:-}"
last=""
for a in "$@"; do
    last="$a"
done
case "$sub" in
    --verify)
        if [ "${STUB_VERIFY_FAIL:-0}" = "1" ]; then
            echo "stub codesign verify failure" >&2
            exit 1
        fi
        exit 0
        ;;
    -dv)
        case "${STUB_DV_MODE:-adhoc}" in
            adhoc)
                cat <<'OUT'
Identifier=com.example.test
CodeDirectory v=20400 size=100 flags=0x10002(adhoc,runtime) hashes=1 location=embedded
Signature=adhoc
OUT
                ;;
            devid)
                cat <<'OUT'
Identifier=com.example.test
CodeDirectory v=20400 size=100 flags=0x10000(runtime) hashes=1 location=embedded
Authority=Developer ID Application: Example Signing (TEAM123456)
TeamIdentifier=TEAM123456
Timestamp=Dec 23, 2026 at 00:00:00
OUT
                ;;
            wrong-authority)
                cat <<'OUT'
Identifier=com.example.test
CodeDirectory v=20400 size=100 flags=0x10000(runtime) hashes=1 location=embedded
Authority=Developer ID Application: Other Signer (OTHER12345)
TeamIdentifier=OTHER12345
Timestamp=Dec 23, 2026 at 00:00:00
OUT
                ;;
            no-runtime)
                cat <<'OUT'
Identifier=com.example.test
CodeDirectory v=20400 size=100 flags=0x0(none) hashes=1 location=embedded
Signature=adhoc
OUT
                ;;
            unsigned)
                echo "$last: code object is not signed at all" >&2
                exit 1
                ;;
            *)
                echo "unknown STUB_DV_MODE=${STUB_DV_MODE:-}" >&2
                exit 1
                ;;
        esac
        ;;
    *)
        exit 0
        ;;
esac
STUB

cat > "$STUB_BIN/security" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
if [ -n "${STUB_LOG:-}" ]; then
    {
        printf 'security'
        for a in "$@"; do
            printf ' %s' "$a"
        done
        printf '\n'
    } >> "$STUB_LOG"
fi
case "${1:-}" in
    find-identity)
        if [ "${STUB_IDENTITY_PRESENT:-0}" = "1" ]; then
            cat <<'OUT'
  1) 0123456789ABCDEF0123456789ABCDEF01234567 "Developer ID Application: Example Signing (TEAM123456)"
     1 valid identities found
OUT
        else
            echo "     0 valid identities found"
        fi
        ;;
    create-keychain|set-keychain-settings|unlock-keychain|import|set-key-partition-list|delete-keychain)
        exit 0
        ;;
    *)
        exit 0
        ;;
esac
STUB

cat > "$STUB_BIN/xcrun" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
if [ -n "${STUB_LOG:-}" ]; then
    {
        printf 'xcrun'
        for a in "$@"; do
            printf ' %s' "$a"
        done
        printf '\n'
    } >> "$STUB_LOG"
fi
case "${1:-}" in
    --find)
        case "${2:-}" in
            notarytool)
                [ "${STUB_NOTARYTOOL_PRESENT:-1}" = "1" ] || exit 1
                echo "/usr/bin/notarytool"
                exit 0
                ;;
            stapler)
                echo "/usr/bin/stapler"
                exit 0
                ;;
            *)
                exit 1
                ;;
        esac
        ;;
    notarytool)
        shift
        if [ "${1:-}" = "submit" ]; then
            if [ "${STUB_NOTARY_RC:-0}" != "0" ]; then
                echo "stub notarytool submission error" >&2
                exit "${STUB_NOTARY_RC}"
            fi
            printf '{\n  "id" : "sub-12345",\n  "status" : "%s",\n  "message" : "stub"\n}\n' "${STUB_NOTARY_STATUS:-Accepted}"
            exit 0
        fi
        exit 0
        ;;
    stapler)
        if [ "${STUB_STAPLE_FAIL:-0}" = "1" ]; then
            echo "stub stapler failure" >&2
            exit 1
        fi
        echo "stub stapler ok"
        exit 0
        ;;
    *)
        exit 0
        ;;
esac
STUB
chmod 0755 "$STUB_BIN/codesign" "$STUB_BIN/security" "$STUB_BIN/xcrun"

OUTFILE="$TMP/out.log"
ERRFILE="$TMP/err.log"
DEV_ID="Developer ID Application: Example Signing (TEAM123456)"
P12_PASS="super-secret-p12-pass"
KEY_B64="c2VjcmV0LW5vdGFyeS1rZXk="
KEY_DECODED="secret-notary-key"

run_ok() {
    label="$1"
    shift
    if ! env PATH="$STUB_BIN:$PATH" STUB_LOG="$LOG" "$@" >"$OUTFILE" 2>"$ERRFILE"; then
        echo "test_sign_macos: FAIL: $label unexpectedly failed" >&2
        cat "$ERRFILE" >&2
        exit 1
    fi
}

run_fail() {
    label="$1"
    shift
    if env PATH="$STUB_BIN:$PATH" STUB_LOG="$LOG" "$@" >"$OUTFILE" 2>"$ERRFILE"; then
        echo "test_sign_macos: FAIL: $label unexpectedly succeeded" >&2
        cat "$OUTFILE" >&2
        exit 1
    fi
    if [ ! -s "$ERRFILE" ]; then
        echo "test_sign_macos: FAIL: $label failed without diagnostics" >&2
        exit 1
    fi
}

assert_file_contains() {
    file="$1"
    needle="$2"
    label="$3"
    if ! grep -Fq -- "$needle" "$file"; then
        echo "test_sign_macos: FAIL: $label: expected '$needle' in $file" >&2
        cat "$file" >&2
        exit 1
    fi
}

assert_file_lacks() {
    file="$1"
    needle="$2"
    label="$3"
    if grep -Fq -- "$needle" "$file"; then
        echo "test_sign_macos: FAIL: $label: found forbidden '$needle' in $file" >&2
        cat "$file" >&2
        exit 1
    fi
}

# 1. Help / usage.
run_ok "sign --help" "$SIGN" --help
run_ok "notarize --help" "$NOTARIZE" --help
run_fail "sign unknown option" "$SIGN" --bogus
run_fail "sign missing --bin-dir" "$SIGN" --adhoc-test
run_fail "notarize missing artifact" "$NOTARIZE" --check

# 2. sign --check fails closed without identity; passes when present.
: > "$LOG"
run_fail "sign --check no identity" env STUB_IDENTITY_PRESENT=0 \
    "$SIGN" --check --bin-dir "$FIX_BIN" --identity "$DEV_ID"
assert_file_lacks "$LOG" "codesign --force" "sign --check no identity must not sign"
: > "$LOG"
run_ok "sign --check identity present" env STUB_IDENTITY_PRESENT=1 \
    "$SIGN" --check --bin-dir "$FIX_BIN" --identity "$DEV_ID"
assert_file_contains "$OUTFILE" "SIGN_CHECK_OK" "sign --check"
assert_file_lacks "$LOG" "codesign --force" "sign --check must not sign"

# 3. sign --dry-run developer-id prints plan without mutation.
# entitlements file does not exist yet: dry-run must fail closed.
: > "$LOG"
run_fail "sign missing entitlements" env STUB_IDENTITY_PRESENT=1 \
    "$SIGN" --dry-run --bin-dir "$FIX_BIN" --identity "$DEV_ID" --entitlements "$TMP/ent.plist"
printf '<?xml version="1.0"?><plist version="1.0"><dict/></plist>\n' > "$TMP/ent.plist"
: > "$LOG"
run_ok "sign --dry-run developer-id" env STUB_IDENTITY_PRESENT=1 \
    "$SIGN" --dry-run --bin-dir "$FIX_BIN" --identity "$DEV_ID" --entitlements "$TMP/ent.plist"
assert_file_contains "$OUTFILE" "SIGN_DRY_RUN_OK" "sign --dry-run"
assert_file_contains "$OUTFILE" "codesign --force --sign" "sign --dry-run plan"
assert_file_contains "$OUTFILE" "--timestamp" "sign --dry-run timestamp"
assert_file_contains "$OUTFILE" "--entitlements" "sign --dry-run entitlements"
assert_file_lacks "$LOG" "codesign --force" "sign --dry-run must not sign"

# 4. adhoc-test sign + verify + report marking (stub codesign).
: > "$LOG"
rm -f "$TMP/adhoc-report.json"
run_ok "sign --adhoc-test" env STUB_DV_MODE=adhoc \
    "$SIGN" --adhoc-test --bin-dir "$FIX_BIN" --report "$TMP/adhoc-report.json"
assert_file_contains "$OUTFILE" "NON-PRODUCTION" "adhoc output marking"
assert_file_contains "$OUTFILE" "NOT notarized" "adhoc output marking"
assert_file_contains "$OUTFILE" "SIGN_ADHOC_TEST_OK" "adhoc result"
assert_file_contains "$LOG" "codesign --force --sign - --options runtime --timestamp=none" "adhoc codesign args"
assert_file_contains "$TMP/adhoc-report.json" '"ad_hoc_test": true' "adhoc report flag"
assert_file_contains "$TMP/adhoc-report.json" '"notarized": false' "adhoc report notarized"
assert_file_contains "$TMP/adhoc-report.json" '"production": false' "adhoc report production"
assert_file_contains "$TMP/adhoc-report.json" "NON-PRODUCTION" "adhoc report note"

# 5. adhoc-test rejects Developer ID identity and non-none timestamp.
run_fail "adhoc with identity" "$SIGN" --adhoc-test --bin-dir "$FIX_BIN" --identity "$DEV_ID"
run_fail "adhoc with timestamp default" "$SIGN" --adhoc-test --bin-dir "$FIX_BIN" --timestamp default
run_fail "developer-id timestamp none" "$SIGN" --mode developer-id --bin-dir "$FIX_BIN" --identity "$DEV_ID" --timestamp none
run_fail "developer-id options none" "$SIGN" --mode developer-id --bin-dir "$FIX_BIN" --identity "$DEV_ID" --options none

# 6. verification gate rejects failures/mismatches.
run_fail "sign verify failure" env STUB_DV_MODE=adhoc STUB_VERIFY_FAIL=1 \
    "$SIGN" --adhoc-test --bin-dir "$FIX_BIN"
run_fail "adhoc verify rejects no runtime" env STUB_DV_MODE=no-runtime \
    "$SIGN" --adhoc-test --verify-only --bin-dir "$FIX_BIN"
run_fail "adhoc verify rejects unsigned" env STUB_DV_MODE=unsigned \
    "$SIGN" --adhoc-test --verify-only --bin-dir "$FIX_BIN"
run_fail "developer-id verify rejects adhoc" env STUB_DV_MODE=adhoc \
    "$SIGN" --verify-only --bin-dir "$FIX_BIN" --identity "$DEV_ID"
run_fail "developer-id verify rejects wrong authority" env STUB_DV_MODE=wrong-authority \
    "$SIGN" --verify-only --bin-dir "$FIX_BIN" --identity "$DEV_ID"
run_ok "adhoc verify-only" env STUB_DV_MODE=adhoc \
    "$SIGN" --adhoc-test --verify-only --bin-dir "$FIX_BIN"
assert_file_contains "$OUTFILE" "SIGN_VERIFY_OK" "adhoc verify-only"
run_ok "developer-id verify-only" env STUB_DV_MODE=devid \
    "$SIGN" --verify-only --bin-dir "$FIX_BIN" --identity "$DEV_ID"
assert_file_contains "$OUTFILE" "SIGN_VERIFY_OK" "developer-id verify-only"

# 7. developer-id signing with existing identity (stubs).
: > "$LOG"
rm -f "$TMP/devid-report.json"
run_ok "sign developer-id" env STUB_IDENTITY_PRESENT=1 STUB_DV_MODE=devid \
    "$SIGN" --bin-dir "$FIX_BIN" --identity "$DEV_ID" --report "$TMP/devid-report.json"
assert_file_contains "$OUTFILE" "SIGN_OK mode=developer-id" "devid result"
assert_file_contains "$LOG" "--sign $DEV_ID" "devid codesign identity"
assert_file_contains "$LOG" "--timestamp" "devid timestamp"
assert_file_contains "$LOG" "--options runtime" "devid runtime"
assert_file_contains "$TMP/devid-report.json" '"production": true' "devid report"
assert_file_contains "$TMP/devid-report.json" '"notarized": false' "devid report notarized"

# 8. import-cert creates/deletes temporary keychain, never leaks secrets.
ISO_TMP="$TMP/tmp-sign-import"
mkdir -p "$ISO_TMP"
: > "$LOG"
rm -f "$TMP/import-report.json"
run_ok "sign developer-id import-cert" env TMPDIR="$ISO_TMP" STUB_DV_MODE=devid \
    MACOS_SIGN_CERT_P12_BASE64="cHJldGVuZC1wMTI=" \
    MACOS_SIGN_CERT_PASSWORD="$P12_PASS" \
    "$SIGN" --bin-dir "$FIX_BIN" --identity "$DEV_ID" --import-cert --report "$TMP/import-report.json"
assert_file_contains "$OUTFILE" "SIGN_OK" "import-cert result"
assert_file_contains "$LOG" "security import" "import-cert security import"
assert_file_contains "$LOG" "security delete-keychain" "import-cert keychain cleanup"
assert_file_lacks "$OUTFILE" "$P12_PASS" "import-cert stdout leak"
assert_file_lacks "$ERRFILE" "$P12_PASS" "import-cert stderr leak"
assert_file_lacks "$TMP/import-report.json" "$P12_PASS" "import-cert report leak"
assert_file_lacks "$TMP/import-report.json" "cHJldGVuZC1wMTI=" "import-cert b64 leak"
if [ -n "$(ls -A "$ISO_TMP")" ]; then
    echo "test_sign_macos: FAIL: temporary keychain directory not cleaned up" >&2
    ls -la "$ISO_TMP" >&2
    exit 1
fi
run_fail "import-cert missing env" "$SIGN" --bin-dir "$FIX_BIN" --identity "$DEV_ID" --import-cert

# 9. notarize check/dry-run and credential fail-closed checks.
ZIP="$TMP/artifact.zip"
DMG="$TMP/artifact.dmg"
TAR="$TMP/artifact.tar.gz"
printf 'signed artifact fixture\n' > "$ZIP"
printf 'signed dmg fixture\n' > "$DMG"
printf 'tarball fixture\n' > "$TAR"

run_fail "notarize tarball rejected" env APPLE_NOTARY_KEY_ID=KEYID APPLE_NOTARY_ISSUER_ID=ISSUER APPLE_NOTARY_KEY_P8_BASE64="$KEY_B64" \
    "$NOTARIZE" --artifact "$TAR" --check
run_fail "notarize check missing credentials" env -u APPLE_NOTARY_KEY_ID -u APPLE_NOTARY_ISSUER_ID -u APPLE_NOTARY_KEY_P8_BASE64 -u APPLE_NOTARY_KEYCHAIN_PROFILE \
    "$NOTARIZE" --artifact "$ZIP" --check
run_fail "notarize check missing issuer" env -u APPLE_NOTARY_ISSUER_ID APPLE_NOTARY_KEY_ID=KEYID APPLE_NOTARY_KEY_P8_BASE64="$KEY_B64" \
    "$NOTARIZE" --artifact "$ZIP" --check
run_fail "notarize check bad base64" env APPLE_NOTARY_KEY_ID=KEYID APPLE_NOTARY_ISSUER_ID=ISSUER APPLE_NOTARY_KEY_P8_BASE64='!!!notbase64!!!' \
    "$NOTARIZE" --artifact "$ZIP" --check
run_fail "notarize check notarytool missing" env STUB_NOTARYTOOL_PRESENT=0 APPLE_NOTARY_KEY_ID=KEYID APPLE_NOTARY_ISSUER_ID=ISSUER APPLE_NOTARY_KEY_P8_BASE64="$KEY_B64" \
    "$NOTARIZE" --artifact "$ZIP" --check
: > "$LOG"
run_ok "notarize check" env APPLE_NOTARY_KEY_ID=KEYID APPLE_NOTARY_ISSUER_ID=ISSUER APPLE_NOTARY_KEY_P8_BASE64="$KEY_B64" \
    "$NOTARIZE" --artifact "$ZIP" --check
assert_file_contains "$OUTFILE" "NOTARY_CHECK_OK" "notarize check"
assert_file_contains "$OUTFILE" "key material from env, never printed" "notarize check redaction"
assert_file_lacks "$OUTFILE" "$KEY_B64" "notarize check b64 leak"
assert_file_lacks "$ERRFILE" "$KEY_B64" "notarize check b64 stderr leak"
assert_file_lacks "$LOG" "notarytool submit" "notarize check must not submit"

: > "$LOG"
run_ok "notarize dry-run" env APPLE_NOTARY_KEY_ID=KEYID APPLE_NOTARY_ISSUER_ID=ISSUER APPLE_NOTARY_KEY_P8_BASE64="$KEY_B64" \
    "$NOTARIZE" --artifact "$ZIP" --dry-run
assert_file_contains "$OUTFILE" "NOTARY_DRY_RUN_OK" "notarize dry-run"
assert_file_contains "$OUTFILE" "TEMPORARY_KEY_P8_PLACEHOLDER" "notarize dry-run key placeholder"
assert_file_lacks "$OUTFILE" "$KEY_B64" "notarize dry-run b64 leak"
assert_file_lacks "$ERRFILE" "$KEY_B64" "notarize dry-run b64 stderr leak"
assert_file_lacks "$LOG" "notarytool submit" "notarize dry-run must not submit"

run_ok "notarize dry-run keychain profile" env -u APPLE_NOTARY_KEY_ID -u APPLE_NOTARY_ISSUER_ID -u APPLE_NOTARY_KEY_P8_BASE64 \
    "$NOTARIZE" --artifact "$ZIP" --keychain-profile "pgrust-profile" --dry-run
assert_file_contains "$OUTFILE" "NOTARY_DRY_RUN_OK" "notarize dry-run profile"
assert_file_contains "$OUTFILE" "--keychain-profile" "notarize dry-run profile args"

# 10. submit success: key passed by temp file path, never printed, cleaned up.
ISO_NOTARY="$TMP/tmp-notary-submit"
mkdir -p "$ISO_NOTARY"
: > "$LOG"
rm -f "$TMP/notary-report.json"
run_ok "notarize submit" env TMPDIR="$ISO_NOTARY" STUB_NOTARY_STATUS=Accepted \
    APPLE_NOTARY_KEY_ID=KEYID APPLE_NOTARY_ISSUER_ID=ISSUER APPLE_NOTARY_KEY_P8_BASE64="$KEY_B64" \
    "$NOTARIZE" --artifact "$ZIP" --submit --report "$TMP/notary-report.json"
assert_file_contains "$OUTFILE" "NOTARY_SUBMIT_OK status=Accepted submission_id=sub-12345" "notarize submit result"
assert_file_contains "$OUTFILE" "NOTARY_OK status=Accepted stapled=false" "notarize final status"
assert_file_contains "$OUTFILE" "not stapled" "notarize unstapled note"
assert_file_contains "$LOG" "xcrun notarytool submit $ZIP --key $ISO_NOTARY" "notarize key passed by path"
assert_file_contains "$LOG" "--key-id KEYID --issuer ISSUER --wait --output-format json" "notarize notarytool args"
assert_file_lacks "$OUTFILE" "$KEY_B64" "notarize submit b64 leak"
assert_file_lacks "$OUTFILE" "$KEY_DECODED" "notarize submit key leak"
assert_file_lacks "$ERRFILE" "$KEY_DECODED" "notarize submit key stderr leak"
assert_file_contains "$TMP/notary-report.json" '"status": "Accepted"' "notarize report status"
assert_file_contains "$TMP/notary-report.json" '"submission_id": "sub-12345"' "notarize report id"
assert_file_contains "$TMP/notary-report.json" '"stapled": false' "notarize report stapled"
assert_file_lacks "$TMP/notary-report.json" "$KEY_B64" "notarize report b64 leak"
assert_file_lacks "$TMP/notary-report.json" "$KEY_DECODED" "notarize report key leak"
if [ -n "$(ls -A "$ISO_NOTARY")" ]; then
    echo "test_sign_macos: FAIL: temporary notary key directory not cleaned up" >&2
    ls -la "$ISO_NOTARY" >&2
    exit 1
fi

# 11. rejected / errored submissions fail closed.
run_fail "notarize rejected status" env STUB_NOTARY_STATUS=Invalid \
    APPLE_NOTARY_KEY_ID=KEYID APPLE_NOTARY_ISSUER_ID=ISSUER APPLE_NOTARY_KEY_P8_BASE64="$KEY_B64" \
    "$NOTARIZE" --artifact "$ZIP" --submit
assert_file_contains "$ERRFILE" "did not return Accepted" "notarize rejected diagnostic"
run_fail "notarize nonzero rc" env STUB_NOTARY_RC=2 \
    APPLE_NOTARY_KEY_ID=KEYID APPLE_NOTARY_ISSUER_ID=ISSUER APPLE_NOTARY_KEY_P8_BASE64="$KEY_B64" \
    "$NOTARIZE" --artifact "$ZIP" --submit
assert_file_contains "$ERRFILE" "notarytool submit failed" "notarize rc diagnostic"
run_fail "notarize keychain profile and env conflict" env APPLE_NOTARY_KEY_ID=KEYID APPLE_NOTARY_KEY_P8_BASE64="$KEY_B64" \
    "$NOTARIZE" --artifact "$ZIP" --keychain-profile prof --check

# 12. key-file mode and staple behavior.
KEYFILE="$TMP/AuthKey.p8"
printf '%s' "$KEY_DECODED" > "$KEYFILE"
: > "$LOG"
run_ok "notarize key-file" env -u APPLE_NOTARY_KEY_P8_BASE64 \
    APPLE_NOTARY_KEY_ID=KEYID APPLE_NOTARY_ISSUER_ID=ISSUER \
    "$NOTARIZE" --artifact "$ZIP" --key-file "$KEYFILE" --check
assert_file_contains "$OUTFILE" "api-key-file=$KEYFILE" "notarize key-file check"
run_fail "notarize staple zip rejected" env APPLE_NOTARY_KEY_ID=KEYID APPLE_NOTARY_ISSUER_ID=ISSUER APPLE_NOTARY_KEY_P8_BASE64="$KEY_B64" \
    "$NOTARIZE" --artifact "$ZIP" --staple --check
: > "$LOG"
rm -f "$TMP/staple-report.json"
run_ok "notarize submit+staple dmg" env STUB_NOTARY_STATUS=Accepted \
    APPLE_NOTARY_KEY_ID=KEYID APPLE_NOTARY_ISSUER_ID=ISSUER APPLE_NOTARY_KEY_P8_BASE64="$KEY_B64" \
    "$NOTARIZE" --artifact "$DMG" --submit --staple --report "$TMP/staple-report.json"
assert_file_contains "$LOG" "xcrun stapler staple $DMG" "staple invoked"
assert_file_contains "$LOG" "xcrun stapler validate $DMG" "staple validate invoked"
assert_file_contains "$OUTFILE" "NOTARY_STAPLE_OK" "staple output"
assert_file_contains "$TMP/staple-report.json" '"stapled": true' "staple report"
run_fail "notarize staple failure" env STUB_NOTARY_STATUS=Accepted STUB_STAPLE_FAIL=1 \
    APPLE_NOTARY_KEY_ID=KEYID APPLE_NOTARY_ISSUER_ID=ISSUER APPLE_NOTARY_KEY_P8_BASE64="$KEY_B64" \
    "$NOTARIZE" --artifact "$DMG" --submit --staple

# 13. Optional real ad-hoc codesign round trip on macOS with a C compiler.
if [ "$(uname -s)" = "Darwin" ] && command -v codesign >/dev/null 2>&1 && command -v cc >/dev/null 2>&1; then
    REAL_BIN="$TMP/real-bin"
    mkdir -p "$REAL_BIN"
    cat > "$TMP/adhoc_main.c" <<'CEOF'
int main(void) { return 0; }
CEOF
    if cc -O0 -o "$REAL_BIN/postgres" "$TMP/adhoc_main.c" >/dev/null 2>&1; then
        # Run with the real PATH (no stub codesign/security/xcrun).
        if ! env PATH="$PATH" "$SIGN" --adhoc-test --bin-dir "$REAL_BIN" --binaries postgres --report "$TMP/real-adhoc.json" >"$OUTFILE" 2>"$ERRFILE"; then
            echo "test_sign_macos: FAIL: real ad-hoc sign failed" >&2
            cat "$ERRFILE" >&2
            exit 1
        fi
        assert_file_contains "$OUTFILE" "SIGN_ADHOC_TEST_OK" "real adhoc sign"
        assert_file_contains "$TMP/real-adhoc.json" '"ad_hoc_test": true' "real adhoc report"
        assert_file_contains "$TMP/real-adhoc.json" '"notarized": false' "real adhoc report notarized"
        if ! codesign --verify --deep --strict "$REAL_BIN/postgres" >/dev/null 2>&1; then
            echo "test_sign_macos: FAIL: real codesign verify failed" >&2
            exit 1
        fi
        if ! env PATH="$PATH" "$SIGN" --adhoc-test --verify-only --bin-dir "$REAL_BIN" --binaries postgres >"$OUTFILE" 2>"$ERRFILE"; then
            echo "test_sign_macos: FAIL: real ad-hoc verify-only failed" >&2
            cat "$ERRFILE" >&2
            exit 1
        fi
        echo "test_sign_macos: real ad-hoc codesign sign/verify OK (NON-PRODUCTION; not notarized)"
    else
        echo "test_sign_macos: SKIP real ad-hoc codesign round trip (cc compile unavailable)"
    fi
else
    echo "test_sign_macos: SKIP real ad-hoc codesign round trip (not macOS/codesign/cc)"
fi

echo "test_sign_macos: OK"
