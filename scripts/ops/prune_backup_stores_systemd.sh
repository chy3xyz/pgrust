#!/usr/bin/env bash
# systemd entry point for scheduled local encrypted backup/WAL retention
# pruning (W238). Validates non-secret PRUNE_* environment knobs from
# /etc/pgrust/backup.env and executes scripts/ops/prune_backup_stores.sh with
# FIXED destructive flags (--apply --confirm-retention).
#
# Safety contract:
#   - No eval, no sh -c, no word-splitting of untrusted arguments; every value
#     becomes one argv element of the prune tool.
#   - PRUNE_BASEBACKUP_DIR and PRUNE_KEEP_LAST and PRUNE_REPORT_JSON are
#     required (fail closed if unset/empty). PRUNE_WAL_ARCHIVE_DIR may be
#     empty for basebackup-only pruning; when set it is passed explicitly.
#   - Immutable/offsite stores are never accepted or passed: PRUNE_OFFSITE_* /
#     PRUNE_WAL_OFFSITE_* knobs, PRUNE_EXTRA_ARGS (which could try to bypass
#     --confirm-retention or pass --offsite-dir), and PRUNE_NOW_EPOCH (test
#     clock override) fail closed.
#   - No passphrase, MAC key, database password, or other secret is read,
#     required, logged, or passed in argv. A passphrase is not needed by the
#     prune tool (it validates manifests/ciphertext SHA-256 and byte size).
#
# Exit codes: wrapper config errors exit 2; prune_backup_stores.sh exits 0
# success, 1 validation/runtime error, 2 usage error.
set -euo pipefail
umask 077
export LC_ALL=C

SCRIPT_NAME=$(basename "$0")
SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd -P)
PRUNE_TOOL="$SCRIPT_DIR/prune_backup_stores.sh"

usage() {
    cat <<'EOF'
Usage: prune_backup_stores_systemd.sh [--help]

Scheduled systemd wrapper for scripts/ops/prune_backup_stores.sh: validates
non-secret PRUNE_* environment knobs and execs the local-mutable prune tool
with fixed --apply --confirm-retention. Reads no secrets, accepts no offsite/
immutable or extra-arg knobs. Exit codes: 0 help/success, 1 prune error, 2
wrapper config/usage error.
EOF
}

config_error() {
    printf '%s: config error: %s\n' "$SCRIPT_NAME" "$*" >&2
    exit 2
}

has_control_chars() {
    case "$1" in
        *$'\n'*|*$'\r'*|*$'\t'*|*$'\v'*|*$'\f'*) return 0 ;;
    esac
    return 1
}

