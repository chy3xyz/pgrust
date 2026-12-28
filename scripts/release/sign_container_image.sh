#!/usr/bin/env bash
# shellcheck disable=SC2016
# sign_container_image.sh — sign a digest-pinned pgrust container image and
# attest its CycloneDX SBOM with cosign (local/CI hook; no registry push).
#
# This script does NOT build, push, or tag images and never prints key
# material. It only runs cosign against an already-existing image reference
# pinned by digest:
#   cosign sign --yes ... IMAGE
#   cosign attest --yes --predicate SBOM --type cyclonedx ... IMAGE
#
# Modes:
#   key       --key FILE (cosign private key/cosign.key path; never logged)
#   keyless   ambient OIDC/Fulcio/Rekor via cosign keyless signing (no key)
#
# Exit status: 0 success / --check / --dry-run, 1 error/refusal, 2 usage.
set -euo pipefail

export LC_ALL=C
export TZ=UTC

SCRIPT_NAME="$(basename "$0")"
COSIGN_BIN=${COSIGN_BIN:-cosign}
COSIGN_VERSION=${COSIGN_VERSION:-}
MODE=""
IMAGE=""
KEY_FILE=""
SBOM=""
DRY_RUN=0
CHECK_ONLY=0
TLOG_UPLOAD=1
ANNOTATIONS=""

usage() {
    cat <<'EOF'
usage:
  scripts/release/sign_container_image.sh --image IMAGE@sha256:HEX --sbom FILE [options]

Sign a digest-pinned container image and attest its CycloneDX SBOM with cosign.
Local/CI hook only: never pushes/pulls/builds images and never logs secrets.

Required:
  --image IMAGE@sha256:HEX   Digest-pinned image reference (tags without @sha256
                             are refused; no whitespace/newlines).
  --sbom FILE                Non-empty CycloneDX JSON SBOM (same bytes to attest).

Options:
  --mode key|keyless         Signing mode (default key).
  --key FILE                 Private key path for --mode key (file contents are
                             never printed). Refused for keyless / missing for key.
  --annotation KEY=VALUE     Extra cosign annotation (repeatable; no newlines/
                             whitespace in KEY; VALUE must not look like a secret
                             header such as PRIVATE KEY/BEGIN).
  --no-tlog                  Pass --tlog-upload=false to cosign (private registry
                             or offline verification workflows only).
  --cosign PATH              cosign binary (default: $COSIGN_BIN or `cosign`).
  --expected-version VER     Fail --check if `cosign version` does not contain VER.
  --check                    Validate arguments/files/tools; run no cosign command.
  --dry-run                  Validate and print the exact redacted cosign commands
                             without invoking cosign.
  -h, --help                 Show this help and exit.

Exit status: 0 success / --check / --dry-run, 1 error/refusal, 2 usage error.
EOF
}

die() { printf '%s: error: %s\n' "$SCRIPT_NAME" "$*" >&2; exit 1; }
usage_error() { printf '%s: error: %s\n' "$SCRIPT_NAME" "$*" >&2; exit 2; }

need_value() { [ "$2" -ge 2 ] || usage_error "$1 requires a value"; }

while [ $# -gt 0 ]; do
    case "$1" in
        --image) need_value "$1" $#; IMAGE=$2; shift 2 ;;
        --image=*) IMAGE=${1#*=}; shift ;;
        --sbom) need_value "$1" $#; SBOM=$2; shift 2 ;;
        --sbom=*) SBOM=${1#*=}; shift ;;
        --mode) need_value "$1" $#; MODE=$2; shift 2 ;;
        --mode=*) MODE=${1#*=}; shift ;;
        --key) need_value "$1" $#; KEY_FILE=$2; shift 2 ;;
        --key=*) KEY_FILE=${1#*=}; shift ;;
        --annotation) need_value "$1" $#; if [ -n "$ANNOTATIONS" ]; then ANNOTATIONS="$ANNOTATIONS"$'\n'"$2"; else ANNOTATIONS=$2; fi; shift 2 ;;
        --cosign) need_value "$1" $#; COSIGN_BIN=$2; shift 2 ;;
        --cosign=*) COSIGN_BIN=${1#*=}; shift ;;
        --expected-version) need_value "$1" $#; COSIGN_VERSION=$2; shift 2 ;;
        --expected-version=*) COSIGN_VERSION=${1#*=}; shift ;;
        --no-tlog) TLOG_UPLOAD=0; shift ;;
        --check) CHECK_ONLY=1; shift ;;
        --dry-run) DRY_RUN=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) usage_error "unknown option '$1' (try --help)" ;;
    esac
