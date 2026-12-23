#!/usr/bin/env bash
# notarize_macos.sh — Apple notarization automation for signed macOS
# artifacts, using App Store Connect API key credentials from the environment
# (or a stored notarytool keychain profile).
#
# Submits an archive (zip, pkg, or dmg) containing Developer ID-signed binaries
# to `xcrun notarytool submit --wait`, requires an Accepted status, optionally
# staples pkg/dmg artifacts and validates with `xcrun stapler validate`.
#
# Tarballs and plain Mach-O binaries cannot be stapled; use a zip of the
# signed binaries for notarization submission and keep the release tarball
# separate (documented in docs/release/process.md). Ad-hoc signed artifacts are
# NOT accepted by Apple notary service and are never faked here.
#
# Credentials are read from environment variables and the API key secret is
# materialized only in a 0700 temp directory (mode 0600 file, deleted on exit)
# and passed to notarytool by path, never printed or embedded in argv:
#   APPLE_NOTARY_KEY_ID, APPLE_NOTARY_ISSUER_ID,
#   APPLE_NOTARY_KEY_P8_BASE64   (or --key-file / APPLE_NOTARY_KEYCHAIN_PROFILE)
#
# See --help for usage. Compatible with macOS bash 3.2 and Linux bash.

set -euo pipefail

export LC_ALL=C
export TZ=UTC

SCRIPT_NAME="$(basename "$0")"

usage() {
    cat <<'EOF'
usage:
  scripts/release/notarize_macos.sh --artifact FILE [options]

Notarize a Developer ID-signed macOS artifact with xcrun notarytool.

Required:
  --artifact FILE         .zip, .pkg, or .dmg to submit for notarization.
                          Tarballs are rejected (notarization/stapling does
                          not apply to .tar.gz; submit a zip/pkg/dmg).

Modes (mutually exclusive; default is --submit):
  --check                 Validate xcrun/notarytool availability, artifact,
                          credential env/file presence, and options; print
                          NOTARY_CHECK_OK. Makes no network calls, writes no
                          files, decodes nothing to disk.
  --dry-run               Like --check and print the planned notarytool/staple
                          commands with a placeholder key path; makes no
                          network calls, mutates nothing, prints NOTARY_DRY_RUN_OK.
  --submit                Submit with `xcrun notarytool submit --wait`,
                          require JSON status Accepted, and print
                          NOTARY_SUBMIT_OK (default when no mode flag given).

Options:
  --staple                After acceptance, run `xcrun stapler staple` and
                          `xcrun stapler validate`. Only supported for .pkg and
                          .dmg artifacts (not .zip/tarballs).
  --key-file FILE         App Store Connect API key .p8 file (overrides
                          APPLE_NOTARY_KEY_P8_BASE64). Interactive credentials
                          are never accepted on the command line.
  --keychain-profile NAME Use a notarytool keychain profile instead of API key
                          env vars (default: $APPLE_NOTARY_KEYCHAIN_PROFILE).
  --report FILE           Write a JSON notarization report after submission
                          (submission id, status, artifact sha256, stapled;
                          never contains credentials or key material).

Credential environment (API key mode; identifiers may also be set in env and
are passed to notarytool as non-secret arguments; the .p8 secret itself is only
written to a temp file passed by path):
  APPLE_NOTARY_KEY_ID         App Store Connect API key ID
  APPLE_NOTARY_ISSUER_ID      App Store Connect issuer ID
  APPLE_NOTARY_KEY_P8_BASE64  Base64-encoded .p8 key contents

  -h, --help              Show this help and exit.

Exit status: 0 success, 1 validation/submission/notarization error,
2 usage error.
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

check_base64() {
    if printf '%s' "$1" | base64 --decode >/dev/null 2>&1; then
        return 0
    fi
    if printf '%s' "$1" | base64 -D >/dev/null 2>&1; then
        return 0
    fi
    return 1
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
        die "APPLE_NOTARY_KEY_P8_BASE64 is not valid base64"
    fi
    if [ ! -s "$2" ]; then
        rm -f "$2"
        die "decoded notary key is empty"
    fi
}

ARTIFACT=""
KEY_FILE_OPT=""
KEYCHAIN_PROFILE=""
STAPLE=0
REPORT=""
CHECK_MODE=0
DRY_RUN=0
SUBMIT_MODE=0

while [ "$#" -gt 0 ]; do
    case "$1" in
        -h|--help)
            usage
            exit 0
            ;;
        --artifact)
            need_arg "$1" "$#"
            ARTIFACT="$2"
            shift 2
            ;;
        --staple)
            STAPLE=1
            shift
            ;;
        --key-file)
            need_arg "$1" "$#"
            KEY_FILE_OPT="$2"
            shift 2
            ;;
        --keychain-profile)
            need_arg "$1" "$#"
            KEYCHAIN_PROFILE="$2"
            shift 2
            ;;
        --report)
            need_arg "$1" "$#"
            REPORT="$2"
            shift 2
            ;;
        --check)
            CHECK_MODE=1
            shift
            ;;
        --dry-run)
            DRY_RUN=1
            shift
            ;;
        --submit)
            SUBMIT_MODE=1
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