validate_abs_path() {
    local var=$1 value=$2
    if has_control_chars "$value"; then
        config_error "$var must not contain newline/control characters"
    fi
    case "$value" in
        /*) ;;
        *) config_error "$var must be an absolute path (got '$value')" ;;
    esac
}

validate_uint() {
    local var=$1 value=$2 min=$3 digits
    if has_control_chars "$value"; then
        config_error "$var must not contain control characters"
    fi
    case "$value" in
        ''|*[!0-9]*)
            config_error "$var must be a non-negative integer (got '$value')"
            ;;
    esac
    digits=${value#"${value%%[!0]*}"}
    if [ -z "$digits" ]; then
        digits=0
    fi
    if [ "${#digits}" -gt 12 ]; then
        config_error "$var is too large (got '$value')"
    fi
    if [ "$digits" -lt "$min" ]; then
        config_error "$var must be >= $min (got '$value')"
    fi
    printf '%s\n' "$digits"
}

if [ "${1:-}" = "--help" ] || [ "${1:-}" = "-h" ]; then
    usage
    exit 0
fi
if [ "$#" -gt 0 ]; then
    printf '%s: error: unexpected argument: %s\n' "$SCRIPT_NAME" "$1" >&2
    usage >&2
    exit 2
fi

if [ ! -f "$PRUNE_TOOL" ]; then
    config_error "prune tool not found: $PRUNE_TOOL"
fi

# Fail closed on unsafe/out-of-scope knobs. Shared /etc/pgrust/backup.env also
# carries non-prune backup/PITR settings (including logical/offsite paths for
# other units); those are ignored here and never passed to the prune tool.
for var in \
    PRUNE_EXTRA_ARGS \
    PRUNE_NOW_EPOCH \
    PRUNE_OFFSITE_DIR \
    PRUNE_OFFSITE_PRUNE \
    PRUNE_OFFSITE_IMMUTABLE \
    PRUNE_WAL_OFFSITE_DIR \
    PRUNE_WAL_OFFSITE_PRUNE \
    PRUNE_WAL_OFFSITE_IMMUTABLE
do
    if [ -n "${!var:-}" ]; then
        config_error "$var is not supported by the scheduled prune service (immutable/offsite retention is operator-managed; --apply --confirm-retention is fixed; use the dedicated PRUNE_* knobs)"
    fi
done

BASE_DIR=${PRUNE_BASEBACKUP_DIR:-}
WAL_DIR=${PRUNE_WAL_ARCHIVE_DIR:-}
KEEP_LAST_RAW=${PRUNE_KEEP_LAST:-}
MAX_AGE_RAW=${PRUNE_MAX_AGE_SECONDS:-}
MARGIN_RAW=${PRUNE_WAL_SAFETY_MARGIN_SECONDS:-3600}
PROTECT_LABEL=${PRUNE_PROTECT_LABEL:-}
PROTECT_LABELS=${PRUNE_PROTECT_LABELS:-}
REPORT_JSON=${PRUNE_REPORT_JSON:-}

if [ -z "$BASE_DIR" ]; then
    config_error "PRUNE_BASEBACKUP_DIR is required and must not be empty"
fi
validate_abs_path PRUNE_BASEBACKUP_DIR "$BASE_DIR"

if [ -n "$WAL_DIR" ]; then
    validate_abs_path PRUNE_WAL_ARCHIVE_DIR "$WAL_DIR"
    if [ "$WAL_DIR" = "$BASE_DIR" ]; then
        config_error "PRUNE_BASEBACKUP_DIR and PRUNE_WAL_ARCHIVE_DIR must differ"
    fi
fi

if [ -z "$KEEP_LAST_RAW" ]; then
    config_error "PRUNE_KEEP_LAST is required and must not be empty (newest N basebackups are always protected; use >= 1)"
fi
KEEP_LAST=$(validate_uint PRUNE_KEEP_LAST "$KEEP_LAST_RAW" 1)

MAX_AGE=""
if [ -n "$MAX_AGE_RAW" ]; then
    MAX_AGE=$(validate_uint PRUNE_MAX_AGE_SECONDS "$MAX_AGE_RAW" 0)
fi

if [ -n "$MARGIN_RAW" ]; then
    MARGIN=$(validate_uint PRUNE_WAL_SAFETY_MARGIN_SECONDS "$MARGIN_RAW" 0)
else
    MARGIN=3600
fi

if [ -n "$PROTECT_LABEL" ]; then
    if [[ ! "$PROTECT_LABEL" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$ ]]; then
        config_error "PRUNE_PROTECT_LABEL is not a valid backup label (expected [A-Za-z0-9][A-Za-z0-9._-]{0,127})"
    fi
fi

if [ -n "$PROTECT_LABELS" ]; then
    validate_abs_path PRUNE_PROTECT_LABELS "$PROTECT_LABELS"
fi

if [ -z "$REPORT_JSON" ]; then
    config_error "PRUNE_REPORT_JSON is required and must not be empty"
fi
validate_abs_path PRUNE_REPORT_JSON "$REPORT_JSON"
case "$REPORT_JSON" in
    */) config_error "PRUNE_REPORT_JSON must name a file, not a directory (got '$REPORT_JSON')" ;;
esac

args=(
    --basebackup-dir "$BASE_DIR"
    --keep-last "$KEEP_LAST"
    --wal-safety-margin-seconds "$MARGIN"
    --report-json "$REPORT_JSON"
    --apply
    --confirm-retention
)
if [ -n "$WAL_DIR" ]; then
    args+=(--wal-archive-dir "$WAL_DIR")
fi
if [ -n "$MAX_AGE" ]; then
    args+=(--max-age-seconds "$MAX_AGE")
fi
if [ -n "$PROTECT_LABEL" ]; then
    args+=(--protect-label "$PROTECT_LABEL")
fi
if [ -n "$PROTECT_LABELS" ]; then
    args+=(--protect-labels "$PROTECT_LABELS")
fi

# Non-secret summary for the journal; never prints arbitrary environment.
printf '%s: scheduled local-mutable prune basebackup_dir=%s wal_archive_dir=%s keep_last=%s max_age_seconds=%s wal_safety_margin_seconds=%s protect_label=%s protect_labels_file=%s report_json=%s\n' \
    "$SCRIPT_NAME" "$BASE_DIR" "${WAL_DIR:-<none>}" "$KEEP_LAST" "${MAX_AGE:-<unset>}" "$MARGIN" \
    "${PROTECT_LABEL:-<none>}" "${PROTECT_LABELS:-<none>}" "$REPORT_JSON" >&2

exec "$PRUNE_TOOL" "${args[@]}"