done

[ -n "$IMAGE" ] || usage_error "--image is required"
[ -n "$SBOM" ] || usage_error "--sbom is required"
[ -n "$MODE" ] || MODE=key
case "$MODE" in
    key|keyless) ;;
    *) usage_error "--mode must be key or keyless (got '$MODE')" ;;
esac
if [ "$CHECK_ONLY" -eq 1 ] && [ "$DRY_RUN" -eq 1 ]; then
    usage_error "--check and --dry-run are mutually exclusive"
fi

# Image must be digest-pinned and syntactically safe (no shell metachars).
case "$IMAGE" in
    *[[:space:]]*|*$'\n'*|*$'\t'*|*";"*|*\&*|*"|"*|*'`'*|*'$('*|*'"'*|*"'"*|*'<'*|*'>'*)
        usage_error "--image contains unsafe characters" ;;
esac
if ! grep -Eq '^[^@[:space:]]+@sha256:[0-9a-f]{64}$' <<< "$IMAGE"; then
    usage_error "--image must be digest-pinned as REPO@sha256:<64 lowercase hex> (tags are refused): $IMAGE"
fi

[ -e "$SBOM" ] || die "SBOM file does not exist: $SBOM"
[ -f "$SBOM" ] && [ ! -L "$SBOM" ] || die "SBOM must be a regular non-symlink file: $SBOM"
[ -r "$SBOM" ] || die "SBOM file is not readable: $SBOM"
[ -s "$SBOM" ] || die "SBOM file is empty: $SBOM"
if command -v python3 >/dev/null 2>&1; then
    python3 - "$SBOM" <<'PY' || die "SBOM is not a valid CycloneDX JSON document: $SBOM"
import json, sys
try:
    doc = json.load(open(sys.argv[1], encoding="utf-8"))
except Exception as exc:
    raise SystemExit(f"json parse failed: {exc}")
if not isinstance(doc, dict) or doc.get("bomFormat") != "CycloneDX":
    raise SystemExit("missing bomFormat=CycloneDX")
if not isinstance(doc.get("specVersion"), str) or not doc["specVersion"]:
    raise SystemExit("missing specVersion")
if not isinstance(doc.get("components", []), list):
    raise SystemExit("components is not a list")
PY
else
    die "python3 is required to validate the CycloneDX SBOM"
fi
SBOM_SHA256=$(sha256sum "$SBOM" | awk '{print $1}')
SBOM_BYTES=$(wc -c < "$SBOM" | tr -d ' ')

if [ "$MODE" = key ]; then
    [ -n "$KEY_FILE" ] || die "--key FILE is required for --mode key"
    [ -e "$KEY_FILE" ] || die "signing key file does not exist: $KEY_FILE"
    [ -f "$KEY_FILE" ] && [ ! -L "$KEY_FILE" ] || die "signing key must be a regular non-symlink file: $KEY_FILE"
    [ -r "$KEY_FILE" ] || die "signing key is not readable: $KEY_FILE"
    case "$KEY_FILE" in
        *[[:space:]]*|*';'*|*'&'*|*'|'*|*'`'*|*'$('*|*'"'*|*"'"*|*'<'*|*'>'*) die "signing key path contains unsafe characters" ;;
    esac
else
    [ -z "$KEY_FILE" ] || usage_error "--key is not valid with --mode keyless"
fi

