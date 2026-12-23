#!/usr/bin/env bash
# sign_macos.sh — Developer ID code-signing automation for packaged macOS
# pgrust binaries, with an explicit non-production ad-hoc self-test mode.
#
# Signs the six Mach-O executables (postgres, initdb, psql, pg_controldata,
# pg_checksums, pg_waldump) with the hardened runtime, optional entitlements,
# and a trusted timestamp, then verifies each signature with
# `codesign --verify --deep --strict` plus a signature/authority/runtime
# inspection gate. Signing must run BEFORE packaging/checksum generation so
# release tarball hashes cover the signed binaries.
#
# Modes:
#   developer-id (default)  Real Developer ID Application signing. Requires an
#                           identity present in a keychain (or --import-cert
#                           with MACOS_SIGN_CERT_P12_BASE64 +
#                           MACOS_SIGN_CERT_PASSWORD). Hardened runtime is
#                           mandatory. Never prints secret material.
#   adhoc-test              Local NON-PRODUCTION test only: signs with
#                           `codesign --sign - --options runtime
#                           --timestamp=none` and verifies. Output/report are
#                           explicitly marked non-production and NOT notarized.
#
# No network is used except the optional Apple timestamp server during real
# Developer ID signing (never in adhoc-test or check/dry-run modes).
#
# See --help for usage. Compatible with macOS bash 3.2 and Linux bash.

set -euo pipefail

export LC_ALL=C
export TZ=UTC

SCRIPT_NAME="$(basename "$0")"

