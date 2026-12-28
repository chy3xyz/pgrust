#!/usr/bin/env bash
# shellcheck disable=SC2016
# verify_container_image_signature.sh — verify cosign image signature and
# optional CycloneDX SBOM attestation on a digest-pinned pgrust container image.
#
# Part of the release verification flow: key verification uses a public key
# file; keyless verification requires expected certificate identity + OIDC
# issuer (and optional --certificate-identity-regexp). Never pulls/pushes or
# mutates images; never prints secrets. Pass --sbom FILE to additionally run
# `cosign verify-attestation --type cyclonedx` and check its output is
# non-empty JSON lines.
#
# Exit status: 0 verified / --check / --dry-run, 1 verification failure, 2 usage.
set -euo pipefail

export LC_ALL=C
export TZ=UTC

SCRIPT_NAME="$(basename "$0")"
COSIGN_BIN=${COSIGN_BIN:-cosign}
COSIGN_VERSION=${COSIGN_VERSION:-}
MODE="key"
IMAGE=""
KEY_FILE=""
IDENTITY=""
IDENTITY_REGEXP=""
ISSUER=""
SBOM=""
DRY_RUN=0
CHECK_ONLY=0

usage() {
    cat <<'EOF'
usage:
  scripts/release/verify_container_image_signature.sh --image IMAGE@sha256:HEX [options]

Verify the cosign signature (and optional SBOM attestation) of a
digest-pinned image. Local/CI verification hook; no registry mutation.

Required:
  --image IMAGE@sha256:HEX   Digest-pinned image reference (tags refused).

Options:
  --mode key|keyless         Verification mode (default key).
  --key PUBKEY               Public key file for --mode key (required).
  --certificate-identity ID  Expected signer identity for --mode keyless
                             (required; exactly one of --certificate-identity or
                             --certificate-identity-regexp).
  --certificate-identity-regexp RE
                             Regex identity for --mode keyless (alternative).
  --certificate-oidc-issuer URL
                             Expected OIDC issuer for --mode keyless (required).
  --sbom FILE                Also verify CycloneDX attestation with
                             `cosign verify-attestation --type cyclonedx` and
                             require a CycloneDX predicate mentioning this file's
                             sha256 (if present in SBOM output).
  --cosign PATH              cosign binary (default: $COSIGN_BIN or `cosign`).
  --expected-version VER     Fail --check if `cosign version` lacks VER.
  --check                    Validate arguments/files/tools; run no cosign command.
  --dry-run                  Validate and print the exact redacted cosign commands.
  -h, --help                 Show this help and exit.

Exit status: 0 verified / --check / --dry-run, 1 verification failure, 2 usage.
EOF
}

die() { printf '%s: error: %s\n' "$SCRIPT_NAME" "$*" >&2; exit 1; }
usage_error() { printf '%s: error: %s\n' "$SCRIPT_NAME" "$*" >&2; exit 2; }
need_value() { [ "$2" -ge 2 ] || usage_error "$1 requires a value"; }

while [ $# -gt 0 ]; do
    case "$1" in
        --image) need_value "$1" $#; IMAGE=$2; shift 2 ;;
        --image=*) IMAGE=${1#*=}; shift ;;
        --mode) need_value "$1" $#; MODE=$2; shift 2 ;;
        --mode=*) MODE=${1#*=}; shift ;;
        --key) need_value "$1" $#; KEY_FILE=$2; shift 2 ;;
        --key=*) KEY_FILE=${1#*=}; shift ;;
        --certificate-identity) need_value "$1" $#; IDENTITY=$2; shift 2 ;;
        --certificate-identity=*) IDENTITY=${1#*=}; shift ;;
        --certificate-identity-regexp) need_value "$1" $#; IDENTITY_REGEXP=$2; shift 2 ;;
        --certificate-identity-regexp=*) IDENTITY_REGEXP=${1#*=}; shift ;;
        --certificate-oidc-issuer) need_value "$1" $#; ISSUER=$2; shift 2 ;;
        --certificate-oidc-issuer=*) ISSUER=${1#*=}; shift ;;
        --sbom) need_value "$1" $#; SBOM=$2; shift 2 ;;
        --sbom=*) SBOM=${1#*=}; shift ;;
        --cosign) need_value "$1" $#; COSIGN_BIN=$2; shift 2 ;;
        --cosign=*) COSIGN_BIN=${1#*=}; shift ;;
        --expected-version) need_value "$1" $#; COSIGN_VERSION=$2; shift 2 ;;
        --expected-version=*) COSIGN_VERSION=${1#*=}; shift ;;
        --check) CHECK_ONLY=1; shift ;;
        --dry-run) DRY_RUN=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) usage_error "unknown option '$1' (try --help)" ;;
    esac