if [ -n "$ANNOTATIONS" ]; then
    while IFS= read -r ann; do
        k=${ann%%=*}
        [ -n "$k" ] && [ "$k" != "$ann" ] || usage_error "--annotation must be KEY=VALUE (got '$ann')"
        case "$k" in
            *[[:space:]]*|*$'\n'*|*'='*|*';'*|*'&'*|*'|'*|*'`'*|*'$('*|*'"'*|*"'"*|*'<'*|*'>'*) usage_error "--annotation key contains unsafe characters: $k" ;;
        esac
        case "$ann" in
            *$'\n'*|*$'\r'*|*'PRIVATE KEY'*|*'BEGIN '*|*'password='*|*'passphrase='*) die "--annotation value refused (newline or secret-like content)" ;;
        esac
    done <<< "$ANNOTATIONS"
fi

if ! command -v "$COSIGN_BIN" >/dev/null 2>&1 && [ ! -x "$COSIGN_BIN" ]; then
    if [ "$CHECK_ONLY" -eq 1 ] || [ "$DRY_RUN" -eq 1 ]; then
        # Generate plan requires cosign only for --check (version probe); dry-run
        # prints the commands using the configured path.
        if [ "$CHECK_ONLY" -eq 1 ]; then
            die "cosign binary not found: $COSIGN_BIN (install pinned cosign or pass --cosign)"
        fi
    else
        die "cosign binary not found: $COSIGN_BIN (install pinned cosign or pass --cosign)"
    fi
fi
if [ -n "$COSIGN_VERSION" ]; then
    COSIGN_VER_OUTPUT=$("$COSIGN_BIN" version 2>&1 || true)
    case "$COSIGN_VER_OUTPUT" in
        *"$COSIGN_VERSION"*) ;;
        *) die "cosign version mismatch: expected '$COSIGN_VERSION', got: $(printf '%s' "$COSIGN_VER_OUTPUT" | head -n 1)" ;;
    esac
fi

build_args() {
    SIGN_ARGS=(sign --yes)
    ATTEST_ARGS=(attest --yes --predicate "$SBOM" --type cyclonedx)
    if [ "$MODE" = key ]; then
        SIGN_ARGS+=(--key "$KEY_FILE")
        ATTEST_ARGS+=(--key "$KEY_FILE")
    fi
    if [ "$TLOG_UPLOAD" -eq 0 ]; then
        SIGN_ARGS+=(--tlog-upload=false)
        ATTEST_ARGS+=(--tlog-upload=false)
    fi
    if [ -n "$ANNOTATIONS" ]; then
        local a
        while IFS= read -r a; do
            SIGN_ARGS+=(--annotations "$a")
        done <<< "$ANNOTATIONS"
    fi
    SIGN_ARGS+=("$IMAGE")
    ATTEST_ARGS+=("$IMAGE")
}
build_args

print_plan() {
    printf 'PLAN mode=%s image=%s sbom_sha256=%s sbom_bytes=%s tlog_upload=%s\n' \
        "$MODE" "$IMAGE" "$SBOM_SHA256" "$SBOM_BYTES" "$TLOG_UPLOAD"
    printf '  cosign %s\n' "${SIGN_ARGS[*]}"
    printf '  cosign %s\n' "${ATTEST_ARGS[*]}"
}
if [ "$DRY_RUN" -eq 1 ]; then
    print_plan
    exit 0
fi
if [ "$CHECK_ONLY" -eq 1 ]; then
    printf '%s: check OK mode=%s image=%s sbom_sha256=%s cosign=%s\n' \
        "$SCRIPT_NAME" "$MODE" "$IMAGE" "$SBOM_SHA256" "$COSIGN_BIN"
    exit 0
fi

"$COSIGN_BIN" "${SIGN_ARGS[@]}" || die "cosign sign failed for $IMAGE"
"$COSIGN_BIN" "${ATTEST_ARGS[@]}" || die "cosign attest failed for $IMAGE"
printf '%s: signed and SBOM-attested image=%s sbom_sha256=%s mode=%s\n' \
    "$SCRIPT_NAME" "$IMAGE" "$SBOM_SHA256" "$MODE"