usage() {
    cat <<'EOF'
usage:
  scripts/release/sign_macos.sh --bin-dir DIR [options]

Sign and verify the six pgrust macOS Mach-O binaries with codesign.

Required:
  --bin-dir DIR           Directory containing postgres, initdb, psql,
                          pg_controldata, pg_checksums, pg_waldump (for example
                          target/<triple>/dist or an unpacked tarball's bin/).

Modes (mutually exclusive):
  (default)               Developer ID signing + verification (production).
  --mode developer-id     Same as default.
  --mode adhoc-test       NON-PRODUCTION ad-hoc test signature only
                          (identity "-", --timestamp=none, hardened runtime).
                          Clearly marked non-production / NOT notarized.
  --adhoc-test            Shorthand for --mode adhoc-test.

Operation (mutually exclusive):
  --check                 Validate tools, binaries, identity/cert env, and
                          options; print the plan and exit. Mutates nothing.
  --dry-run               Like --check and print the planned codesign commands
                          with placeholders; mutates nothing and never contacts
                          Apple.Exit prints SIGN_DRY_RUN_OK.
  --verify-only           Do not sign; verify existing signatures for the
                          selected mode/identity against the gate.

Signing options:
  --identity IDENTITY     Developer ID Application identity string (default:
                          $MACOS_SIGN_IDENTITY). Required in developer-id
                          mode; must be "-" or omitted in adhoc-test.
  --keychain PATH         Existing keychain containing the identity (passed to
                          codesign; also checked with security find-identity).
  --import-cert           Create a temporary keychain from
                          $MACOS_SIGN_CERT_P12_BASE64 and
                          $MACOS_SIGN_CERT_PASSWORD (never printed; temporary
                          keychain and decoded cert deleted on exit). Cannot
                          be combined with --keychain.
  --entitlements FILE     Entitlements plist passed to codesign.
  --options VALUE         Hardened runtime options (default: runtime). Must
                          include "runtime" in developer-id mode; "none"
                          disables --options (adhoc-test only).
  --timestamp VALUE       "default" (Apple trusted timestamp server), "none",
                          or an http(s) URL (default: default for
                          developer-id, none for adhoc-test). adhoc-test only
                          allows none.
  --binaries LIST         Comma-separated subset of postgres,initdb,psql,
                          pg_controldata,pg_checksums,pg_waldump (default: all
                          six).
  --report FILE           Write a JSON signing report (after real signing or
                          verify-only; never contains secret material).

  -h, --help              Show this help and exit.

Exit status: 0 success, 1 signing/verification error, 2 usage error.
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

decode_base64_to_file() {
    # $1 = base64 payload (never echoed), $2 = output file
    : > "$2"
    if printf '%s' "$1" | base64 --decode > "$2" 2>/dev/null; then
        :
    elif printf '%s' "$1" | base64 -D > "$2" 2>/dev/null; then
        :
    else
        rm -f "$2"
        die "could not decode base64 certificate/key payload"
    fi
    if [ ! -s "$2" ]; then
        rm -f "$2"
        die "decoded base64 payload is empty"
    fi
}

check_base64() {
    # Validate without writing: try GNU and BSD base64 decoders.
    if printf '%s' "$1" | base64 --decode >/dev/null 2>&1; then
        return 0
    fi
    if printf '%s' "$1" | base64 -D >/dev/null 2>&1; then
        return 0
    fi
    return 1
}

MODE="developer-id"
OPERATION=""
OP_FLAGS=0
BIN_DIR=""
IDENTITY=""
KEYCHAIN=""
IMPORT_CERT=0
ENTITLEMENTS=""
OPTIONS_VALUE="runtime"
TIMESTAMP_VALUE=""
BINARIES_ARG=""
REPORT=""
ALLOWED_BINARIES="postgres initdb psql pg_controldata pg_checksums pg_waldump"
BIN_LIST=""

while [ "$#" -gt 0 ]; do
    case "$1" in
        -h|--help)
            usage
            exit 0
            ;;
        --mode)
            need_arg "$1" "$#"
            MODE="$2"
            shift 2
            ;;
        --adhoc-test)
            MODE="adhoc-test"
            shift
            ;;
        --check)
            OPERATION="check"
            OP_FLAGS=$((OP_FLAGS + 1))
            shift
            ;;
        --dry-run)
            OPERATION="dry-run"
            OP_FLAGS=$((OP_FLAGS + 1))
            shift
            ;;
        --verify-only)
            OPERATION="verify-only"
            OP_FLAGS=$((OP_FLAGS + 1))
            shift
            ;;
        --bin-dir)
            need_arg "$1" "$#"
            BIN_DIR="$2"
            shift 2
            ;;
        --identity)
            need_arg "$1" "$#"
            IDENTITY="$2"
            shift 2
            ;;
        --keychain)
            need_arg "$1" "$#"
            KEYCHAIN="$2"
            shift 2
            ;;
        --import-cert)
            IMPORT_CERT=1
            shift
            ;;
        --entitlements)
            need_arg "$1" "$#"
            ENTITLEMENTS="$2"
            shift 2
            ;;
        --options)
            need_arg "$1" "$#"
            OPTIONS_VALUE="$2"
            shift 2
            ;;
        --timestamp)
            need_arg "$1" "$#"
            TIMESTAMP_VALUE="$2"
            shift 2
            ;;
        --binaries)
            need_arg "$1" "$#"
            BINARIES_ARG="$2"
            shift 2
            ;;
        --report)
            need_arg "$1" "$#"
            REPORT="$2"
            shift 2
            ;;
        -*)
            usage_error "unknown option: $1"
            ;;
        *)
            usage_error "unexpected argument: $1"
            ;;
    esac
done

case "$MODE" in
    developer-id|adhoc-test) ;;
    *) usage_error "invalid --mode '$MODE' (expected developer-id or adhoc-test)" ;;
esac

if [ "$OP_FLAGS" -gt 1 ]; then
    usage_error "--check, --dry-run, and --verify-only are mutually exclusive"
fi
case "$OPERATION" in
    '') OPERATION="sign" ;;
    check|dry-run|verify-only|sign) ;;
esac

