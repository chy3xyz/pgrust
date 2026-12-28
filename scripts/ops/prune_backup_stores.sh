#!/usr/bin/env bash
# Safe local retention/prune tooling for W210/W214/W230 encrypted WAL archive
# and encrypted basebackup stores (local mutable stores only).
#
# Subcommands/modes:
#   default / --dry-run / --check   Validate stores, manifests, ciphertext
#                                   SHA-256/byte checks and print/report the
#                                   retention plan. No mutation, no files in
#                                   the stores, no database connection.
#   --apply --confirm-retention     Execute the planned deletions after full
#                                   preflight validation. Both flags are
#                                   required; --apply without
#                                   --confirm-retention fails closed.
#
# Scope: local mutable encrypted basebackup directories produced by
# basebackup_crypt.sh (<basebackup-dir>/<label>/basebackup.tar.enc +
# basebackup-manifest.tsv, manifest v2/v3) and local mutable encrypted WAL
# archives produced by wal_archive_crypt.sh (<wal-archive-dir>/
# wal-archive-manifest.tsv + <name>.enc objects, manifest v2/v3).
#
# Immutable/offsite stores (0444 objects, immutable-manifest.tsv, chattr +i,
# cloud object-lock/WORM, remote transport) are NEVER modified or accepted as
# prune targets. Retention of immutable offsite copies remains
# operator/cloud-lifecycle managed. --offsite-dir and immutable stores are
# refused explicitly. No passphrase/MAC key is required or accepted; this tool
# validates manifest schema/fields and ciphertext SHA-256/byte integrity, not
# HMAC-SHA256 (run basebackup_crypt.sh verify / wal_archive_crypt.sh verify
# with the passphrase/MAC key separately to authenticate MACs).
#
# Safety rule for WAL archive pruning:
#   WAL pruning requires --basebackup-dir and at least one retained basebackup.
#   The restore boundary is:
#     boundary = min(oldest_retained_basebackup_recorded_at_utc - margin,
#                    --wal-protect-since-time if supplied)
#   with margin = --wal-safety-margin-seconds (default 3600). WAL entries with
#   received_at_utc >= boundary are kept. Timeline history files (*.history)
#   are always kept. The newest *.backup history file (by received_at_utc) is
#   always kept. A *.pgrc entry older than the boundary is kept if its
#   24-hex WAL segment prefix names a kept WAL segment. Refuses to prune every
#   WAL entry (fail closed). WAL-only pruning (without --basebackup-dir) is
#   refused with a clear error because no recovery window can be derived.
#
# Deletion ordering: all validation/integrity checks happen before any
# mutation. Apply quarantines selected basebackup label directories and WAL
# objects by atomic rename into a private quarantine directory under the same
# store root, atomically replaces the WAL manifest (preserving kept records),
# and only then deletes the quarantine. Failures before commit roll back; any
# leftover .prune-quarantine.* directory fails closed on the next run for
# operator inspection.
#
# Exit codes: 0 success, 1 validation/runtime error, 2 usage error.
set -euo pipefail
umask 077
export LC_ALL=C

SCRIPT_NAME=$(basename "$0")
REPORT_SCHEMA="pgrust-backup-store-prune-report-v1"

BASE_MANIFEST=basebackup-manifest.tsv
BASE_OBJECT=basebackup.tar.enc
IMMUTABLE_MANIFEST=immutable-manifest.tsv
BASE_FORMAT_V2=pgrust-basebackup-manifest-v2
BASE_FORMAT_V3=pgrust-basebackup-manifest-v3

WAL_MANIFEST=wal-archive-manifest.tsv
WAL_FORMAT_V2=pgrust-wal-archive-manifest-v2
WAL_FORMAT_V3=pgrust-wal-archive-manifest-v3

ENC_MODE=openssl-aes-256-cbc
KEY_ID=none
RECORD_STATUS=verified
MAC_ALG=hmac-sha256

# --- CLI / mode state -------------------------------------------------------
BASE_DIR=${PRUNE_BASEBACKUP_DIR:-}
WAL_DIR=${PRUNE_WAL_ARCHIVE_DIR:-}
BASE_DIR_SET=0
WAL_DIR_SET=0
KEEP_LAST=1
KEEP_LAST_SET=0
MAX_AGE_SECONDS=""
MAX_AGE_SET=0
PROTECT_LABELS=()
PROTECT_LABEL_COUNT=0
PROTECT_LABELS_FILES=()
PROTECT_LABELS_FILE_COUNT=0
WAL_SAFETY_MARGIN=3600
WAL_SAFETY_MARGIN_SET=0
WAL_PROTECT_SINCE_TIME=""
WAL_PROTECT_SINCE_SET=0
WAL_PROTECT_SINCE_EPOCH=""
NOW_EPOCH=""
NOW_EPOCH_ARG_SET=0
APPLY=0
DRY_RUN_FLAG=0
CHECK_FLAG=0
CONFIRM_RETENTION=0
REPORT_JSON=""
REPORT_JSON_SET=0
REPORT_READY=0
REPORT_WRITING=0
REPORT_STATUS="planned"
MODE=""

BASE_ROOT=""
WAL_ROOT=""

# --- Basebackup store data --------------------------------------------------
B_COUNT=0
B_LABEL=()
B_RECORDED=()
B_EPOCH=()
B_CBYTES=()
B_RANK=()
B_KEEP=()
B_ACTION=()
B_RESULT=()
B_REASON=()
B_PRUNED_COUNT=0
B_PRUNED_BYTES=0
B_TOTAL_BYTES=0
B_PLAN_BYTES=0
B_KEEP_COUNT=0
B_PRUNE_COUNT=0
OLDEST_RETAINED_LABEL=""
OLDEST_RETAINED_RECORDED=""
OLDEST_RETAINED_EPOCH=""

# Current manifest record globals (basebackup).
MB_RECORDED=""
MB_CSHA=""
MB_CBYTES=""

# --- WAL archive data -------------------------------------------------------
W_COUNT=0
W_NAME=()
W_STORED=()
W_RECEIVED=()
W_REC_EPOCH=()
W_CSHA=()
W_CBYTES=()
W_LINE=()
W_KEEP=()
W_ACTION=()
W_RESULT=()
W_REASON=()
W_FORMAT_ACTIVE=""
W_TOTAL_BYTES=0
W_PLAN_BYTES=0
W_PRUNED_BYTES=0
W_KEEP_COUNT=0
W_PRUNE_COUNT=0
W_PRUNED_COUNT=0
W_BOUNDARY_EPOCH=""
W_LATEST_BACKUP_EPOCH="-1"

WARNINGS=()
WARN_COUNT=0
ERRORS=()
ERR_COUNT=0
LAST_ERROR=""

# --- Apply state ------------------------------------------------------------
BASE_Q=""
WAL_Q=""
WAL_TMP=""
ROLLBACK_NEEDED=0
COMMIT_STARTED=0
WAL_MANIFEST_REPLACED=0