mode_count=$((CHECK_MODE + DRY_RUN + SUBMIT_MODE))
if [ "$mode_count" -gt 1 ]; then
    usage_error "--check, --dry-run, and --submit are mutually exclusive"
fi
if [ "$CHECK_MODE" -eq 1 ]; then
    OPERATION="check"
elif [ "$DRY_RUN" -eq 1 ]; then
    OPERATION="dry-run"
else
    OPERATION="submit"
fi

[ -n "$ARTIFACT" ] || usage_error "--artifact is required"
[ -e "$ARTIFACT" ] || die "artifact not found: $ARTIFACT"
case "$ARTIFACT" in
    *.tar.gz|*.tgz|*.tar)
        die "tarball artifacts cannot be submitted/stapled for notarization; pass a .zip/.pkg/.dmg containing signed Developer ID binaries"
        ;;
    *.zip|*.ZIP)
        ARTIFACT_KIND="zip"
        ;;
    *.pkg|*.PKG)
        ARTIFACT_KIND="pkg"
        ;;
    *.dmg|*.DMG)
        ARTIFACT_KIND="dmg"
        ;;
    *)
        die "unsupported notarization artifact extension (expected .zip, .pkg, or .dmg): $ARTIFACT"
        ;;
esac
if [ "$ARTIFACT_KIND" = "zip" ]; then
    [ -f "$ARTIFACT" ] && [ -s "$ARTIFACT" ] || die "artifact is not a non-empty file: $ARTIFACT"
else
    if [ -f "$ARTIFACT" ]; then
        [ -s "$ARTIFACT" ] || die "artifact is empty: $ARTIFACT"
    elif [ -d "$ARTIFACT" ]; then
        :
    else
        die "artifact is not a file or bundle: $ARTIFACT"
    fi
fi

if [ "$STAPLE" -eq 1 ]; then
    case "$ARTIFACT_KIND" in
        pkg|dmg) ;;
        *) die "--staple is only supported for .pkg/.dmg artifacts (not $ARTIFACT_KIND; tarballs and zip archives cannot be stapled)" ;;
    esac
fi

# --- credentials -------------------------------------------------------------
if [ -z "$KEYCHAIN_PROFILE" ]; then
    KEYCHAIN_PROFILE="${APPLE_NOTARY_KEYCHAIN_PROFILE:-}"
fi

if [ -n "$KEYCHAIN_PROFILE" ] && { [ -n "$KEY_FILE_OPT" ] || [ -n "${APPLE_NOTARY_KEY_P8_BASE64:-}" ] || [ -n "${APPLE_NOTARY_KEY_ID:-}" ]; }; then
    die "--keychain-profile/APPLE_NOTARY_KEYCHAIN_PROFILE cannot be combined with API key credentials"
fi

KEY_ID="${APPLE_NOTARY_KEY_ID:-}"
ISSUER_ID="${APPLE_NOTARY_ISSUER_ID:-}"
KEY_B64="${APPLE_NOTARY_KEY_P8_BASE64:-}"
CRED_MODE="api-key"

if [ -n "$KEYCHAIN_PROFILE" ]; then
    CRED_MODE="keychain-profile"