[ -n "$BIN_DIR" ] || usage_error "--bin-dir is required"
[ -d "$BIN_DIR" ] || die "binary directory not found: $BIN_DIR"
BIN_DIR="$(cd "$BIN_DIR" && pwd)"

if [ -z "$IDENTITY" ]; then
    IDENTITY="${MACOS_SIGN_IDENTITY:-}"
fi

if [ "$MODE" = "adhoc-test" ]; then
    if [ -n "$IDENTITY" ] && [ "$IDENTITY" != "-" ]; then
        die "--adhoc-test/--mode adhoc-test refuses a Developer ID identity ('$IDENTITY'); ad-hoc test uses identity '-'"
    fi
    IDENTITY="-"
    if [ -n "$TIMESTAMP_VALUE" ] && [ "$TIMESTAMP_VALUE" != "none" ]; then
        die "--timestamp must be none in adhoc-test mode (got '$TIMESTAMP_VALUE')"
    fi
    TIMESTAMP_VALUE="none"
    if [ "$OPTIONS_VALUE" = "none" ]; then
        die "hardened runtime (--options runtime) is required even in adhoc-test mode"
    fi
    if [ "$IMPORT_CERT" -eq 1 ]; then
        die "--import-cert is not valid in adhoc-test mode"
    fi
else
    [ -n "$IDENTITY" ] || die "Developer ID signing requires --identity or MACOS_SIGN_IDENTITY (or use --adhoc-test for a non-production local test)"
    if [ "$IDENTITY" = "-" ]; then
        die "identity '-' is ad-hoc only; use --adhoc-test (never ship an ad-hoc signed production artifact)"
    fi
    if [ -z "$TIMESTAMP_VALUE" ]; then
        TIMESTAMP_VALUE="default"
    fi
fi

case "$TIMESTAMP_VALUE" in
    default|none) ;;
    http://*|https://*)
        case "$TIMESTAMP_VALUE" in
            *[[:space:]]*) die "invalid --timestamp URL (contains whitespace)" ;;
        esac
        ;;
    *) die "invalid --timestamp '$TIMESTAMP_VALUE' (expected default, none, or an http(s) URL)" ;;
esac

if [ "$MODE" = "developer-id" ] && [ "$TIMESTAMP_VALUE" = "none" ]; then
    die "developer-id signing requires a trusted timestamp (--timestamp default or URL), not none"
fi

if [ "$OPTIONS_VALUE" = "none" ]; then
    if [ "$MODE" = "developer-id" ]; then
        die "hardened runtime (--options runtime) is mandatory for Developer ID signing"
    fi
else
    case "$OPTIONS_VALUE" in
        runtime|runtime,*|*,runtime|*,runtime,*)
            case "$OPTIONS_VALUE" in
                *[[:space:]]*) die "invalid --options '$OPTIONS_VALUE' (contains whitespace)" ;;
            esac
            ;;
        *) die "invalid --options '$OPTIONS_VALUE' (hardened runtime must include runtime)" ;;
    esac
fi

if [ "$IMPORT_CERT" -eq 1 ] && [ -n "$KEYCHAIN" ]; then
    die "--import-cert cannot be combined with --keychain"
fi

if [ "$IMPORT_CERT" -eq 1 ] && [ "$MODE" = "developer-id" ]; then
    [ -n "${MACOS_SIGN_CERT_P12_BASE64:-}" ] || die "--import-cert requires MACOS_SIGN_CERT_P12_BASE64 in the environment"
    [ -n "${MACOS_SIGN_CERT_PASSWORD:-}" ] || die "--import-cert requires MACOS_SIGN_CERT_PASSWORD in the environment"
fi

if [ -n "$KEYCHAIN" ] && [ ! -f "$KEYCHAIN" ]; then
    die "keychain not found: $KEYCHAIN"
fi