usage() {
    cat <<'EOF'
Usage:
  prune_backup_stores.sh [--basebackup-dir DIR] [--wal-archive-dir DIR] \
                         [retention options] [--check|--dry-run|--apply] \
                         [--report-json FILE]

Safe retention/prune tooling for LOCAL MUTABLE encrypted basebackup stores
(basebackup_crypt.sh layout, manifest v2/v3) and LOCAL MUTABLE encrypted WAL
archives (wal_archive_crypt.sh layout, manifest v2/v3). No database
connection and no passphrase/MAC key are needed or accepted.

Stores:
  --basebackup-dir DIR    Local encrypted basebackup root containing
                          <label>/basebackup.tar.enc and
                          <label>/basebackup-manifest.tsv. Must be a real
                          directory (not a symlink); labels must match
                          [A-Za-z0-9][A-Za-z0-9._-]{0,127}.
  --wal-archive-dir DIR   Local encrypted WAL archive directory containing
                          wal-archive-manifest.tsv and <name>.enc objects.
                          Requires --basebackup-dir (WAL-only pruning is
                          refused: a retention operation must know the
                          basebackup recovery window). Must be a real
                          directory (not a symlink).

Retention policy:
  --keep-last N           Protect the N newest basebackups by manifest
                          recorded_at_utc (default: 1; must be >= 1). Labels
                          outside the newest N are prune candidates.
  --max-age-seconds S     Additional guard: only prune basebackup candidates
                          older than now - S seconds (strictly recorded_epoch
                          < now - S); omitted means prune all candidates
                          outside --keep-last/protected labels.
  --protect-label LABEL   Repeatable; always keep this basebackup label.
  --protect-labels FILE   File with one protected label per line (blank lines
                          and lines starting with # ignored). Repeatable.
  --wal-safety-margin-seconds S
                          Safety buffer subtracted from the oldest retained
                          basebackup recorded_at_utc when computing the WAL
                          restore boundary (default: 3600; >= 0).
  --wal-protect-since-time ISO
                          Optional UTC timestamp (YYYY-MM-DDTHH:MM:SSZ) that
                          expands WAL protection by taking the earlier of this
                          time and the computed boundary.
  --now-epoch EPOCH       Override current Unix time for deterministic runs
                          (or PRUNE_NOW_EPOCH). Must be a non-negative integer.

Modes:
  --check                 Validate stores/manifests/integrity and print the
                          plan; no store mutation, no quarantine, no files
                          written except an explicitly requested report.
  --dry-run               Same report-only behavior (default without
                          --apply). Incompatible with --check/--apply.
  (default)               Report-only dry-run; no mutation.
  --apply                 Execute planned deletions. Requires
                          --confirm-retention; without it fails closed before
                          any mutation.
  --confirm-retention     Explicit destructive guard for --apply.

Reports:
  --report-json FILE      Write an atomic mode-0600 JSON report
                          (schema pgrust-backup-store-prune-report-v1) with
                          mode/status, policy, actions, counts, bytes,
                          warnings and errors. Never contains secrets. Path
                          must be outside the backup stores and not a symlink.

Safety semantics:
  - WAL restore-window rule: boundary = min(oldest retained basebackup
    recorded_at_utc - safety margin, --wal-protect-since-time). WAL entries
    with received_at_utc >= boundary are kept; timeline history (*.history)
    are always kept; the newest *.backup history entry is always kept; a
    *.pgrc entry is kept if its 24-hex prefix names a kept WAL segment.
    Pruning every WAL entry is refused (fail closed).
  - Newest basebackup is always kept (keep-last >= 1) and protected labels
    always override age pruning.
  - Every label manifest/object and every WAL manifest/object is validated
    (strict schema, regular non-symlink files, no unexpected files, ciphertext
    SHA-256 and byte size match) before any mutation; any malformed or
    tampered store fails closed with no changes.
  - Immutable/offsite stores are out of scope: immutable-manifest.tsv,
    mode-0444/read-only files, or --offsite-dir/--offsite-prune/--offsite-
    immutable are refused. Immutable/cloud WORM retention remains
    operator-managed.
  - Apply quarantines selected basebackup label dirs and WAL objects under the
    same store root by atomic rename, atomically rewrites the WAL manifest
    with only kept records, then deletes quarantine. Failures before commit
    roll back; leftover .prune-quarantine.* fails closed.
  - HMAC-SHA256 MAC values are schema-validated but not recomputed here (no
    passphrase/MAC key is accepted); run basebackup_crypt.sh verify /
    wal_archive_crypt.sh verify with the key to authenticate MACs.
  - Limits: no cloud WORM/object-store lifecycle, no remote transport, no
    automatic scheduler/timer firing, no logical dump pruning in this tool
    (backup_logical.sh owns local/offsite logical retention), and no
    immutability unlock/chattr handling.

Exit codes: 0 success, 1 validation/runtime error, 2 usage error.
EOF
}

die() {
    LAST_ERROR=$*
    printf '%s: error: %s\n' "$SCRIPT_NAME" "$*" >&2
    if [ "$REPORT_READY" -eq 1 ] && [ "$REPORT_WRITING" -eq 0 ]; then
        REPORT_STATUS="error"
        ERRORS[ERR_COUNT]=$LAST_ERROR
        ERR_COUNT=$((ERR_COUNT + 1))
        write_report error >/dev/null 2>&1 || true
    fi
    exit 1
}

usage_error() {
    printf '%s: error: %s\n' "$SCRIPT_NAME" "$*" >&2
    printf 'Try %s --help\n' "$SCRIPT_NAME" >&2
    exit 2
}

info() {
    printf '%s: %s\n' "$SCRIPT_NAME" "$*"
}

warn() {
    printf '%s: warning: %s\n' "$SCRIPT_NAME" "$*" >&2
    WARNINGS[WARN_COUNT]=$*
    WARN_COUNT=$((WARN_COUNT + 1))
}

need_value() {
    if [ "$2" -lt 2 ] || [ -z "${3:-}" ]; then
        usage_error "option $1 requires a non-empty value"
    fi
}

file_mode() {
    local path=$1
    if stat -c '%a' "$path" >/dev/null 2>&1; then
        stat -c '%a' "$path"
    else
        stat -f '%Lp' "$path"
    fi
}

mode_has_write_bits() {
    local mode=$1 num
    case "$mode" in
        ''|*[!0-7]*) return 0 ;;
    esac
    num=$((8#$mode))
    [ $((num & 8#222)) -ne 0 ]
}

lower_hex() {
    printf '%s' "$1" | tr 'A-F' 'a-f'
}

sha256_file() {
    local file=$1
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$file" | awk '{print $1}'
    elif command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "$file" | awk '{print $1}'
    else
        die "neither sha256sum nor shasum is available"
    fi
}

bytes_of() {
    wc -c < "$1" | tr -d ' '
}

fsync_path() {
    local path=$1
    if command -v python3 >/dev/null 2>&1; then
        python3 - "$path" <<'PY' || return 1
import os
import sys

path = sys.argv[1]
flags = os.O_RDONLY
if hasattr(os, "O_DIRECTORY") and os.path.isdir(path):
    flags |= os.O_DIRECTORY
fd = os.open(path, flags)
try:
    os.fsync(fd)
finally:
    os.close(fd)
PY
    elif command -v sync >/dev/null 2>&1; then
        sync >/dev/null 2>&1 || return 1
    fi
    return 0
}

utc_to_epoch() {
    local ts=$1 out=""
    if [[ ! "$ts" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]]; then
        return 1
    fi
    if out=$(date -u -d "$ts" +%s 2>/dev/null) && [[ "$out" =~ ^[0-9]+$ ]]; then
        printf '%s\n' "$out"
        return 0
    fi
    if out=$(date -u -j -f "%Y-%m-%dT%H:%M:%SZ" "$ts" +%s 2>/dev/null) && [[ "$out" =~ ^[0-9]+$ ]]; then
        printf '%s\n' "$out"
        return 0
    fi
    if command -v python3 >/dev/null 2>&1; then
        if out=$(python3 - "$ts" <<'PY' 2>/dev/null
import datetime
import sys

s = sys.argv[1]
dt = datetime.datetime.strptime(s, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=datetime.timezone.utc)
print(int(dt.timestamp()))
PY
        ) && [[ "$out" =~ ^[0-9]+$ ]]; then
            printf '%s\n' "$out"
            return 0
        fi
    fi
    return 1
}

epoch_to_utc() {
    local epoch=$1 out=""
    if out=$(date -u -d "@$epoch" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null) && [[ "$out" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]]; then
        printf '%s\n' "$out"
        return 0
    fi
    if out=$(date -u -r "$epoch" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null) && [[ "$out" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]]; then
        printf '%s\n' "$out"
        return 0
    fi
    if command -v python3 >/dev/null 2>&1; then
        if out=$(python3 - "$epoch" <<'PY' 2>/dev/null
import datetime
import sys

dt = datetime.datetime.fromtimestamp(int(sys.argv[1]), tz=datetime.timezone.utc)
print(dt.strftime("%Y-%m-%dT%H:%M:%SZ"))
PY
        ) && [[ "$out" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]]; then
            printf '%s\n' "$out"
            return 0
        fi
    fi
    return 1
}

normalize_uint() {
    local v=$1
    if [ -z "$v" ]; then
        return 1
    fi
    if [[ ! "$v" =~ ^[0-9]+$ ]]; then
        return 1
    fi
    v=$(printf '%s' "$v" | sed 's/^0*//')
    if [ -z "$v" ]; then
        v=0
    fi
    if [ "${#v}" -gt 12 ]; then
        return 1
    fi
    printf '%s\n' "$v"
}

is_valid_label() {
    local name=$1
    [ -n "$name" ] || return 1
    [[ "$name" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$ ]]
}

is_mac_hex() {
    case "$1" in
        ''|*[!0-9a-fA-F]*) return 1 ;;
    esac
    [ "${#1}" -eq 64 ]
}

is_sha256_hex() {
    local v=$1
    [[ "$v" =~ ^[0-9a-fA-F]{64}$ ]]
}

is_valid_key_id() {
    local id=$1
    case "$id" in
        ''|*[!A-Za-z0-9._:@-]*) return 1 ;;
    esac
    [ "${#id}" -le 256 ]
}

validate_mac_meta() {
    local source=$1 id=$2 what=$3
    source=${source:-derived}
    id=${id:-none}
    case "$source" in
        derived)
            if [ "$id" != none ]; then
                die "invalid MAC metadata for $what: mac_key_source=derived requires mac_key_id=none, got '$id'"
            fi
            ;;
        independent)
            if [ "$id" = none ]; then
                die "invalid MAC metadata for $what: mac_key_source=independent requires a non-empty mac_key_id"
            fi
            if ! is_valid_key_id "$id"; then
                die "invalid mac_key_id '$id' for $what (expected [A-Za-z0-9._:@-]{1,256})"
            fi
            ;;
        *)
            die "unsupported mac_key_source '$source' for $what (expected derived or independent)"
            ;;
    esac
}

is_valid_wal_name() {
    local name=$1
    if [[ "$name" =~ ^[0-9A-F]{24}$ ]]; then
        return 0
    fi
    if [[ "$name" =~ ^[0-9A-F]{8}\.history$ ]]; then
        return 0
    fi
    if [[ "$name" =~ ^[0-9A-F]{24}\.[0-9A-F]{8}\.backup$ ]]; then
        return 0
    fi
    if [[ "$name" =~ ^[0-9A-F]{24}\.[0-9A-F]{8}\.pgrc$ ]]; then
        return 0
    fi
    return 1
}

validate_mutable_regular_file() {
    local path=$1 label=$2 mode
    if [ -L "$path" ]; then
        die "refusing symlink $label: $path"
    fi
    if [ ! -e "$path" ]; then
        die "$label is missing: $path"
    fi
    if [ ! -f "$path" ]; then
        die "$label is not a regular file: $path"
    fi
    if [ ! -r "$path" ]; then
        die "$label is not readable: $path"
    fi
    mode=$(file_mode "$path") || die "cannot stat $label permissions: $path"
    case "$mode" in
        ''|*[!0-7]*) die "cannot parse $label permissions '$mode': $path" ;;
    esac
    if ! mode_has_write_bits "$mode"; then
        die "refusing immutable/read-only $label (mode $mode): $path (retention scope is local mutable stores only)"
    fi
}

resolve_store_root() {
    local dir=$1 what=$2 canon
    if [ -z "$dir" ]; then
        die "missing $what"
    fi
    if [ -L "$dir" ]; then
        die "$what is a symlink (refusing): $dir"
    fi
    if [ ! -e "$dir" ] || [ ! -d "$dir" ]; then
        die "$what does not exist or is not a directory: $dir"
    fi
    if [ ! -r "$dir" ]; then
        die "$what is not readable: $dir"
    fi
    canon=$(cd -- "$dir" && pwd -P) || die "cannot resolve $what: $dir"
    printf '%s\n' "$canon"
}