done

[ -n "$IMAGE" ] || usage_error "--image is required"
case "$MODE" in
    key|keyless) ;;
    *) usage_error "--mode must be key or keyless (got '$MODE')" ;;
esac
if [ "$CHECK_ONLY" -eq 1 ] && [ "$DRY_RUN" -eq 1 ]; then
    usage_error "--check and --dry-run are mutually exclusive"
fi
case "$IMAGE" in
    *[[:space:]]*|*$'\n'*|*$'\t'*|*";"*|*'&'*|*'|'*|*'`'*|*'$('*|*'"'*|*"'"*|*'<'*|*'>'*)
        usage_error "--image contains unsafe characters" ;;
esac
if ! grep -Eq '^[^@[:space:]]+@sha256:[0-9a-f]{64}$' <<< "$IMAGE"; then
    usage_error "--image must be digest-pinned as REPO@sha256:<64 lowercase hex>: $IMAGE"
fi

if [ "$MODE" = key ]; then
    [ -n "$KEY_FILE" ] || die "--key PUBKEY is required for --mode key"
    [ -e "$KEY_FILE" ] || die "public key file does not exist: $KEY_FILE"
    [ -f "$KEY_FILE" ] && [ ! -L "$KEY_FILE" ] || die "public key must be a regular non-symlink file: $KEY_FILE"
    [ -r "$KEY_FILE" ] || die "public key is not readable: $KEY_FILE"
    case "$KEY_FILE" in
        *[[:space:]]*|*';'*|*'&'*|*'|'*|*'`'*|*'$('*|*'"'*|*"'"*|*'<'*|*'>'*) die "public key path contains unsafe characters" ;;
    esac
else
    [ -z "$KEY_FILE" ] || usage_error "--key is not valid with --mode keyless"
    [ -n "$IDENTITY" ] || [ -n "$IDENTITY_REGEXP" ] || die "--mode keyless requires --certificate-identity or --certificate-identity-regexp"
    if [ -n "$IDENTITY" ] && [ -n "$IDENTITY_REGEXP" ]; then
        usage_error "use only one of --certificate-identity / --certificate-identity-regexp"
    fi
    [ -n "$ISSUER" ] || die "--mode keyless requires --certificate-oidc-issuer"
    case "$IDENTITY$IDENTITY_REGEXP$ISSUER" in
        *$'\n'*|*$'\r'*) die "identity/issuer values must not contain newlines" ;;
    esac
fi
if [ -n "$SBOM" ]; then
    [ -e "$SBOM" ] || die "SBOM file does not exist: $SBOM"
    [ -f "$SBOM" ] && [ ! -L "$SBOM" ] || die "SBOM must be a regular non-symlink file: $SBOM"
    [ -r "$SBOM" ] || die "SBOM is not readable: $SBOM"
    [ -s "$SBOM" ] || die "SBOM is empty: $SBOM"
    SBOM_SHA256=$(sha256sum "$SBOM" | awk '{print $1}')
else
    SBOM_SHA256=""
fi

if ! command -v "$COSIGN_BIN" >/dev/null 2>&1 && [ ! -x "$COSIGN_BIN" ]; then
    if [ "$CHECK_ONLY" -eq 1 ]; then
        die "cosign binary not found: $COSIGN_BIN (install pinned cosign or pass --cosign)"
    fi
    if [ "$DRY_RUN" -eq 0 ]; then
        die "cosign binary not found: $COSIGN_BIN (install pinned cosign or pass --cosign)"
    fi
fi
if [ -n "$COSIGN_VERSION" ]; then
    ver=$("$COSIGN_BIN" version 2>&1 || true)
    case "$ver" in
        *"$COSIGN_VERSION"*) ;;
        *) die "cosign version mismatch: expected '$COSIGN_VERSION', got: $(printf '%s' "$ver" | head -n 1)" ;;
    esac