if [ -n "$ENTITLEMENTS" ]; then
    [ -f "$ENTITLEMENTS" ] || die "entitlements file not found: $ENTITLEMENTS"
    [ -r "$ENTITLEMENTS" ] || die "entitlements file not readable: $ENTITLEMENTS"
    [ -s "$ENTITLEMENTS" ] || die "entitlements file is empty: $ENTITLEMENTS"
fi

# --- binary selection --------------------------------------------------------
if [ -n "$BINARIES_ARG" ]; then
    NEW_BINS="$(printf '%s' "$BINARIES_ARG" | tr ',' '\n')"
    while IFS= read -r name; do
        [ -n "$name" ] || continue
        known=0
        for allowed in $ALLOWED_BINARIES; do
            if [ "$name" = "$allowed" ]; then
                known=1
            fi
        done
        [ "$known" -eq 1 ] || usage_error "unknown binary in --binaries: $name (allowed: $ALLOWED_BINARIES)"
        case "
$BIN_LIST" in
            *"
$name
"*) die "duplicate binary in --binaries: $name" ;;
        esac
        BIN_LIST="${BIN_LIST}${name}
"
    done <<EOF
$NEW_BINS
EOF
else
    for name in $ALLOWED_BINARIES; do
        BIN_LIST="${BIN_LIST}${name}
"
    done
fi

[ -n "$BIN_LIST" ] || usage_error "--binaries must select at least one binary"

while IFS= read -r name; do
    [ -n "$name" ] || continue
    path="$BIN_DIR/$name"
    [ ! -L "$path" ] || die "refusing to sign symlink: $path"
    [ -f "$path" ] || die "binary not found: $path"
    [ -x "$path" ] || die "binary is not executable: $path"
done <<EOF
$BIN_LIST
EOF

# --- tool checks -------------------------------------------------------------
command -v codesign >/dev/null 2>&1 || die "codesign not found (run on macOS with Xcode command-line tools)"

if [ "$MODE" = "developer-id" ] && [ "$OPERATION" != "verify-only" ]; then
    if [ "$IMPORT_CERT" -eq 1 ]; then
        command -v security >/dev/null 2>&1 || die "security tool not found (required for --import-cert)"
        command -v base64 >/dev/null 2>&1 || die "base64 tool not found (required for --import-cert)"
        command -v od >/dev/null 2>&1 || die "od tool not found (required for --import-cert keychain password generation)"
        if [ "$OPERATION" = "check" ] || [ "$OPERATION" = "dry-run" ]; then
            check_base64 "${MACOS_SIGN_CERT_P12_BASE64:-}" || die "MACOS_SIGN_CERT_P12_BASE64 is not valid base64"
        fi
    else
        command -v security >/dev/null 2>&1 || die "security tool not found"
        if [ -n "$KEYCHAIN" ]; then
            identities="$(security find-identity -v -p codesigning "$KEYCHAIN" 2>/dev/null || true)"
        else
            identities="$(security find-identity -v -p codesigning 2>/dev/null || true)"
        fi
        case "$identities" in
            *"$IDENTITY"*) ;;
            *)
                if [ "$OPERATION" = "check" ] || [ "$OPERATION" = "dry-run" ]; then
                    die "Developer ID identity not found in keychain (checked security find-identity -v -p codesigning). Configure MACOS_SIGN_CERT_P12_BASE64 + MACOS_SIGN_CERT_PASSWORD with --import-cert, or install the Developer ID Application certificate."
                fi
                # Real signing relies on codesign itself failing closed when
                # the identity is unavailable; still fail early here.
                die "Developer ID identity not found in keychain: $IDENTITY"
                ;;
        esac
    fi
fi