else
    if [ -n "$KEY_FILE_OPT" ]; then
        [ -f "$KEY_FILE_OPT" ] || die "notary key file not found: $KEY_FILE_OPT"
        [ -r "$KEY_FILE_OPT" ] || die "notary key file is not readable: $KEY_FILE_OPT"
        [ -s "$KEY_FILE_OPT" ] || die "notary key file is empty: $KEY_FILE_OPT"
        CRED_MODE="api-key-file"
    else
        [ -n "$KEY_B64" ] || die "notary credentials missing: set APPLE_NOTARY_KEY_P8_BASE64 (or --key-file) with APPLE_NOTARY_KEY_ID and APPLE_NOTARY_ISSUER_ID, or use --keychain-profile"
    fi
    [ -n "$KEY_ID" ] || die "notary credentials missing: APPLE_NOTARY_KEY_ID is required"
    [ -n "$ISSUER_ID" ] || die "notary credentials missing: APPLE_NOTARY_ISSUER_ID is required"
    if [ -z "$KEY_FILE_OPT" ]; then
        if [ "$OPERATION" = "check" ] || [ "$OPERATION" = "dry-run" ]; then
            check_base64 "$KEY_B64" || die "APPLE_NOTARY_KEY_P8_BASE64 is not valid base64"
        fi
    fi
fi

# --- tool checks -------------------------------------------------------------
command -v xcrun >/dev/null 2>&1 || die "xcrun not found (run on macOS with Xcode command-line tools)"
xcrun --find notarytool >/dev/null 2>&1 || die "xcrun notarytool not found (install/select full Xcode or matching command-line tools)"
if [ "$STAPLE" -eq 1 ]; then
    xcrun --find stapler >/dev/null 2>&1 || die "xcrun stapler not found (required for --staple)"
fi

if [ "$OPERATION" = "check" ] || [ "$OPERATION" = "dry-run" ]; then
    if [ "$CRED_MODE" = "keychain-profile" ]; then
        cred_desc="keychain-profile=$KEYCHAIN_PROFILE"
    elif [ "$CRED_MODE" = "api-key-file" ]; then
        cred_desc="api-key-file=$KEY_FILE_OPT (key-id=$KEY_ID issuer=$ISSUER_ID)"
    else
        cred_desc="api-key-env (key-id=$KEY_ID issuer=$ISSUER_ID; key material from env, never printed)"
    fi
    printf '%s: artifact=%s kind=%s credentials=%s\n' "$SCRIPT_NAME" "$ARTIFACT" "$ARTIFACT_KIND" "$cred_desc"
    if [ "$OPERATION" = "dry-run" ]; then
        if [ "$CRED_MODE" = "keychain-profile" ]; then
            printf 'xcrun notarytool submit %q --keychain-profile %q --wait --output-format json\n' "$ARTIFACT" "$KEYCHAIN_PROFILE"
        else
            key_display="TEMPORARY_KEY_P8_PLACEHOLDER"
            if [ "$CRED_MODE" = "api-key-file" ]; then
                key_display="$KEY_FILE_OPT"
            fi
            printf 'xcrun notarytool submit %q --key %q --key-id %q --issuer %q --wait --output-format json\n' "$ARTIFACT" "$key_display" "$KEY_ID" "$ISSUER_ID"
        fi
        if [ "$STAPLE" -eq 1 ]; then
            printf 'xcrun stapler staple %q\n' "$ARTIFACT"
            printf 'xcrun stapler validate %q\n' "$ARTIFACT"
        fi
        printf '%s: NOTARY_DRY_RUN_OK (no submission performed; no credentials printed)\n' "$SCRIPT_NAME"
    else
        printf '%s: NOTARY_CHECK_OK (no network calls; no secrets printed)\n' "$SCRIPT_NAME"
    fi
    exit 0
fi