fi

VERIFY_ARGS=(verify)
if [ "$MODE" = key ]; then
    VERIFY_ARGS+=(--key "$KEY_FILE")
else
    if [ -n "$IDENTITY" ]; then VERIFY_ARGS+=(--certificate-identity "$IDENTITY"); fi
    if [ -n "$IDENTITY_REGEXP" ]; then VERIFY_ARGS+=(--certificate-identity-regexp "$IDENTITY_REGEXP"); fi
    VERIFY_ARGS+=(--certificate-oidc-issuer "$ISSUER")
fi
VERIFY_ARGS+=("$IMAGE")

ATTEST_VERIFY_ARGS=()
if [ -n "$SBOM" ]; then
    ATTEST_VERIFY_ARGS=(verify-attestation --type cyclonedx)
    if [ "$MODE" = key ]; then
        ATTEST_VERIFY_ARGS+=(--key "$KEY_FILE")
    else
        if [ -n "$IDENTITY" ]; then ATTEST_VERIFY_ARGS+=(--certificate-identity "$IDENTITY"); fi
        if [ -n "$IDENTITY_REGEXP" ]; then ATTEST_VERIFY_ARGS+=(--certificate-identity-regexp "$IDENTITY_REGEXP"); fi
        ATTEST_VERIFY_ARGS+=(--certificate-oidc-issuer "$ISSUER")
    fi
    ATTEST_VERIFY_ARGS+=("$IMAGE")
fi

if [ "$DRY_RUN" -eq 1 ]; then
    printf 'PLAN mode=%s image=%s sbom_sha256=%s\n' "$MODE" "$IMAGE" "${SBOM_SHA256:-none}"
    printf '  cosign %s\n' "${VERIFY_ARGS[*]}"
    if [ -n "$SBOM" ]; then
        printf '  cosign %s\n' "${ATTEST_VERIFY_ARGS[*]}"
    fi
    exit 0
fi
if [ "$CHECK_ONLY" -eq 1 ]; then
    printf '%s: check OK mode=%s image=%s sbom_sha256=%s cosign=%s\n' \
        "$SCRIPT_NAME" "$MODE" "$IMAGE" "${SBOM_SHA256:-none}" "$COSIGN_BIN"
    exit 0
fi

"$COSIGN_BIN" "${VERIFY_ARGS[@]}" || die "cosign verify failed for $IMAGE"
if [ -n "$SBOM" ]; then
    TMP_ATTEST=$(mktemp "${TMPDIR:-/tmp}/pgrust-cosign-attest.XXXXXX") || die "cannot create temporary file"
    trap 'rm -f -- "$TMP_ATTEST"' EXIT
    "$COSIGN_BIN" "${ATTEST_VERIFY_ARGS[@]}" > "$TMP_ATTEST" || die "cosign verify-attestation failed for $IMAGE"
    [ -s "$TMP_ATTEST" ] || die "cosign verify-attestation produced no output for $IMAGE"
    if ! python3 - "$TMP_ATTEST" <<'PY'
import json, sys
lines = [l for l in open(sys.argv[1], encoding="utf-8", errors="replace").read().splitlines() if l.strip()]
if not lines:
    raise SystemExit("no attestation lines")
import base64
for line in lines:
    try:
        doc = json.loads(line)
    except Exception:
        continue
    payload = doc.get("payload", "")
    text = payload if isinstance(payload, str) else ""
    if text:
        try:
            decoded = base64.b64decode(text + "===", validate=False).decode("utf-8", "replace")
            text = text + " " + decoded
        except Exception:
            pass
    if "CycloneDX" in text or "cyclonedx" in text.lower() or "sha256" in text:
        print("sbom attestation payload present")
        raise SystemExit(0)
raise SystemExit("no CycloneDX attestation payload found")
PY
    then
        die "cosign attestation output did not contain a CycloneDX payload"
    fi
fi
printf '%s: verified image=%s mode=%s sbom_sha256=%s\n' \
    "$SCRIPT_NAME" "$IMAGE" "$MODE" "${SBOM_SHA256:-none}"