# --- verification helpers ----------------------------------------------------
verify_one() {
    path="$1"
    name="$2"
    verify_out=""
    if ! verify_out="$(codesign --verify --deep --strict --verbose=2 "$path" 2>&1)"; then
        printf '%s\n' "$verify_out" >&2
        die "codesign verify gate failed for $name ($path)"
    fi
    if ! dv_out="$(codesign -dv --verbose=4 "$path" 2>&1)"; then
        printf '%s\n' "$dv_out" >&2
        die "codesign display gate failed for $name ($path)"
    fi
    if [ "$MODE" = "adhoc-test" ]; then
        case "$dv_out" in
            *"Signature=adhoc"*) ;;
            *) die "$name is not ad-hoc signed (adhoc-test verification gate failed)" ;;
        esac
        case "$dv_out" in
            *"flags="*"runtime"*) ;;
            *) die "$name lacks hardened runtime flag (adhoc-test verification gate failed)" ;;
        esac
    else
        case "$dv_out" in
            *"Signature=adhoc"*)
                die "$name is ad-hoc signed; refusing ad-hoc signature in developer-id mode"
                ;;
        esac
        case "$dv_out" in
            *"Authority=$IDENTITY"*) ;;
            *)
                die "$name lacks expected Developer ID authority '$IDENTITY' (signature verification gate failed)"
                ;;
        esac
        case "$dv_out" in
            *"TeamIdentifier=not set"*)
                die "$name has no Developer ID team identifier"
                ;;
        esac
        case "$dv_out" in
            *"flags="*"runtime"*) ;;
            *) die "$name lacks hardened runtime flag (Developer ID verification gate failed)" ;;
        esac
        case "$dv_out" in
            *"Timestamp="*) ;;
            *)
                die "$name lacks a trusted timestamp (Developer ID verification gate failed)"
                ;;
        esac
    fi
}

# --- check/dry-run mode ------------------------------------------------------
if [ "$OPERATION" = "check" ] || [ "$OPERATION" = "dry-run" ]; then
    if [ "$MODE" = "adhoc-test" ]; then
        printf '%s: mode=adhoc-test (NON-PRODUCTION local test only; NOT Developer ID signed; NOT notarized)\n' "$SCRIPT_NAME"
    else
        printf '%s: mode=developer-id identity="%s" timestamp=%s options=%s\n' "$SCRIPT_NAME" "$IDENTITY" "$TIMESTAMP_VALUE" "$OPTIONS_VALUE"
    fi
    if [ "$OPERATION" = "dry-run" ]; then
        while IFS= read -r name; do
            [ -n "$name" ] || continue
            path="$BIN_DIR/$name"
            line="codesign --force --sign $(printf '%q' "$IDENTITY")"
            if [ "$OPTIONS_VALUE" != "none" ]; then
                line="$line --options $(printf '%q' "$OPTIONS_VALUE")"
            fi
            case "$TIMESTAMP_VALUE" in
                default) line="$line --timestamp" ;;
                none) line="$line --timestamp=none" ;;
                *) line="$line --timestamp=$(printf '%q' "$TIMESTAMP_VALUE")" ;;
            esac
            if [ -n "$ENTITLEMENTS" ]; then
                line="$line --entitlements $(printf '%q' "$ENTITLEMENTS")"
            fi
            if [ "$IMPORT_CERT" -eq 1 ]; then
                line="$line --keychain <temporary-keychain>"
            elif [ -n "$KEYCHAIN" ]; then
                line="$line --keychain $(printf '%q' "$KEYCHAIN")"
            fi
            line="$line $(printf '%q' "$path")"
            printf '%s\n' "$line"
        done <<EOF
$BIN_LIST
EOF
        printf '%s: SIGN_DRY_RUN_OK (no binaries were modified; no secrets printed)\n' "$SCRIPT_NAME"
    else
        printf '%s: SIGN_CHECK_OK (no binaries were modified)\n' "$SCRIPT_NAME"
    fi
    exit 0
fi

# --- verify-only mode --------------------------------------------------------
if [ "$OPERATION" = "verify-only" ]; then
    while IFS= read -r name; do
        [ -n "$name" ] || continue
        verify_one "$BIN_DIR/$name" "$name"
    done <<EOF