# --- submit ------------------------------------------------------------------
umask 077
TMP_DIR=""
cleanup() {
    if [ -n "$TMP_DIR" ] && [ -d "$TMP_DIR" ]; then
        rm -rf "$TMP_DIR"
    fi
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/pgrust-notary.XXXXXX")"
chmod 0700 "$TMP_DIR"
RESPONSE="$TMP_DIR/notarytool-response.json"
ERRFILE="$TMP_DIR/notarytool-stderr.log"

KEY_PATH=""
if [ "$CRED_MODE" = "keychain-profile" ]; then
    set -- xcrun notarytool submit "$ARTIFACT" --keychain-profile "$KEYCHAIN_PROFILE"
elif [ "$CRED_MODE" = "api-key-file" ]; then
    KEY_PATH="$KEY_FILE_OPT"
    set -- xcrun notarytool submit "$ARTIFACT" --key "$KEY_PATH" --key-id "$KEY_ID" --issuer "$ISSUER_ID"
else
    KEY_PATH="$TMP_DIR/notary-key.p8"
    decode_base64_to_file "$KEY_B64" "$KEY_PATH"
    chmod 0600 "$KEY_PATH"
    set -- xcrun notarytool submit "$ARTIFACT" --key "$KEY_PATH" --key-id "$KEY_ID" --issuer "$ISSUER_ID"
fi
set -- "$@" --wait --output-format json

if ! "$@" > "$RESPONSE" 2> "$ERRFILE"; then
    printf '%s: error: notarytool submit failed\n' "$SCRIPT_NAME" >&2
    if [ -s "$RESPONSE" ]; then
        cat "$RESPONSE" >&2
    fi
    if [ -s "$ERRFILE" ]; then
        cat "$ERRFILE" >&2
    fi
    exit 1
fi

if ! grep -Eq '"status"[[:space:]]*:[[:space:]]*"Accepted"' "$RESPONSE"; then
    printf '%s: error: notarytool did not return Accepted status\n' "$SCRIPT_NAME" >&2
    if [ -s "$RESPONSE" ]; then
        cat "$RESPONSE" >&2
    fi
    if [ -s "$ERRFILE" ]; then
        cat "$ERRFILE" >&2
    fi
    exit 1
fi

SUBMISSION_ID="$(sed -n 's/.*"id"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$RESPONSE" | head -n 1 || true)"
[ -n "$SUBMISSION_ID" ] || SUBMISSION_ID="unknown"
printf '%s: NOTARY_SUBMIT_OK status=Accepted submission_id=%s artifact=%s\n' "$SCRIPT_NAME" "$SUBMISSION_ID" "$ARTIFACT"

STAPLED=false
if [ "$STAPLE" -eq 1 ]; then
    if ! xcrun stapler staple "$ARTIFACT"; then
        die "stapler staple failed for $ARTIFACT (notarization was accepted, submission_id=$SUBMISSION_ID)"
    fi
    if ! xcrun stapler validate "$ARTIFACT"; then
        die "stapler validate failed for $ARTIFACT (notarization was accepted, submission_id=$SUBMISSION_ID)"
    fi
    STAPLED=true
    printf '%s: NOTARY_STAPLE_OK artifact=%s\n' "$SCRIPT_NAME" "$ARTIFACT"
fi

if [ -n "$REPORT" ]; then
    mkdir -p "$(dirname "$REPORT")"
    {
        printf '{\n'
        printf '  "schema_version": 1,\n'
        printf '  "script": "notarize_macos.sh",\n'
        printf '  "artifact": "%s",\n' "$(json_escape "$ARTIFACT")"
        printf '  "artifact_kind": "%s",\n' "$ARTIFACT_KIND"
        printf '  "artifact_sha256": "%s",\n' "$(sha256_file "$ARTIFACT")"
        printf '  "submission_id": "%s",\n' "$(json_escape "$SUBMISSION_ID")"
        printf '  "status": "Accepted",\n'
        printf '  "stapled": %s,\n' "$STAPLED"
        printf '  "credential_mode": "%s"\n' "$CRED_MODE"
        printf '}\n'
    } > "$REPORT"
fi

if [ "$STAPLED" = "true" ]; then
    printf '%s: NOTARY_OK status=Accepted stapled=true\n' "$SCRIPT_NAME"
else
    printf '%s: NOTARY_OK status=Accepted stapled=false (ticket is online; artifact was not stapled)\n' "$SCRIPT_NAME"
fi