is_under_dir() {
    local target=$1 root=$2
    case "$target" in
        "$root"/*) return 0 ;;
        *) return 1 ;;
    esac
}

validate_report_path() {
    local path=$1 parent base pcanon target
    if [ -z "$path" ]; then
        usage_error "--report-json requires a non-empty path"
    fi
    case "$path" in
        *$'\n'*) usage_error "--report-json path must not contain newlines" ;;
    esac
    if [ -L "$path" ]; then
        die "refusing symlink --report-json path: $path"
    fi
    if [ -e "$path" ] && [ ! -f "$path" ]; then
        die "--report-json path exists and is not a regular file: $path"
    fi
    parent=$(dirname -- "$path")
    base=$(basename -- "$path")
    if [ -z "$base" ] || [ "$base" = . ] || [ "$base" = .. ]; then
        die "invalid --report-json path: $path"
    fi
    if [ -L "$parent" ] || [ ! -d "$parent" ]; then
        die "--report-json parent directory is missing or not a directory: $parent"
    fi
    if [ ! -w "$parent" ]; then
        die "--report-json parent directory is not writable: $parent"
    fi
    pcanon=$(cd -- "$parent" && pwd -P) || die "cannot resolve --report-json parent directory: $parent"
    target="$pcanon/$base"
    if [ -n "$BASE_ROOT" ] && is_under_dir "$target" "$BASE_ROOT"; then
        die "--report-json must be outside the basebackup store: $path"
    fi
    if [ -n "$WAL_ROOT" ] && is_under_dir "$target" "$WAL_ROOT"; then
        die "--report-json must be outside the WAL archive store: $path"
    fi
}

json_escape() {
    local s=$1
    s=${s//\\/\\\\}
    s=${s//\"/\\\"}
    s=${s//$'\n'/\\n}
    s=${s//$'\r'/\\r}
    s=${s//$'\t'/\\t}
    printf '%s' "$s"
}

json_nullable_num() {
    local v=${1:-}
    if [ -n "$v" ]; then
        printf '%s' "$v"
    else
        printf 'null'
    fi
}

json_string_array() {
    local count=$1
    shift
    local arr_name=$1
    local i=0 first=1 item
    if [ "$count" -eq 0 ]; then
        printf '[]'
        return 0
    fi
    eval "item=\${${arr_name}[0]:-}"
    printf '['
    while [ "$i" -lt "$count" ]; do
        eval "item=\${${arr_name}[$i]:-}"
        if [ "$first" -eq 1 ]; then
            printf '"%s"' "$(json_escape "$item")"
            first=0
        else
            printf ', "%s"' "$(json_escape "$item")"
        fi
        i=$((i + 1))
    done
    printf ']'
}

write_report() {
    local status=$1 tmp
    [ -n "$REPORT_JSON" ] || return 0
    if [ "$REPORT_WRITING" -eq 1 ]; then
        return 1
    fi
    if [ -L "$REPORT_JSON" ] || { [ -e "$REPORT_JSON" ] && [ ! -f "$REPORT_JSON" ]; }; then
        return 1
    fi
    REPORT_WRITING=1
    tmp=$(mktemp "${REPORT_JSON}.tmp.XXXXXX") || { REPORT_WRITING=0; return 1; }
    if ! {
        printf '{\n'
        printf '  "schema": "%s",\n' "$REPORT_SCHEMA"
        printf '  "status": "%s",\n' "$(json_escape "$status")"
        printf '  "mode": "%s",\n' "$(json_escape "${MODE:-dry-run}")"
        printf '  "apply": %s,\n' "$([ "$APPLY" -eq 1 ] && printf true || printf false)"
        printf '  "confirm_retention": %s,\n' "$([ "$CONFIRM_RETENTION" -eq 1 ] && printf true || printf false)"
        printf '  "now_epoch": %s,\n' "$(json_nullable_num "${NOW_EPOCH:-}")"
        printf '  "policy": {\n'
        printf '    "keep_last": %s,\n' "$KEEP_LAST"
        printf '    "max_age_seconds": %s,\n' "$(json_nullable_num "$MAX_AGE_SECONDS")"
        printf '    "protect_labels": %s,\n' "$(json_string_array "$PROTECT_LABEL_COUNT" PROTECT_LABELS)"
        printf '    "wal_safety_margin_seconds": %s,\n' "$WAL_SAFETY_MARGIN"
        printf '    "wal_protect_since_time": %s,\n' "$([ -n "$WAL_PROTECT_SINCE_TIME" ] && printf '"%s"' "$(json_escape "$WAL_PROTECT_SINCE_TIME")" || printf null)"
        printf '    "wal_boundary_epoch": %s,\n' "$(json_nullable_num "$W_BOUNDARY_EPOCH")"
        printf '    "oldest_retained_basebackup": %s,\n' "$([ -n "$OLDEST_RETAINED_LABEL" ] && printf '"%s"' "$(json_escape "$OLDEST_RETAINED_LABEL")" || printf null)"
        printf '    "oldest_retained_recorded_at_utc": %s\n' "$([ -n "$OLDEST_RETAINED_RECORDED" ] && printf '"%s"' "$(json_escape "$OLDEST_RETAINED_RECORDED")" || printf null)"
        printf '  },\n'
        printf '  "scope": {\n'
        printf '    "local_mutable_only": true,\n'
        printf '    "basebackup_dir": %s,\n' "$([ -n "$BASE_ROOT" ] && printf '"%s"' "$(json_escape "$BASE_ROOT")" || printf null)"
        printf '    "wal_archive_dir": %s,\n' "$([ -n "$WAL_ROOT" ] && printf '"%s"' "$(json_escape "$WAL_ROOT")" || printf null)"
        printf '    "offsite_or_immutable_modified": false,\n'
        printf '    "note": "Immutable/offsite manifests, 0444/chattr objects, cloud WORM and remote transports are never modified; immutable offsite retention remains operator/cloud-lifecycle managed."\n'
        printf '  },\n'
        printf '  "basebackups": {\n'
        printf '    "total": %s,\n' "$B_COUNT"
        printf '    "kept": %s,\n' "$B_KEEP_COUNT"
        printf '    "prune": %s,\n' "$B_PRUNE_COUNT"
        printf '    "pruned": %s,\n' "$B_PRUNED_COUNT"
        printf '    "bytes_total": %s,\n' "$B_TOTAL_BYTES"
        printf '    "bytes_prune": %s,\n' "$B_PLAN_BYTES"
        printf '    "bytes_pruned": %s,\n' "$B_PRUNED_BYTES"
        printf '    "labels": ['
        local i=0 first=1
        while [ "$i" -lt "$B_COUNT" ]; do
            if [ "$first" -eq 1 ]; then
                printf '\n'
                first=0
            else
                printf ',\n'
            fi
            printf '      {"label": "%s", "recorded_at_utc": "%s", "recorded_epoch": %s, "ciphertext_bytes": %s, "action": "%s", "result": "%s", "reason": "%s"}' \
                "$(json_escape "${B_LABEL[i]:-}")" \
                "$(json_escape "${B_RECORDED[i]:-}")" \
                "${B_EPOCH[i]:-0}" \
                "${B_CBYTES[i]:-0}" \
                "$(json_escape "${B_ACTION[i]:-keep}")" \
                "$(json_escape "${B_RESULT[i]:-planned}")" \
                "$(json_escape "${B_REASON[i]:-}")"
            i=$((i + 1))
        done
        if [ "$first" -eq 0 ]; then
            printf '\n    ]\n'
        else
            printf ']\n'
        fi
        printf '  },\n'
        printf '  "wal": {\n'
        printf '    "total": %s,\n' "$W_COUNT"
        printf '    "kept": %s,\n' "$W_KEEP_COUNT"
        printf '    "prune": %s,\n' "$W_PRUNE_COUNT"
        printf '    "pruned": %s,\n' "$W_PRUNED_COUNT"
        printf '    "bytes_total": %s,\n' "$W_TOTAL_BYTES"
        printf '    "bytes_prune": %s,\n' "$W_PLAN_BYTES"
        printf '    "bytes_pruned": %s,\n' "$W_PRUNED_BYTES"
        printf '    "boundary_epoch": %s,\n' "$(json_nullable_num "$W_BOUNDARY_EPOCH")"
        printf '    "entries": ['
        i=0
        first=1
        while [ "$i" -lt "$W_COUNT" ]; do
            if [ "$first" -eq 1 ]; then
                printf '\n'
                first=0
            else
                printf ',\n'
            fi
            printf '      {"filename": "%s", "received_at_utc": "%s", "received_epoch": %s, "ciphertext_bytes": %s, "action": "%s", "result": "%s", "reason": "%s"}' \
                "$(json_escape "${W_NAME[i]:-}")" \
                "$(json_escape "${W_RECEIVED[i]:-}")" \
                "${W_REC_EPOCH[i]:-0}" \
                "${W_CBYTES[i]:-0}" \
                "$(json_escape "${W_ACTION[i]:-keep}")" \
                "$(json_escape "${W_RESULT[i]:-planned}")" \
                "$(json_escape "${W_REASON[i]:-}")"
            i=$((i + 1))
        done
        if [ "$first" -eq 0 ]; then
            printf '\n    ]\n'
        else
            printf ']\n'
        fi
        printf '  },\n'
        printf '  "warnings": ['
        i=0
        first=1
        while [ "$i" -lt "$WARN_COUNT" ]; do
            if [ "$first" -eq 1 ]; then
                printf '\n    "%s"' "$(json_escape "${WARNINGS[i]:-}")"
                first=0
            else
                printf ',\n    "%s"' "$(json_escape "${WARNINGS[i]:-}")"
            fi
            i=$((i + 1))
        done
        if [ "$first" -eq 0 ]; then
            printf '\n  ],\n'
        else
            printf '],\n'
        fi
        printf '  "errors": ['
        i=0
        first=1
        while [ "$i" -lt "$ERR_COUNT" ]; do
            if [ "$first" -eq 1 ]; then
                printf '\n    "%s"' "$(json_escape "${ERRORS[i]:-}")"
                first=0
            else
                printf ',\n    "%s"' "$(json_escape "${ERRORS[i]:-}")"
            fi
            i=$((i + 1))
        done
        if [ "$first" -eq 0 ]; then
            printf '\n  ]\n'
        else
            printf ']\n'
        fi
        printf '}\n'
    } > "$tmp"; then
        rm -f -- "$tmp"
        REPORT_WRITING=0
        return 1
    fi
    chmod 600 "$tmp" 2>/dev/null || { rm -f -- "$tmp"; REPORT_WRITING=0; return 1; }
    if command -v python3 >/dev/null 2>&1; then
        python3 - "$tmp" <<'PY' >/dev/null 2>&1 || { rm -f -- "$tmp"; REPORT_WRITING=0; return 1; }
import json
import sys

with open(sys.argv[1], "r", encoding="utf-8") as fh:
    json.load(fh)
PY
    fi
    fsync_path "$tmp" >/dev/null 2>&1 || true
    if ! mv -f -- "$tmp" "$REPORT_JSON"; then
        rm -f -- "$tmp"
        REPORT_WRITING=0
        return 1
    fi
    chmod 600 "$REPORT_JSON" 2>/dev/null || { REPORT_WRITING=0; return 1; }
    REPORT_WRITING=0
    return 0
}

# --- Manifest parsing -------------------------------------------------------

parse_basebackup_manifest() {
    local manifest=$1 expected_label=$2
    local tab=$'\t' re re_v3 line line_no=0 count=0 first_line
    local f_recorded f_label f_stored f_psha f_pbytes f_blsha f_csha f_cbytes
    local f_enc f_key f_status f_mac_alg f_cmac f_source f_id active
    local epoch
    if [ -L "$manifest" ]; then
        die "basebackup manifest is a symlink: $manifest"
    fi
    if [ ! -e "$manifest" ]; then
        die "basebackup manifest is missing: $manifest"
    fi
    if [ ! -f "$manifest" ] || [ ! -r "$manifest" ]; then
        die "basebackup manifest is not a regular readable file: $manifest"
    fi
    IFS= read -r first_line < "$manifest" || true
    case "$first_line" in
        "# format=$BASE_FORMAT_V2")
            active=$BASE_FORMAT_V2
            ;;
        "# format=$BASE_FORMAT_V3")
            active=$BASE_FORMAT_V3
            ;;
        *)
            die "invalid basebackup manifest header (expected '# format=$BASE_FORMAT_V2' or '# format=$BASE_FORMAT_V3'): $manifest"
            ;;
    esac
    re="^([^${tab}]+)${tab}([^${tab}]+)${tab}([^${tab}]+)${tab}([0-9a-fA-F]{64})${tab}([0-9]+)${tab}([0-9a-fA-F]{64})${tab}([0-9a-fA-F]{64})${tab}([0-9]+)${tab}([^${tab}]+)${tab}([^${tab}]+)${tab}([^${tab}]+)${tab}([^${tab}]+)${tab}([^${tab}]+)$"
    re_v3="^([^${tab}]+)${tab}([^${tab}]+)${tab}([^${tab}]+)${tab}([0-9a-fA-F]{64})${tab}([0-9]+)${tab}([0-9a-fA-F]{64})${tab}([0-9a-fA-F]{64})${tab}([0-9]+)${tab}([^${tab}]+)${tab}([^${tab}]+)${tab}([^${tab}]+)${tab}([^${tab}]+)${tab}([^${tab}]+)${tab}([^${tab}]+)${tab}([^${tab}]+)$"
    while IFS= read -r line || [ -n "$line" ]; do
        line_no=$((line_no + 1))
        case "$line" in
            ''|'#'*) continue ;;
        esac
        if [ "$active" = "$BASE_FORMAT_V3" ]; then
            if [[ ! "$line" =~ $re_v3 ]]; then
                die "invalid basebackup manifest record at line $line_no: $manifest"
            fi
            f_source=${BASH_REMATCH[14]}
            f_id=${BASH_REMATCH[15]}
        else
            if [[ ! "$line" =~ $re ]]; then
                die "invalid basebackup manifest record at line $line_no: $manifest"
            fi
            f_source=""
            f_id=""
        fi
        f_recorded=${BASH_REMATCH[1]}
        f_label=${BASH_REMATCH[2]}
        f_stored=${BASH_REMATCH[3]}
        f_psha=$(lower_hex "${BASH_REMATCH[4]}")
        f_pbytes=${BASH_REMATCH[5]}
        f_blsha=$(lower_hex "${BASH_REMATCH[6]}")
        f_csha=$(lower_hex "${BASH_REMATCH[7]}")
        f_cbytes=${BASH_REMATCH[8]}
        f_enc=${BASH_REMATCH[9]}
        f_key=${BASH_REMATCH[10]}
        f_status=${BASH_REMATCH[11]}
        f_mac_alg=${BASH_REMATCH[12]}
        f_cmac=$(lower_hex "${BASH_REMATCH[13]}")
        if ! epoch=$(utc_to_epoch "$f_recorded"); then
            die "invalid recorded_at_utc timestamp '$f_recorded' in basebackup manifest: $manifest"
        fi
        if ! is_valid_label "$f_label"; then
            die "invalid backup_label '$f_label' in basebackup manifest: $manifest"
        fi
        if [ "$f_label" != "$expected_label" ]; then
            die "basebackup manifest record label '$f_label' does not match directory '$expected_label': $manifest"
        fi
        if [ "$f_stored" != "$BASE_OBJECT" ]; then
            die "unexpected stored_name '$f_stored' in basebackup manifest (expected '$BASE_OBJECT'): $manifest"
        fi
        if ! is_sha256_hex "$f_psha" || ! is_sha256_hex "$f_blsha" || ! is_sha256_hex "$f_csha"; then
            die "invalid sha256 field in basebackup manifest for '$f_label': $manifest"
        fi
        if [ "$f_pbytes" -lt 1 ] || [ "$f_cbytes" -lt 1 ]; then
            die "zero byte count in basebackup manifest for '$f_label': $manifest"
        fi
        if [ "$f_enc" != "$ENC_MODE" ]; then
            die "unsupported encryption '$f_enc' in basebackup manifest for '$f_label': $manifest"
        fi
        if [ "$f_key" != "$KEY_ID" ]; then
            die "unsupported key_id '$f_key' in basebackup manifest for '$f_label': $manifest"
        fi
        if [ "$f_status" != "$RECORD_STATUS" ]; then
            die "invalid status '$f_status' in basebackup manifest for '$f_label': $manifest"
        fi
        if [ "$f_mac_alg" != "$MAC_ALG" ]; then
            die "missing/unsupported mac_alg '$f_mac_alg' in basebackup manifest for '$f_label': $manifest"
        fi
        if ! is_mac_hex "$f_cmac"; then
            die "missing/invalid ciphertext_mac in basebackup manifest for '$f_label': $manifest"
        fi
        if [ "$active" = "$BASE_FORMAT_V3" ]; then
            validate_mac_meta "$f_source" "$f_id" "basebackup manifest '$f_label'"
        fi
        count=$((count + 1))
        if [ "$count" -gt 1 ]; then
            die "basebackup manifest contains duplicate/extra records (expected exactly one): $manifest"
        fi
        MB_RECORDED=$f_recorded
        MB_CSHA=$f_csha
        MB_CBYTES=$f_cbytes
        MB_EPOCH=$epoch
    done < "$manifest"
    if [ "$count" -ne 1 ]; then
        die "basebackup manifest must contain exactly one record (found $count): $manifest"
    fi
}

load_basebackup_store() {
    local entry base label dir manifest obj actual_sha actual_bytes
    if [ -e "$BASE_ROOT/$IMMUTABLE_MANIFEST" ] || [ -L "$BASE_ROOT/$IMMUTABLE_MANIFEST" ]; then
        die "immutable/offsite manifest found in basebackup store ($BASE_ROOT/$IMMUTABLE_MANIFEST); immutable stores are operator-managed and never pruned by this tool"
    fi
    while IFS= read -r entry; do
        [ -n "$entry" ] || continue
        base=$(basename "$entry")
        if [ -L "$entry" ]; then
            die "unexpected symlink in basebackup store: $entry"
        fi
        if [ "$base" = "$IMMUTABLE_MANIFEST" ]; then
            die "immutable/offsite manifest found in basebackup store: $entry (immutable stores are operator-managed and never pruned)"
        fi
        if [ "$base" = "$BASE_MANIFEST" ] || [ "$base" = "$BASE_OBJECT" ]; then
            die "unexpected file at basebackup store root (expected label directories only): $entry"
        fi
        case "$base" in
            .prune-quarantine.*)
                die "leftover prune quarantine directory found in basebackup store: $entry; inspect/recover manually before retrying"
                ;;
        esac
        if [ ! -d "$entry" ]; then
            die "unexpected non-directory entry in basebackup store: $entry"
        fi
        if ! is_valid_label "$base"; then
            die "invalid basebackup label directory name: $base"
        fi
        label=$base
        dir="$BASE_ROOT/$label"
        manifest="$dir/$BASE_MANIFEST"
        obj="$dir/$BASE_OBJECT"
        if [ -L "$dir" ]; then
            die "basebackup label directory is a symlink (refusing): $dir"
        fi
        # Validate label directory entries exactly and fail closed on immutable markers.
        local e eb
        while IFS= read -r e; do
            [ -n "$e" ] || continue
            eb=$(basename "$e")
            if [ -L "$e" ]; then
                die "unexpected symlink in basebackup label directory: $e"
            fi
            case "$eb" in
                "$IMMUTABLE_MANIFEST")
                    die "immutable/offsite manifest found in basebackup label directory: $e (immutable stores are operator-managed and never pruned)"
                    ;;
                "$BASE_MANIFEST"|"$BASE_OBJECT") ;;
                *)
                    if [ ! -f "$e" ]; then
                        die "unexpected non-regular entry in basebackup label directory: $e"
                    fi
                    die "unaccounted file in basebackup label directory: $e"
                    ;;
            esac
        done <<EOF
$(find "$dir" -mindepth 1 -maxdepth 1 -print 2>/dev/null | LC_ALL=C sort)
EOF
        validate_mutable_regular_file "$manifest" "basebackup manifest"
        validate_mutable_regular_file "$obj" "basebackup ciphertext object"
        parse_basebackup_manifest "$manifest" "$label"
        actual_sha=$(sha256_file "$obj") || die "failed to hash encrypted basebackup object: $obj"
        actual_sha=$(lower_hex "$actual_sha")
        if [ "$actual_sha" != "$MB_CSHA" ]; then
            die "ciphertext sha256 mismatch for basebackup '$label': manifest=$MB_CSHA actual=$actual_sha"
        fi
        actual_bytes=$(bytes_of "$obj")
        if [ "$actual_bytes" != "$MB_CBYTES" ]; then
            die "ciphertext bytes mismatch for basebackup '$label': manifest=$MB_CBYTES actual=$actual_bytes"
        fi
        B_LABEL[B_COUNT]=$label
        B_RECORDED[B_COUNT]=$MB_RECORDED
        B_EPOCH[B_COUNT]=$MB_EPOCH
        B_CBYTES[B_COUNT]=$MB_CBYTES
        B_COUNT=$((B_COUNT + 1))
        B_TOTAL_BYTES=$((B_TOTAL_BYTES + MB_CBYTES))
    done <<EOF
$(find "$BASE_ROOT" -mindepth 1 -maxdepth 1 -print 2>/dev/null | LC_ALL=C sort)
EOF
    if [ "$B_COUNT" -lt 1 ]; then
        die "no basebackup labels found in: $BASE_ROOT"
    fi
}

parse_wal_manifest() {
    local manifest=$1
    local tab=$'\t' re re_v3 line line_no=0 first_line
    local f_received f_name f_stored f_psha f_pbytes f_csha f_cbytes
    local f_enc f_key f_status f_mac_alg f_cmac f_source f_id active
    local epoch seen_names=""
    if [ -L "$manifest" ]; then
        die "WAL archive manifest is a symlink: $manifest"
    fi
    if [ ! -e "$manifest" ]; then
        die "WAL archive manifest is missing: $manifest"
    fi
    if [ ! -f "$manifest" ] || [ ! -r "$manifest" ]; then
        die "WAL archive manifest is not a regular readable file: $manifest"
    fi
    IFS= read -r first_line < "$manifest" || true
    case "$first_line" in
        "# format=$WAL_FORMAT_V2")
            active=$WAL_FORMAT_V2
            ;;
        "# format=$WAL_FORMAT_V3")
            active=$WAL_FORMAT_V3
            ;;
        *)
            die "invalid WAL archive manifest header (expected '# format=$WAL_FORMAT_V2' or '# format=$WAL_FORMAT_V3'): $manifest"
            ;;
    esac
    W_FORMAT_ACTIVE=$active
    re="^([^${tab}]+)${tab}([^${tab}]+)${tab}([^${tab}]+)${tab}([0-9a-fA-F]{64})${tab}([0-9]+)${tab}([0-9a-fA-F]{64})${tab}([0-9]+)${tab}([^${tab}]+)${tab}([^${tab}]+)${tab}([^${tab}]+)${tab}([^${tab}]+)${tab}([^${tab}]+)$"
    re_v3="^([^${tab}]+)${tab}([^${tab}]+)${tab}([^${tab}]+)${tab}([0-9a-fA-F]{64})${tab}([0-9]+)${tab}([0-9a-fA-F]{64})${tab}([0-9]+)${tab}([^${tab}]+)${tab}([^${tab}]+)${tab}([^${tab}]+)${tab}([^${tab}]+)${tab}([^${tab}]+)${tab}([^${tab}]+)${tab}([^${tab}]+)$"
    while IFS= read -r line || [ -n "$line" ]; do
        line_no=$((line_no + 1))
        case "$line" in
            ''|'#'*) continue ;;
        esac
        if [ "$active" = "$WAL_FORMAT_V3" ]; then
            if [[ ! "$line" =~ $re_v3 ]]; then
                die "invalid WAL archive manifest record at line $line_no: $manifest"
            fi
            f_source=${BASH_REMATCH[13]}
            f_id=${BASH_REMATCH[14]}
        else
            if [[ ! "$line" =~ $re ]]; then
                die "invalid WAL archive manifest record at line $line_no: $manifest"
            fi
            f_source=""
            f_id=""
        fi
        f_received=${BASH_REMATCH[1]}
        f_name=${BASH_REMATCH[2]}
        f_stored=${BASH_REMATCH[3]}
        f_psha=$(lower_hex "${BASH_REMATCH[4]}")
        f_pbytes=${BASH_REMATCH[5]}
        f_csha=$(lower_hex "${BASH_REMATCH[6]}")
        f_cbytes=${BASH_REMATCH[7]}
        f_enc=${BASH_REMATCH[8]}
        f_key=${BASH_REMATCH[9]}
        f_status=${BASH_REMATCH[10]}
        f_mac_alg=${BASH_REMATCH[11]}
        f_cmac=$(lower_hex "${BASH_REMATCH[12]}")
        if ! epoch=$(utc_to_epoch "$f_received"); then
            die "invalid received_at_utc timestamp '$f_received' in WAL archive manifest: $manifest"
        fi
        case "$f_name" in
            */*|.*|*$'\t'*|*$'\n'*) die "unsafe filename '$f_name' in WAL archive manifest: $manifest" ;;
        esac
        if ! is_valid_wal_name "$f_name"; then
            die "invalid filename '$f_name' in WAL archive manifest: $manifest"
        fi
        if [ "$f_stored" != "${f_name}.enc" ]; then
            die "stored_name '$f_stored' does not match expected '${f_name}.enc' for '$f_name': $manifest"
        fi
        case "$f_stored" in
            */*|.*) die "unsafe stored_name '$f_stored' in WAL archive manifest: $manifest" ;;
        esac
        if ! is_sha256_hex "$f_psha" || ! is_sha256_hex "$f_csha"; then
            die "invalid sha256 field in WAL archive manifest for '$f_name': $manifest"
        fi
        if [ "$f_pbytes" -lt 1 ] || [ "$f_cbytes" -lt 1 ]; then
            die "zero byte count in WAL archive manifest for '$f_name': $manifest"
        fi
        if [ "$f_enc" != "$ENC_MODE" ]; then
            die "unsupported encryption '$f_enc' in WAL archive manifest for '$f_name': $manifest"
        fi
        if [ "$f_key" != "$KEY_ID" ]; then
            die "invalid key_id '$f_key' in WAL archive manifest for '$f_name': $manifest"
        fi
        if [ "$f_status" != "$RECORD_STATUS" ]; then
            die "invalid status '$f_status' in WAL archive manifest for '$f_name': $manifest"
        fi
        if [ "$f_mac_alg" != "$MAC_ALG" ]; then
            die "missing/unsupported mac_alg '$f_mac_alg' in WAL archive manifest for '$f_name': $manifest"
        fi
        if ! is_mac_hex "$f_cmac"; then
            die "missing/invalid ciphertext_mac in WAL archive manifest for '$f_name': $manifest"
        fi
        if [ "$active" = "$WAL_FORMAT_V3" ]; then
            validate_mac_meta "$f_source" "$f_id" "WAL archive manifest '$f_name'"
        fi
        if [ -n "$seen_names" ] && grep -Fqx -- "$f_name" <<< "$seen_names"; then
            die "duplicate WAL archive manifest record for '$f_name': $manifest"
        fi
        seen_names="${seen_names}${f_name}"$'\n'
        W_NAME[W_COUNT]=$f_name
        W_STORED[W_COUNT]=$f_stored
        W_RECEIVED[W_COUNT]=$f_received
        W_REC_EPOCH[W_COUNT]=$epoch
        W_CSHA[W_COUNT]=$f_csha
        W_CBYTES[W_COUNT]=$f_cbytes
        W_LINE[W_COUNT]=$line
        W_COUNT=$((W_COUNT + 1))
        W_TOTAL_BYTES=$((W_TOTAL_BYTES + f_cbytes))
    done < "$manifest"
    if [ "$W_COUNT" -lt 1 ]; then
        die "WAL archive manifest has no records: $manifest"
    fi
}

load_wal_store() {
    local manifest="$WAL_ROOT/$WAL_MANIFEST"
    local entry base stored_list="" i
    if [ -e "$WAL_ROOT/$IMMUTABLE_MANIFEST" ] || [ -L "$WAL_ROOT/$IMMUTABLE_MANIFEST" ]; then
        die "immutable/offsite manifest found in WAL archive store ($WAL_ROOT/$IMMUTABLE_MANIFEST); immutable stores are operator-managed and never pruned by this tool"
    fi
    if [ -L "$manifest" ]; then
        die "WAL archive manifest is a symlink: $manifest"
    fi
    if [ ! -e "$manifest" ]; then
        die "WAL archive manifest is missing: $manifest"
    fi
    validate_mutable_regular_file "$manifest" "WAL archive manifest"
    parse_wal_manifest "$manifest"
    i=0
    while [ "$i" -lt "$W_COUNT" ]; do
        stored_list="${stored_list}${W_STORED[i]}"$'\n'
        i=$((i + 1))
    done
    while IFS= read -r entry; do
        [ -n "$entry" ] || continue
        base=$(basename "$entry")
        if [ -L "$entry" ]; then
            die "unexpected symlink in WAL archive directory: $entry"
        fi
        case "$base" in
            .prune-quarantine.*)
                die "leftover prune quarantine directory found in WAL archive store: $entry; inspect/recover manually before retrying"
                ;;
            "$IMMUTABLE_MANIFEST")
                die "immutable/offsite manifest found in WAL archive store: $entry (immutable stores are operator-managed and never pruned)"
                ;;
            "$WAL_MANIFEST") continue ;;
        esac
        if [ ! -f "$entry" ]; then
            die "unexpected non-regular entry in WAL archive directory: $entry"
        fi
        if [ -z "$stored_list" ] || ! grep -Fqx -- "$base" <<< "$stored_list"; then
            die "unaccounted file in WAL archive directory (not in $WAL_MANIFEST): $entry"
        fi
    done <<EOF
$(find "$WAL_ROOT" -mindepth 1 -maxdepth 1 -print 2>/dev/null | LC_ALL=C sort)
EOF
    i=0
    while [ "$i" -lt "$W_COUNT" ]; do
        local obj="$WAL_ROOT/${W_STORED[i]}"
        local actual_sha actual_bytes
        validate_mutable_regular_file "$obj" "WAL archive ciphertext object"
        actual_sha=$(sha256_file "$obj") || die "failed to hash encrypted WAL object: $obj"
        actual_sha=$(lower_hex "$actual_sha")
        if [ "$actual_sha" != "${W_CSHA[i]}" ]; then
            die "ciphertext sha256 mismatch for WAL entry '${W_NAME[i]}': manifest=${W_CSHA[i]} actual=$actual_sha"
        fi
        actual_bytes=$(bytes_of "$obj")
        if [ "$actual_bytes" != "${W_CBYTES[i]}" ]; then
            die "ciphertext bytes mismatch for WAL entry '${W_NAME[i]}': manifest=${W_CBYTES[i]} actual=$actual_bytes"
        fi
        i=$((i + 1))
    done
}

# --- Planning ---------------------------------------------------------------

load_protect_label_file() {
    local file=$1 line_no=0 line trimmed
    if [ -L "$file" ]; then
        die "--protect-labels file is a symlink (refusing): $file"
    fi
    if [ ! -e "$file" ] || [ ! -f "$file" ] || [ ! -r "$file" ]; then
        die "--protect-labels file is missing or not a regular readable file: $file"
    fi
    while IFS= read -r line || [ -n "$line" ]; do
        line_no=$((line_no + 1))
        trimmed=$(printf '%s' "$line" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
        case "$trimmed" in
            ''|'#'*) continue ;;
        esac
        if ! is_valid_label "$trimmed"; then
            die "invalid label '$trimmed' in --protect-labels file at line $line_no: $file"
        fi
        PROTECT_LABELS[PROTECT_LABEL_COUNT]=$trimmed
        PROTECT_LABEL_COUNT=$((PROTECT_LABEL_COUNT + 1))
    done < "$file"
}

label_in_protect_list() {
    local want=$1 i=0
    while [ "$i" -lt "$PROTECT_LABEL_COUNT" ]; do
        if [ "${PROTECT_LABELS[i]}" = "$want" ]; then
            return 0
        fi
        i=$((i + 1))
    done
    return 1
}

plan_basebackups() {
    local i j best used=" " age
    local keep_count=0 prune_count=0 plan_bytes=0
    # Deterministic order: recorded_epoch desc, then label desc (LC_ALL=C).
    local r=0
    while [ "$r" -lt "$B_COUNT" ]; do
        best=-1
        i=0
        while [ "$i" -lt "$B_COUNT" ]; do
            case "$used" in
                *" $i "*) ;;
                *)
                    if [ "$best" -eq -1 ]; then
                        best=$i
                    elif [ "${B_EPOCH[i]}" -gt "${B_EPOCH[best]}" ]; then
                        best=$i
                    elif [ "${B_EPOCH[i]}" -eq "${B_EPOCH[best]}" ] && [[ "${B_LABEL[i]}" > "${B_LABEL[best]}" ]]; then
                        best=$i
                    fi
                    ;;
            esac
            i=$((i + 1))
        done
        if [ "$best" -eq -1 ]; then
            die "internal error: failed to rank basebackup labels"
        fi
        used="${used}${best} "
        B_RANK[best]=$r
        r=$((r + 1))
    done
    i=0
    while [ "$i" -lt "$B_COUNT" ]; do
        B_KEEP[i]=0
        B_ACTION[i]=prune
        B_RESULT[i]=planned
        B_REASON[i]=""
        if [ "${B_RANK[i]}" -lt "$KEEP_LAST" ]; then
            B_KEEP[i]=1
            B_ACTION[i]=keep
            B_REASON[i]="keep-last"
        elif label_in_protect_list "${B_LABEL[i]}"; then
            B_KEEP[i]=1
            B_ACTION[i]=keep
            B_REASON[i]="protect-label"
        elif [ -n "$MAX_AGE_SECONDS" ]; then
            if [ "${B_EPOCH[i]}" -gt "$NOW_EPOCH" ]; then
                B_KEEP[i]=1
                B_ACTION[i]=keep
                B_REASON[i]="future-recorded-at-kept"
                warn "basebackup '${B_LABEL[i]}' recorded_at_utc is in the future relative to now; keeping conservatively"
            else
                age=$((NOW_EPOCH - B_EPOCH[i]))
                if [ "$age" -gt "$MAX_AGE_SECONDS" ]; then
                    B_KEEP[i]=0
                    B_ACTION[i]=prune
                    B_REASON[i]="older-than-max-age"
                else
                    B_KEEP[i]=1
                    B_ACTION[i]=keep
                    B_REASON[i]="within-max-age"
                fi
            fi
        else
            B_KEEP[i]=0
            B_ACTION[i]=prune
            B_REASON[i]="beyond-keep-last"
        fi
        i=$((i + 1))
    done
    # Warn once for protect labels that were not observed in the store.
    j=0
    while [ "$j" -lt "$PROTECT_LABEL_COUNT" ]; do
        local found=0
        i=0
        while [ "$i" -lt "$B_COUNT" ]; do
            if [ "${B_LABEL[i]}" = "${PROTECT_LABELS[j]}" ]; then
                found=1
                break
            fi
            i=$((i + 1))
        done
        if [ "$found" -eq 0 ]; then
            warn "protected label '${PROTECT_LABELS[j]}' is not present in $BASE_ROOT"
        fi
        j=$((j + 1))
    done
    # Compute counts, bytes and oldest retained boundary.
    OLDEST_RETAINED_LABEL=""
    OLDEST_RETAINED_RECORDED=""
    OLDEST_RETAINED_EPOCH=""
    i=0
    while [ "$i" -lt "$B_COUNT" ]; do
        if [ "${B_KEEP[i]}" -eq 1 ]; then
            keep_count=$((keep_count + 1))
            B_RESULT[i]=retained
            if [ -z "$OLDEST_RETAINED_EPOCH" ] || [ "${B_EPOCH[i]}" -lt "$OLDEST_RETAINED_EPOCH" ] || { [ "${B_EPOCH[i]}" -eq "$OLDEST_RETAINED_EPOCH" ] && [[ "${B_LABEL[i]}" < "$OLDEST_RETAINED_LABEL" ]]; }; then
                OLDEST_RETAINED_EPOCH=${B_EPOCH[i]}
                OLDEST_RETAINED_RECORDED=${B_RECORDED[i]}
                OLDEST_RETAINED_LABEL=${B_LABEL[i]}
            fi
        else
            prune_count=$((prune_count + 1))
            plan_bytes=$((plan_bytes + B_CBYTES[i]))
        fi
        i=$((i + 1))
    done
    if [ "$keep_count" -lt 1 ]; then
        die "internal error: no basebackup retained"
    fi
    B_KEEP_COUNT=$keep_count
    B_PRUNE_COUNT=$prune_count
    B_PLAN_BYTES=$plan_bytes
}

plan_wal() {
    local i j boundary name keep reason
    local prune_count=0 keep_count=0 plan_bytes=0
    local protected_segments=""
    if [ -z "$OLDEST_RETAINED_EPOCH" ]; then
        die "cannot compute WAL restore boundary: no retained basebackup (supply --basebackup-dir)"
    fi
    boundary=$((OLDEST_RETAINED_EPOCH - WAL_SAFETY_MARGIN))
    if [ "$boundary" -lt 0 ]; then
        boundary=0
    fi
    if [ -n "$WAL_PROTECT_SINCE_EPOCH" ] && [ "$WAL_PROTECT_SINCE_EPOCH" -lt "$boundary" ]; then
        boundary=$WAL_PROTECT_SINCE_EPOCH
    fi
    W_BOUNDARY_EPOCH=$boundary
    # Latest .backup history file by received epoch (keep all ties).
    W_LATEST_BACKUP_EPOCH=-1
    i=0
    while [ "$i" -lt "$W_COUNT" ]; do
        name=${W_NAME[i]}
        case "$name" in
            *.backup)
                if [ "${W_REC_EPOCH[i]}" -gt "$W_LATEST_BACKUP_EPOCH" ]; then
                    W_LATEST_BACKUP_EPOCH=${W_REC_EPOCH[i]}
                fi
                ;;
        esac
        i=$((i + 1))
    done
    i=0
    while [ "$i" -lt "$W_COUNT" ]; do
        name=${W_NAME[i]}
        keep=0
        reason=""
        case "$name" in
            *.history)
                keep=1
                reason="timeline-history-protected"
                ;;
        esac
        if [ "$keep" -eq 0 ] && [ "${W_REC_EPOCH[i]}" -ge "$boundary" ]; then
            keep=1
            reason="within-restore-window"
        fi
        if [ "$keep" -eq 0 ]; then
            case "$name" in
                *.backup)
                    if [ "${W_REC_EPOCH[i]}" -eq "$W_LATEST_BACKUP_EPOCH" ]; then
                        keep=1
                        reason="latest-backup-history-protected"
                    fi
                    ;;
            esac
        fi
        if [ "$keep" -eq 0 ]; then
            reason="older-than-restore-boundary"
        fi
        if [ "$keep" -eq 1 ]; then
            W_KEEP[i]=1
            W_ACTION[i]=keep
            W_RESULT[i]=retained
            W_REASON[i]=$reason
            protected_segments="${protected_segments}${name}"$'\n'
        else
            W_KEEP[i]=0
            W_ACTION[i]=prune
            W_RESULT[i]=planned
            W_REASON[i]=$reason
        fi
        i=$((i + 1))
    done
    # Protect .pgrc parts associated with a kept WAL segment even if archived
    # before the boundary.
    i=0
    while [ "$i" -lt "$W_COUNT" ]; do
        if [ "${W_ACTION[i]}" = "prune" ]; then
            name=${W_NAME[i]}
            case "$name" in
                *.pgrc)
                    # First 24 chars of validated <24hex>.<8hex>.pgrc are the WAL segment name.
                    local prefix=${name:0:24}
                    if [ -n "$protected_segments" ] && grep -Fqx -- "$prefix" <<< "$protected_segments"; then
                        W_KEEP[i]=1
                        W_ACTION[i]=keep
                        W_RESULT[i]=retained
                        W_REASON[i]="pgrc-for-kept-segment"
                    fi
                    ;;
            esac
        fi
        i=$((i + 1))
    done
    i=0
    while [ "$i" -lt "$W_COUNT" ]; do
        if [ "${W_KEEP[i]}" -eq 1 ]; then
            keep_count=$((keep_count + 1))
        else
            prune_count=$((prune_count + 1))
            plan_bytes=$((plan_bytes + W_CBYTES[i]))
        fi
        i=$((i + 1))
    done
    if [ "$W_COUNT" -gt 0 ] && [ "$prune_count" -eq "$W_COUNT" ]; then
        die "refusing to prune all WAL archive entries ($W_COUNT): no WAL entry is inside the restore window boundary (oldest retained basebackup recorded_at_utc=$OLDEST_RETAINED_RECORDED epoch=$OLDEST_RETAINED_EPOCH margin=${WAL_SAFETY_MARGIN}s boundary_epoch=$boundary); inspect archive/recovery window instead"
    fi
    W_KEEP_COUNT=$keep_count
    W_PRUNE_COUNT=$prune_count
    W_PLAN_BYTES=$plan_bytes
}

print_plan() {
    local i
    i=0
    while [ "$i" -lt "$B_COUNT" ]; do
        info "basebackup label=${B_LABEL[i]} recorded_at=${B_RECORDED[i]} bytes=${B_CBYTES[i]} action=${B_ACTION[i]} reason=${B_REASON[i]}"
        i=$((i + 1))
    done
    if [ -n "$WAL_ROOT" ]; then
        local boundary_utc
        boundary_utc=$(epoch_to_utc "$W_BOUNDARY_EPOCH" 2>/dev/null || true)
        info "wal-boundary epoch=${W_BOUNDARY_EPOCH} utc=${boundary_utc:-unknown} oldest_retained_label=${OLDEST_RETAINED_LABEL} oldest_retained_recorded_at=${OLDEST_RETAINED_RECORDED} safety_margin_seconds=${WAL_SAFETY_MARGIN}"
        i=0
        while [ "$i" -lt "$W_COUNT" ]; do
            info "wal filename=${W_NAME[i]} received_at=${W_RECEIVED[i]} bytes=${W_CBYTES[i]} action=${W_ACTION[i]} reason=${W_REASON[i]}"
            i=$((i + 1))
        done
    fi
}

# --- Apply ------------------------------------------------------------------

# shellcheck disable=SC2329
rollback_changes() {
    local i failed=0 label stored
    set +e
    if [ -n "$WAL_TMP" ] && [ -e "$WAL_TMP" ]; then
        rm -f -- "$WAL_TMP" || failed=1
        WAL_TMP=""
    fi
    if [ -n "$WAL_Q" ] && [ -e "$WAL_Q" ]; then
        if [ "$WAL_MANIFEST_REPLACED" -eq 1 ] && [ -f "$WAL_Q/.manifest.orig" ]; then
            if mv -f -- "$WAL_Q/.manifest.orig" "$WAL_ROOT/$WAL_MANIFEST"; then
                fsync_path "$WAL_ROOT" >/dev/null 2>&1 || true
            else
                failed=1
            fi
        fi
        i=0
        while [ "$i" -lt "$W_COUNT" ]; do
            if [ "${W_ACTION[i]:-keep}" = "prune" ]; then
                stored=${W_STORED[i]}
                if [ -e "$WAL_Q/$stored" ] || [ -L "$WAL_Q/$stored" ]; then
                    if ! mv -- "$WAL_Q/$stored" "$WAL_ROOT/$stored"; then
                        failed=1
                    fi
                fi
            fi
            i=$((i + 1))
        done
        if [ "$failed" -eq 0 ]; then
            rm -rf -- "$WAL_Q" 2>/dev/null || failed=1
        fi
    fi
    if [ -n "$BASE_Q" ] && [ -e "$BASE_Q" ]; then
        i=0
        while [ "$i" -lt "$B_COUNT" ]; do
            if [ "${B_ACTION[i]:-keep}" = "prune" ]; then
                label=${B_LABEL[i]}
                if [ -e "$BASE_Q/$label" ] || [ -L "$BASE_Q/$label" ]; then
                    if ! mv -- "$BASE_Q/$label" "$BASE_ROOT/$label"; then
                        failed=1
                    fi
                fi
            fi
            i=$((i + 1))
        done
        if [ "$failed" -eq 0 ]; then
            rm -rf -- "$BASE_Q" 2>/dev/null || failed=1
        fi
    fi
    if [ "$failed" -ne 0 ]; then
        printf '%s: warning: rollback incomplete; inspect quarantine directories under %s and %s\n' "$SCRIPT_NAME" "$BASE_ROOT" "$WAL_ROOT" >&2
    else
        fsync_path "$BASE_ROOT" >/dev/null 2>&1 || true
        if [ -n "$WAL_ROOT" ]; then
            fsync_path "$WAL_ROOT" >/dev/null 2>&1 || true
        fi
    fi
    ROLLBACK_NEEDED=0
    WAL_MANIFEST_REPLACED=0
}

# shellcheck disable=SC2329
cleanup() {
    local status=$?
    trap - EXIT INT TERM
    set +e
    if [ "${ROLLBACK_NEEDED:-0}" -eq 1 ] && [ "${COMMIT_STARTED:-0}" -eq 0 ]; then
        rollback_changes
    fi
    exit "$status"
}

apply_changes() {
    local i label stored
    if [ "$B_PRUNE_COUNT" -eq 0 ] && [ "$W_PRUNE_COUNT" -eq 0 ]; then
        info "apply: no deletions selected (nothing to do)"
        return 0
    fi
    if [ ! -w "$BASE_ROOT" ]; then
        die "basebackup store is not writable: $BASE_ROOT"
    fi
    if [ -n "$WAL_ROOT" ] && [ ! -w "$WAL_ROOT" ]; then
        die "WAL archive store is not writable: $WAL_ROOT"
    fi
    # Verify selected paths are still regular/dir non-symlink before mutation.
    i=0
    while [ "$i" -lt "$B_COUNT" ]; do
        if [ "${B_ACTION[i]}" = "prune" ]; then
            label=${B_LABEL[i]}
            if [ -L "$BASE_ROOT/$label" ] || [ ! -d "$BASE_ROOT/$label" ]; then
                die "selected basebackup label directory changed or is a symlink: $BASE_ROOT/$label"
            fi
            if [ ! -w "$BASE_ROOT/$label" ]; then
                die "selected basebackup label directory is not writable: $BASE_ROOT/$label"
            fi
        fi
        i=$((i + 1))
    done
    if [ -n "$WAL_ROOT" ]; then
        i=0
        while [ "$i" -lt "$W_COUNT" ]; do
            if [ "${W_ACTION[i]}" = "prune" ]; then
                stored=${W_STORED[i]}
                if [ -L "$WAL_ROOT/$stored" ] || [ ! -f "$WAL_ROOT/$stored" ]; then
                    die "selected WAL archive object changed or is a symlink: $WAL_ROOT/$stored"
                fi
            fi
            i=$((i + 1))
        done
    fi
    ROLLBACK_NEEDED=1
    # Stage basebackup label directories into quarantine (atomic rename).
    if [ "$B_PRUNE_COUNT" -gt 0 ]; then
        BASE_Q=$(mktemp -d "$BASE_ROOT/.prune-quarantine.XXXXXX") || die "cannot create basebackup quarantine directory in: $BASE_ROOT"
        i=0
        while [ "$i" -lt "$B_COUNT" ]; do
            if [ "${B_ACTION[i]}" = "prune" ]; then
                label=${B_LABEL[i]}
                if [ -e "$BASE_Q/$label" ] || [ -L "$BASE_Q/$label" ]; then
                    die "quarantine target already exists: $BASE_Q/$label"
                fi
                mv -- "$BASE_ROOT/$label" "$BASE_Q/$label" || die "failed to quarantine basebackup label '$label'"
            fi
            i=$((i + 1))
        done
        fsync_path "$BASE_ROOT" || die "failed to fsync basebackup store after quarantine renames"
    fi
    # Stage WAL objects and atomically rewrite manifest with kept records.
    if [ -n "$WAL_ROOT" ] && [ "$W_PRUNE_COUNT" -gt 0 ]; then
        WAL_Q=$(mktemp -d "$WAL_ROOT/.prune-quarantine.XXXXXX") || die "cannot create WAL quarantine directory in: $WAL_ROOT"
        cp -- "$WAL_ROOT/$WAL_MANIFEST" "$WAL_Q/.manifest.orig" || die "failed to save original WAL manifest for rollback"
        i=0
        while [ "$i" -lt "$W_COUNT" ]; do
            if [ "${W_ACTION[i]}" = "prune" ]; then
                stored=${W_STORED[i]}
                if [ -e "$WAL_Q/$stored" ] || [ -L "$WAL_Q/$stored" ]; then
                    die "quarantine target already exists: $WAL_Q/$stored"
                fi
                mv -- "$WAL_ROOT/$stored" "$WAL_Q/$stored" || die "failed to quarantine WAL object '$stored'"
            fi
            i=$((i + 1))
        done
        WAL_TMP=$(mktemp "$WAL_ROOT/.wal-archive-manifest.tsv.prune.XXXXXX") || die "cannot create temporary WAL manifest in: $WAL_ROOT"
        chmod 600 "$WAL_TMP" 2>/dev/null || die "cannot chmod temporary WAL manifest: $WAL_TMP"
        {
            printf '# format=%s\n' "$W_FORMAT_ACTIVE"
            if [ "$W_FORMAT_ACTIVE" = "$WAL_FORMAT_V3" ]; then
                printf '# received_at_utc\tfilename\tstored_name\tplaintext_sha256\tplaintext_bytes\tciphertext_sha256\tciphertext_bytes\tencryption\tkey_id\tstatus\tmac_alg\tciphertext_mac\tmac_key_source\tmac_key_id\n'
            else
                printf '# received_at_utc\tfilename\tstored_name\tplaintext_sha256\tplaintext_bytes\tciphertext_sha256\tciphertext_bytes\tencryption\tkey_id\tstatus\tmac_alg\tciphertext_mac\n'
            fi
            i=0
            while [ "$i" -lt "$W_COUNT" ]; do
                if [ "${W_KEEP[i]}" -eq 1 ]; then
                    printf '%s\n' "${W_LINE[i]}"
                fi
                i=$((i + 1))
            done
        } > "$WAL_TMP" || die "failed to write new WAL manifest: $WAL_TMP"
        fsync_path "$WAL_TMP" || die "failed to fsync new WAL manifest: $WAL_TMP"
        mv -f -- "$WAL_TMP" "$WAL_ROOT/$WAL_MANIFEST" || die "failed to publish new WAL manifest"
        WAL_TMP=""
        WAL_MANIFEST_REPLACED=1
        fsync_path "$WAL_ROOT" || die "failed to fsync WAL archive store after manifest publish"
    fi
    # Commit: quarantine deletion is the point of no return.
    COMMIT_STARTED=1
    i=0
    while [ "$i" -lt "$B_COUNT" ]; do
        if [ "${B_ACTION[i]}" = "prune" ]; then
            B_RESULT[i]=pruned
        fi
        i=$((i + 1))
    done
    i=0
    while [ "$i" -lt "$W_COUNT" ]; do
        if [ "${W_ACTION[i]}" = "prune" ]; then
            W_RESULT[i]=pruned
        fi
        i=$((i + 1))
    done
    if [ -n "$BASE_Q" ]; then
        if [ -L "$BASE_Q" ] || [ ! -d "$BASE_Q" ]; then
            die "basebackup quarantine directory unexpectedly missing or non-directory: $BASE_Q"
        fi
        rm -rf -- "$BASE_Q" || die "failed to delete basebackup quarantine: $BASE_Q"
        BASE_Q=""
        fsync_path "$BASE_ROOT" || die "failed to fsync basebackup store after quarantine cleanup"
    fi
    if [ -n "$WAL_Q" ]; then
        if [ -L "$WAL_Q" ] || [ ! -d "$WAL_Q" ]; then
            die "WAL quarantine directory unexpectedly missing or non-directory: $WAL_Q"
        fi
        rm -rf -- "$WAL_Q" || die "failed to delete WAL quarantine: $WAL_Q"
        WAL_Q=""
        fsync_path "$WAL_ROOT" || die "failed to fsync WAL archive store after quarantine cleanup"
    fi
    B_PRUNED_COUNT=$B_PRUNE_COUNT
    B_PRUNED_BYTES=$B_PLAN_BYTES
    W_PRUNED_COUNT=$W_PRUNE_COUNT
    W_PRUNED_BYTES=$W_PLAN_BYTES
    COMMIT_STARTED=0
    ROLLBACK_NEEDED=0
    WAL_MANIFEST_REPLACED=0
}

# --- Argument parsing -------------------------------------------------------

trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

while [ "$#" -gt 0 ]; do
    case "$1" in
        --basebackup-dir)
            need_value "$1" "$#" "${2:-}"
            [ "$BASE_DIR_SET" -eq 0 ] || usage_error "duplicate --basebackup-dir option"
            BASE_DIR=$2
            BASE_DIR_SET=1
            shift 2
            ;;
        --basebackup-dir=*)
            [ "$BASE_DIR_SET" -eq 0 ] || usage_error "duplicate --basebackup-dir option"
            BASE_DIR=${1#*=}
            [ -n "$BASE_DIR" ] || usage_error "option --basebackup-dir requires a non-empty value"
            BASE_DIR_SET=1
            shift
            ;;
        --wal-archive-dir)
            need_value "$1" "$#" "${2:-}"
            [ "$WAL_DIR_SET" -eq 0 ] || usage_error "duplicate --wal-archive-dir option"
            WAL_DIR=$2
            WAL_DIR_SET=1
            shift 2
            ;;
        --wal-archive-dir=*)
            [ "$WAL_DIR_SET" -eq 0 ] || usage_error "duplicate --wal-archive-dir option"
            WAL_DIR=${1#*=}
            [ -n "$WAL_DIR" ] || usage_error "option --wal-archive-dir requires a non-empty value"
            WAL_DIR_SET=1
            shift
            ;;
        --keep-last)
            need_value "$1" "$#" "${2:-}"
            [ "$KEEP_LAST_SET" -eq 0 ] || usage_error "duplicate --keep-last option"
            KEEP_LAST=$2
            KEEP_LAST_SET=1
            shift 2
            ;;
        --keep-last=*)
            [ "$KEEP_LAST_SET" -eq 0 ] || usage_error "duplicate --keep-last option"
            KEEP_LAST=${1#*=}
            KEEP_LAST_SET=1
            shift
            ;;
        --max-age-seconds)
            need_value "$1" "$#" "${2:-}"
            [ "$MAX_AGE_SET" -eq 0 ] || usage_error "duplicate --max-age-seconds option"
            MAX_AGE_SECONDS=$2
            MAX_AGE_SET=1
            shift 2
            ;;
        --max-age-seconds=*)
            [ "$MAX_AGE_SET" -eq 0 ] || usage_error "duplicate --max-age-seconds option"
            MAX_AGE_SECONDS=${1#*=}
            MAX_AGE_SET=1
            shift
            ;;
        --protect-label)
            need_value "$1" "$#" "${2:-}"
            if ! is_valid_label "$2"; then
                usage_error "invalid --protect-label '$2' (expected [A-Za-z0-9][A-Za-z0-9._-]{0,127})"
            fi
            PROTECT_LABELS[PROTECT_LABEL_COUNT]=$2
            PROTECT_LABEL_COUNT=$((PROTECT_LABEL_COUNT + 1))
            shift 2
            ;;
        --protect-label=*)
            val=${1#*=}
            if ! is_valid_label "$val"; then
                usage_error "invalid --protect-label '$val' (expected [A-Za-z0-9][A-Za-z0-9._-]{0,127})"
            fi
            PROTECT_LABELS[PROTECT_LABEL_COUNT]=$val
            PROTECT_LABEL_COUNT=$((PROTECT_LABEL_COUNT + 1))
            shift
            ;;
        --protect-labels)
            need_value "$1" "$#" "${2:-}"
            PROTECT_LABELS_FILES[PROTECT_LABELS_FILE_COUNT]=$2
            PROTECT_LABELS_FILE_COUNT=$((PROTECT_LABELS_FILE_COUNT + 1))
            shift 2
            ;;
        --protect-labels=*)
            val=${1#*=}
            [ -n "$val" ] || usage_error "option --protect-labels requires a non-empty value"
            PROTECT_LABELS_FILES[PROTECT_LABELS_FILE_COUNT]=$val
            PROTECT_LABELS_FILE_COUNT=$((PROTECT_LABELS_FILE_COUNT + 1))
            shift
            ;;
        --wal-safety-margin-seconds)
            need_value "$1" "$#" "${2:-}"
            [ "$WAL_SAFETY_MARGIN_SET" -eq 0 ] || usage_error "duplicate --wal-safety-margin-seconds option"
            WAL_SAFETY_MARGIN=$2
            WAL_SAFETY_MARGIN_SET=1
            shift 2
            ;;
        --wal-safety-margin-seconds=*)
            [ "$WAL_SAFETY_MARGIN_SET" -eq 0 ] || usage_error "duplicate --wal-safety-margin-seconds option"
            WAL_SAFETY_MARGIN=${1#*=}
            WAL_SAFETY_MARGIN_SET=1
            shift
            ;;
        --wal-protect-since-time)
            need_value "$1" "$#" "${2:-}"
            [ "$WAL_PROTECT_SINCE_SET" -eq 0 ] || usage_error "duplicate --wal-protect-since-time option"
            WAL_PROTECT_SINCE_TIME=$2
            WAL_PROTECT_SINCE_SET=1
            shift 2
            ;;
        --wal-protect-since-time=*)
            [ "$WAL_PROTECT_SINCE_SET" -eq 0 ] || usage_error "duplicate --wal-protect-since-time option"
            WAL_PROTECT_SINCE_TIME=${1#*=}
            WAL_PROTECT_SINCE_SET=1
            shift
            ;;
        --now-epoch)
            need_value "$1" "$#" "${2:-}"
            [ "$NOW_EPOCH_ARG_SET" -eq 0 ] || usage_error "duplicate --now-epoch option"
            NOW_EPOCH=$2
            NOW_EPOCH_ARG_SET=1
            shift 2
            ;;
        --now-epoch=*)
            [ "$NOW_EPOCH_ARG_SET" -eq 0 ] || usage_error "duplicate --now-epoch option"
            NOW_EPOCH=${1#*=}
            NOW_EPOCH_ARG_SET=1
            shift
            ;;
        --check)
            CHECK_FLAG=1
            shift
            ;;
        --dry-run)
            DRY_RUN_FLAG=1
            shift
            ;;
        --apply)
            APPLY=1
            shift
            ;;
        --confirm-retention)
            CONFIRM_RETENTION=1
            shift
            ;;
        --report-json)
            need_value "$1" "$#" "${2:-}"
            [ "$REPORT_JSON_SET" -eq 0 ] || usage_error "duplicate --report-json option"
            REPORT_JSON=$2
            REPORT_JSON_SET=1
            shift 2
            ;;
        --report-json=*)
            [ "$REPORT_JSON_SET" -eq 0 ] || usage_error "duplicate --report-json option"
            REPORT_JSON=${1#*=}
            [ -n "$REPORT_JSON" ] || usage_error "option --report-json requires a non-empty value"
            REPORT_JSON_SET=1
            shift
            ;;
        --offsite-dir|--offsite-dir=*)
            usage_error "offsite/immutable stores are operator-managed and never pruned by this tool (--offsite-dir is not accepted; retention scope is local mutable stores only)"
            ;;
        --offsite-prune|--offsite-immutable|--offsite-chattr|--wal-offsite-dir|--wal-offsite-dir=*|--wal-offsite-prune)
            usage_error "offsite/immutable retention is operator-managed and never modified by this tool (local mutable stores only)"
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        --)
            shift
            if [ "$#" -gt 0 ]; then
                usage_error "unexpected positional argument: $1"
            fi
            ;;
        -*)
            usage_error "unknown option: $1"
            ;;
        *)
            usage_error "unexpected positional argument: $1"
            ;;
    esac
done

# --- Validate options -------------------------------------------------------

if [ "$APPLY" -eq 1 ] && [ "$CHECK_FLAG" -eq 1 ]; then
    usage_error "--apply is incompatible with --check"
fi
if [ "$APPLY" -eq 1 ] && [ "$DRY_RUN_FLAG" -eq 1 ]; then
    usage_error "--apply is incompatible with --dry-run"
fi
if [ "$CHECK_FLAG" -eq 1 ] && [ "$DRY_RUN_FLAG" -eq 1 ]; then
    usage_error "--check and --dry-run are mutually exclusive"
fi
if [ "$APPLY" -eq 1 ] && [ "$CONFIRM_RETENTION" -ne 1 ]; then
    usage_error "--apply requires --confirm-retention (explicit destructive guard; no mutation performed)"
fi
if [ "$APPLY" -ne 1 ] && [ "$CONFIRM_RETENTION" -eq 1 ]; then
    usage_error "--confirm-retention requires --apply"
fi

if ! KEEP_LAST=$(normalize_uint "$KEEP_LAST"); then
    usage_error "--keep-last must be a non-negative integer"
fi
if [ "$KEEP_LAST" -lt 1 ]; then
    usage_error "--keep-last must be >= 1 (the newest basebackup is always protected)"
fi
if [ "$MAX_AGE_SET" -eq 1 ]; then
    if ! MAX_AGE_SECONDS=$(normalize_uint "$MAX_AGE_SECONDS"); then
        usage_error "--max-age-seconds must be a non-negative integer"
    fi
fi
if ! WAL_SAFETY_MARGIN=$(normalize_uint "$WAL_SAFETY_MARGIN"); then
    usage_error "--wal-safety-margin-seconds must be a non-negative integer"
fi
if [ "$WAL_PROTECT_SINCE_SET" -eq 1 ]; then
    if ! WAL_PROTECT_SINCE_EPOCH=$(utc_to_epoch "$WAL_PROTECT_SINCE_TIME"); then
        usage_error "--wal-protect-since-time must be a UTC timestamp YYYY-MM-DDTHH:MM:SSZ"
    fi
fi
if [ "$NOW_EPOCH_ARG_SET" -eq 1 ]; then
    if ! NOW_EPOCH=$(normalize_uint "$NOW_EPOCH"); then
        usage_error "--now-epoch must be a non-negative integer"
    fi
else
    NOW_EPOCH=${PRUNE_NOW_EPOCH:-}
    if [ -n "$NOW_EPOCH" ]; then
        if ! NOW_EPOCH=$(normalize_uint "$NOW_EPOCH"); then
            usage_error "PRUNE_NOW_EPOCH must be a non-negative integer"
        fi
    else
        NOW_EPOCH=$(date +%s)
        case "$NOW_EPOCH" in
            ''|*[!0-9]*) die "cannot determine current epoch time" ;;
        esac
    fi
fi

if [ "$BASE_DIR_SET" -eq 1 ] && [ -z "$BASE_DIR" ]; then
    usage_error "--basebackup-dir requires a non-empty value"
fi
if [ "$WAL_DIR_SET" -eq 1 ] && [ -z "$WAL_DIR" ]; then
    usage_error "--wal-archive-dir requires a non-empty value"
fi
if [ "$BASE_DIR_SET" -eq 0 ] && [ "$WAL_DIR_SET" -eq 0 ]; then
    usage_error "at least one of --basebackup-dir or --wal-archive-dir is required"
fi
if [ "$WAL_DIR_SET" -eq 1 ] && [ "$BASE_DIR_SET" -eq 0 ]; then
    die "WAL archive pruning requires --basebackup-dir: refusing WAL-only prune because no retained basebackup defines the recovery window (supply --basebackup-dir; --max-age-seconds only rounds basebackup candidates)"
fi

if [ "$APPLY" -eq 1 ]; then
    MODE=apply
    REPORT_STATUS=applied
elif [ "$CHECK_FLAG" -eq 1 ]; then
    MODE=check
    REPORT_STATUS=planned
else
    MODE=dry-run
    REPORT_STATUS=planned
fi

# Load protect label files before planning.
i=0
while [ "$i" -lt "$PROTECT_LABELS_FILE_COUNT" ]; do
    load_protect_label_file "${PROTECT_LABELS_FILES[i]}"
    i=$((i + 1))
done

# Resolve roots and validate report path containment.
if [ "$BASE_DIR_SET" -eq 1 ]; then
    BASE_ROOT=$(resolve_store_root "$BASE_DIR" "basebackup directory")
fi
if [ "$WAL_DIR_SET" -eq 1 ]; then
    WAL_ROOT=$(resolve_store_root "$WAL_DIR" "WAL archive directory")
fi
if [ -n "$BASE_ROOT" ] && [ -n "$WAL_ROOT" ]; then
    if [ "$BASE_ROOT" = "$WAL_ROOT" ]; then
        die "basebackup directory and WAL archive directory must differ: $BASE_ROOT"
    fi
    if is_under_dir "$WAL_ROOT" "$BASE_ROOT" || is_under_dir "$BASE_ROOT" "$WAL_ROOT"; then
        die "basebackup directory and WAL archive directory must not be nested: base=$BASE_ROOT wal=$WAL_ROOT"
    fi
fi
if [ "$REPORT_JSON_SET" -eq 1 ]; then
    validate_report_path "$REPORT_JSON"
    REPORT_READY=1
fi

warn "retention scope is local mutable stores only; immutable/offsite manifests, mode-0444/chattr objects, cloud WORM and remote transports are never modified (operator-managed)"

# --- Load + validate stores + plan -----------------------------------------

if [ -n "$BASE_ROOT" ]; then
    load_basebackup_store
    plan_basebackups
fi
if [ -n "$WAL_ROOT" ]; then
    if [ -z "$OLDEST_RETAINED_EPOCH" ]; then
        die "cannot compute WAL restore boundary: no retained basebackup defines the recovery window"
    fi
    load_wal_store
    plan_wal
fi

print_plan

if [ "$APPLY" -eq 0 ]; then
    if ! write_report "$REPORT_STATUS"; then
        die "failed to write --report-json report: $REPORT_JSON"
    fi
    if [ "$MODE" = "check" ]; then
        info "CHECK_OK basebackups=${B_COUNT} basebackup_keep=${B_KEEP_COUNT} basebackup_prune=${B_PRUNE_COUNT} basebackup_bytes_prune=${B_PLAN_BYTES} wal_entries=${W_COUNT} wal_keep=${W_KEEP_COUNT} wal_prune=${W_PRUNE_COUNT} wal_bytes_prune=${W_PLAN_BYTES} report=${REPORT_JSON:-none} (no store mutation; local mutable stores only)"
    else
        info "DRY_RUN basebackups=${B_COUNT} basebackup_keep=${B_KEEP_COUNT} basebackup_prune=${B_PRUNE_COUNT} basebackup_bytes_prune=${B_PLAN_BYTES} wal_entries=${W_COUNT} wal_keep=${W_KEEP_COUNT} wal_prune=${W_PRUNE_COUNT} wal_bytes_prune=${W_PLAN_BYTES} report=${REPORT_JSON:-none} (no store mutation; pass --apply --confirm-retention to execute; local mutable stores only)"
    fi
    exit 0
fi

# Apply mode.
if ! write_report planned; then
    die "failed to write --report-json report before apply: $REPORT_JSON"
fi
if ! apply_changes; then
    die "apply failed; see warnings/errors and quarantine state"
fi
if ! write_report applied; then
    die "failed to write --report-json report after apply: $REPORT_JSON"
fi
info "PRUNE_APPLIED basebackups=${B_COUNT} basebackup_keep=${B_KEEP_COUNT} basebackup_prune=${B_PRUNE_COUNT} basebackup_pruned=${B_PRUNED_COUNT} basebackup_bytes_pruned=${B_PRUNED_BYTES} wal_entries=${W_COUNT} wal_keep=${W_KEEP_COUNT} wal_prune=${W_PRUNE_COUNT} wal_pruned=${W_PRUNED_COUNT} wal_bytes_pruned=${W_PRUNED_BYTES} report=${REPORT_JSON:-none} (local mutable stores only)"
exit 0