$BIN_LIST
EOF
    if [ -n "$REPORT" ]; then
        mkdir -p "$(dirname "$REPORT")"
        {
            printf '{\n'
            printf '  "schema_version": 1,\n'
            printf '  "script": "sign_macos.sh",\n'
            printf '  "operation": "verify-only",\n'
            printf '  "mode": "%s",\n' "$MODE"
            printf '  "identity": "%s",\n' "$(json_escape "$IDENTITY")"
            printf '  "entitlements": null,\n'
            printf '  "timestamp": "%s",\n' "$(json_escape "$TIMESTAMP_VALUE")"
            printf '  "options": "%s",\n' "$(json_escape "$OPTIONS_VALUE")"
            printf '  "notarized": false,\n'
            printf '  "binaries": [\n'
            first=1
            while IFS= read -r name; do
                [ -n "$name" ] || continue
                path="$BIN_DIR/$name"
                if [ "$first" -eq 1 ]; then
                    first=0
                else
                    printf ',\n'
                fi
                printf '    {"name": "%s", "sha256": "%s"}' "$(json_escape "$name")" "$(sha256_file "$path")"
            done <<EOF
$BIN_LIST
EOF
            printf '\n  ]\n}\n'
        } > "$REPORT"
    fi
    if [ "$MODE" = "adhoc-test" ]; then
        printf '%s: SIGN_VERIFY_OK mode=adhoc-test (NON-PRODUCTION; NOT notarized)\n' "$SCRIPT_NAME"
    else
        printf '%s: SIGN_VERIFY_OK mode=developer-id\n' "$SCRIPT_NAME"
    fi
    exit 0
fi

# --- sign mode ---------------------------------------------------------------
umask 077
TMP_DIR=""
TEMP_KEYCHAIN=""
TEMP_KEYCHAIN_CREATED=0
cleanup() {
    if [ "$TEMP_KEYCHAIN_CREATED" -eq 1 ] && [ -n "$TEMP_KEYCHAIN" ]; then
        if command -v security >/dev/null 2>&1; then
            security delete-keychain "$TEMP_KEYCHAIN" >/dev/null 2>&1 || true
        fi
    fi
    if [ -n "$TMP_DIR" ] && [ -d "$TMP_DIR" ]; then
        rm -rf "$TMP_DIR"
    fi
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

SIGN_KEYCHAIN="$KEYCHAIN"
if [ "$IMPORT_CERT" -eq 1 ]; then
    TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/pgrust-macos-sign.XXXXXX")"
    chmod 0700 "$TMP_DIR"
    CERT_P12="$TMP_DIR/sign-cert.p12"
    decode_base64_to_file "$MACOS_SIGN_CERT_P12_BASE64" "$CERT_P12"
    TEMP_KEYCHAIN="$TMP_DIR/sign.keychain-db"
    # Keychain and generated passwords stay in the 0700 temp dir; never echo.
    KC_PASS="$(od -An -N24 -tx1 /dev/urandom | tr -d ' \n')"
    [ -n "$KC_PASS" ] || die "failed to generate temporary keychain password"
    security create-keychain -p "$KC_PASS" "$TEMP_KEYCHAIN" >/dev/null 2>&1 || die "failed to create temporary keychain"
    TEMP_KEYCHAIN_CREATED=1
    security set-keychain-settings -lut 21600 "$TEMP_KEYCHAIN" >/dev/null 2>&1 || die "failed to configure temporary keychain"
    security unlock-keychain -p "$KC_PASS" "$TEMP_KEYCHAIN" >/dev/null 2>&1 || die "failed to unlock temporary keychain"
    # security import requires the PKCS#12 password as an argument; it is
    # supplied from the env value and never echoed or logged by this script.
    security import "$CERT_P12" -k "$TEMP_KEYCHAIN" -P "$MACOS_SIGN_CERT_PASSWORD" -T /usr/bin/codesign -T /usr/bin/security >/dev/null 2>&1 || die "failed to import Developer ID certificate into temporary keychain"
    security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$KC_PASS" "$TEMP_KEYCHAIN" >/dev/null 2>&1 || die "failed to authorize codesign key access in temporary keychain"
    rm -f "$CERT_P12"
    SIGN_KEYCHAIN="$TEMP_KEYCHAIN"
fi

SIGNED_LIST=""
while IFS= read -r name; do
    [ -n "$name" ] || continue
    path="$BIN_DIR/$name"
    set -- codesign --force --sign "$IDENTITY"
    if [ "$OPTIONS_VALUE" != "none" ]; then
        set -- "$@" --options "$OPTIONS_VALUE"
    fi
    case "$TIMESTAMP_VALUE" in
        default) set -- "$@" --timestamp ;;
        none) set -- "$@" --timestamp=none ;;
        *) set -- "$@" "--timestamp=$TIMESTAMP_VALUE" ;;
    esac
    if [ -n "$ENTITLEMENTS" ]; then
        set -- "$@" --entitlements "$ENTITLEMENTS"
    fi
    if [ -n "$SIGN_KEYCHAIN" ]; then
        set -- "$@" --keychain "$SIGN_KEYCHAIN"
    fi
    set -- "$@" "$path"
    "$@" || die "codesign failed for $name"
    verify_one "$path" "$name"
    SIGNED_LIST="${SIGNED_LIST}${name}
"
done <<EOF
$BIN_LIST
EOF

if [ -n "$REPORT" ]; then
    mkdir -p "$(dirname "$REPORT")"
    {
        printf '{\n'
        printf '  "schema_version": 1,\n'
        printf '  "script": "sign_macos.sh",\n'
        printf '  "operation": "sign",\n'
        printf '  "mode": "%s",\n' "$MODE"
        if [ "$MODE" = "adhoc-test" ]; then
            printf '  "production": false,\n'
            printf '  "ad_hoc_test": true,\n'
        else
            printf '  "production": true,\n'
            printf '  "ad_hoc_test": false,\n'
        fi
        printf '  "identity": "%s",\n' "$(json_escape "$IDENTITY")"
        printf '  "entitlements": '; if [ -n "$ENTITLEMENTS" ]; then printf '"%s",\n' "$(json_escape "$ENTITLEMENTS")"; else printf 'null,\n'; fi
        printf '  "timestamp": "%s",\n' "$(json_escape "$TIMESTAMP_VALUE")"
        printf '  "options": "%s",\n' "$(json_escape "$OPTIONS_VALUE")"
        printf '  "notarized": false,\n'
        if [ "$MODE" = "adhoc-test" ]; then
            printf '  "note": "AD-HOC TEST SIGNATURE ONLY — NON-PRODUCTION; NOT Developer ID signed; NOT notarized",\n'
        else
            printf '  "note": "Developer ID signed with hardened runtime; notarization is handled separately by notarize_macos.sh; not claimed here",\n'
        fi
        printf '  "binaries": [\n'
        first=1
        while IFS= read -r name; do
            [ -n "$name" ] || continue
            path="$BIN_DIR/$name"
            if [ "$first" -eq 1 ]; then
                first=0
            else
                printf ',\n'
            fi
            printf '    {"name": "%s", "sha256": "%s", "verified": true}' "$(json_escape "$name")" "$(sha256_file "$path")"
        done <<EOF
$SIGNED_LIST
EOF
        printf '\n  ]\n}\n'
    } > "$REPORT"
fi

if [ "$MODE" = "adhoc-test" ]; then
    printf '%s: SIGN_ADHOC_TEST_OK (NON-PRODUCTION; NOT Developer ID signed; NOT notarized)\n' "$SCRIPT_NAME"
else
    printf '%s: SIGN_OK mode=developer-id (notarization not performed by this script)\n' "$SCRIPT_NAME"
fi
