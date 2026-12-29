#!/usr/bin/env bash
# Shared helpers for the W243 offsite/WORM provider contract scripts:
#   scripts/ops/offsite_worm.sh
#   scripts/ops/offsite_worm_local_provider.sh
#   scripts/ops/test_offsite_worm_fixture_provider.sh
#
# Sourced by those scripts. When executed directly it only supports --help.
# Compatible with bash 3.2+ (macOS) and newer Linux bash.
# shellcheck shell=bash
# shellcheck disable=SC2034,SC2094

if [ "${BASH_SOURCE[0]:-}" = "$0" ]; then
    case "${1:-}" in
        -h|--help)
            cat <<'EOF'
Usage: offsite_worm_lib.sh --help

Shared shell helper library for the offsite/WORM provider contract scripts.
It is sourced by scripts/ops/offsite_worm.sh,
scripts/ops/offsite_worm_local_provider.sh, and
scripts/ops/test_offsite_worm_fixture_provider.sh; it is not a CLI.
EOF
            exit 0
            ;;
        *)
            printf '%s: error: this is a sourced helper library; use --help\n' "$(basename "$0")" >&2
            exit 2
            ;;
    esac
fi

OW_LIB_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
OW_JSON_HELPER="$OW_LIB_DIR/offsite_worm_json.pl"

ow_lib_error=""

file_mode() {
    local path=$1
    if stat -c '%a' "$path" >/dev/null 2>&1; then
        stat -c '%a' "$path"
    else
        stat -f '%Lp' "$path"
    fi
}

file_owner() {
    local path=$1
    if stat -c '%u' "$path" >/dev/null 2>&1; then
        stat -c '%u' "$path"
    else
        stat -f '%u' "$path"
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

mode_is_private() {
    local mode=$1 num
    case "$mode" in
        ''|*[!0-7]*) return 1 ;;
    esac
    num=$((8#$mode))
    [ $((num & 8#077)) -eq 0 ]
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
        return 1
    fi
}

bytes_of() {
    wc -c < "$1" | tr -d ' '
}

fsync_path() {
    local path=$1
    if command -v python3 >/dev/null 2>&1; then
        python3 - "$path" <<'PY' >/dev/null 2>&1 || return 1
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
    if command -v perl >/dev/null 2>&1; then
        if out=$(perl -MTime::Local=timegm -e '
            my $s = shift;
            my ($y,$m,$d,$H,$M,$S) = ($s =~ /^(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2}):(\d{2})Z$/) or exit 1;
            print timegm($S,$M,$H,$d,$m-1,$y), "\n";
        ' "$ts" 2>/dev/null) && [[ "$out" =~ ^[0-9]+$ ]]; then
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
    if command -v perl >/dev/null 2>&1; then
        if out=$(perl -MPOSIX=strftime -e '
            my $e = shift;
            print strftime("%Y-%m-%dT%H:%M:%SZ", gmtime($e)), "\n";
        ' "$epoch" 2>/dev/null) && [[ "$out" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]]; then
            printf '%s\n' "$out"
            return 0
        fi
    fi
    return 1
}

now_utc() {
    date -u +%Y-%m-%dT%H:%M:%SZ
}

now_epoch() {
    date -u +%s
}

is_utc() {
    [[ "$1" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]]
}

is_sha256_hex() {
    [[ "$1" =~ ^[0-9a-fA-F]{64}$ ]]
}

is_uint() {
    case "$1" in
        ''|*[!0-9]*) return 1 ;;
    esac
    [ "${#1}" -le 18 ]
}

is_valid_key() {
    local key=$1
    [ -n "$key" ] || return 1
    [ "${#key}" -le 1024 ] || return 1
    case "$key" in
        /*|*/|*//*) return 1 ;;
        *[!A-Za-z0-9._/-]*) return 1 ;;
    esac
    case "/$key/" in
        */../*|*/./*|*/.*)
            return 1
            ;;
    esac
    return 0
}

is_valid_prefix() {
    local prefix=$1
    [ -n "$prefix" ] || return 1
    is_valid_key "$prefix"
}

is_valid_list_prefix() {
    local prefix=$1 trimmed
    [ -n "$prefix" ] || return 1
    case "$prefix" in
        /*|*//*|*[!A-Za-z0-9._/-]*) return 1 ;;
    esac
    trimmed=${prefix%/}
    [ -n "$trimmed" ] || return 1
    is_valid_key "$trimmed" || return 1
    return 0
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

json_bool() {
    if [ "$1" -eq 1 ]; then
        printf 'true'
    else
        printf 'false'
    fi
}

validate_config_file() {
    # Operator-owned mode-0600 non-symlink regular file.
    local path=$1 label=${2:-provider config}
    local mode owner euid
    ow_lib_error=""
    if [ -z "$path" ]; then
        ow_lib_error="missing $label path"
        return 1
    fi
    case "$path" in
        *$'\n'*|*$'\r'*)
            ow_lib_error="$label path contains control characters"
            return 1
            ;;
    esac
    if [ -L "$path" ]; then
        ow_lib_error="$label is a symlink (refusing): $path"
        return 1
    fi
    if [ ! -e "$path" ]; then
        ow_lib_error="$label does not exist: $path"
        return 1
    fi
    if [ ! -f "$path" ]; then
        ow_lib_error="$label is not a regular file: $path"
        return 1
    fi
    if [ ! -r "$path" ]; then
        ow_lib_error="$label is not readable: $path"
        return 1
    fi
    if [ ! -s "$path" ]; then
        ow_lib_error="$label is empty: $path"
        return 1
    fi
    mode=$(file_mode "$path") || { ow_lib_error="cannot stat $label permissions: $path"; return 1; }
    if [ "$((8#$mode))" -ne "$((8#600))" ]; then
        ow_lib_error="$label must be mode 0600 (found $mode): $path"
        return 1
    fi
    euid=$(id -u) || { ow_lib_error="cannot determine effective uid"; return 1; }
    owner=$(file_owner "$path") || { ow_lib_error="cannot stat $label owner: $path"; return 1; }
    if [ "$owner" != "$euid" ]; then
        ow_lib_error="$label must be owned by the current user (owner=$owner euid=$euid): $path"
        return 1
    fi
    return 0
}

load_flat_config() {
    # Parse a provider config file (flat JSON object or key=value) into CFG_*
    # shell variables. Values are single-quoted safely; config content is never
    # logged. Returns nonzero with ow_lib_error set on parse failure.
    local file=$1 line key val esc assign_file first_char
    local IFS=$' \t\r\n'
    CFG_root=""
    CFG_provider_name=""
    CFG_behavior=""
    CFG_provider_config_error=""
    OW_CONFIG_KEYS=""
    ow_lib_error=""
    assign_file=$(mktemp "${TMPDIR:-/tmp}/pgrust-ow-config.XXXXXX") || { ow_lib_error="cannot create temporary config parse file"; return 1; }
    chmod 600 "$assign_file" 2>/dev/null || true
    # Find the first non-whitespace character to decide JSON vs key=value.
    first_char=$(awk 'BEGIN{found=0} { line=$0; sub(/^[ \t\r]+/, "", line); if (length(line)>0) { print substr(line,1,1); exit } }' "$file")
    if [ "$first_char" = "{" ]; then
        if ! perl "$OW_JSON_HELPER" config "$file" > "$assign_file" 2>/dev/null; then
            rm -f -- "$assign_file"
            ow_lib_error="invalid JSON provider config (expected flat object of scalar values)"
            return 1
        fi
        while IFS= read -r line; do
            case "$line" in
                CFG_*=*)
                    key=${line#CFG_}
                    key=${key%%=*}
                    if [ -n "$OW_CONFIG_KEYS" ] && printf '%s\n' "$OW_CONFIG_KEYS" | grep -Fqx -- "$key"; then
                        rm -f -- "$assign_file"
                        ow_lib_error="duplicate config key: $key"
                        return 1
                    fi
                    OW_CONFIG_KEYS="${OW_CONFIG_KEYS}${key}"$'\n'
                    ;;
            esac
        done < "$assign_file"
    else
        while IFS= read -r line || [ -n "$line" ]; do
            line=${line%$'\r'}
            case "$line" in
                ''|'#'*) continue ;;
                *=*) ;;
                *)
                    rm -f -- "$assign_file"
                    ow_lib_error="malformed provider config line (expected key=value or JSON object)"
                    return 1
                    ;;
            esac
            key=${line%%=*}
            val=${line#*=}
            if [[ ! "$key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then
                rm -f -- "$assign_file"
                ow_lib_error="invalid provider config key name"
                return 1
            fi
            case "$val" in
                *$'\t'*)
                    rm -f -- "$assign_file"
                    ow_lib_error="provider config value contains tab control character"
                    return 1
                    ;;
            esac
            if [ "${#val}" -gt 4096 ]; then
                rm -f -- "$assign_file"
                ow_lib_error="provider config value too long"
                return 1
            fi
            if [ -n "$OW_CONFIG_KEYS" ] && printf '%s\n' "$OW_CONFIG_KEYS" | grep -Fqx -- "$key"; then
                rm -f -- "$assign_file"
                ow_lib_error="duplicate config key: $key"
                return 1
            fi
            OW_CONFIG_KEYS="${OW_CONFIG_KEYS}${key}"$'\n'
            esc=${val//\'/\'\\\'\'}
            printf "CFG_%s='%s'\n" "$key" "$esc" >> "$assign_file" || { rm -f -- "$assign_file"; ow_lib_error="cannot stage parsed config"; return 1; }
        done < "$file"
        if [ -z "$OW_CONFIG_KEYS" ]; then
            rm -f -- "$assign_file"
            ow_lib_error="provider config has no settings"
            return 1
        fi
    fi
    # shellcheck disable=SC1090
    . "$assign_file"
    rm -f -- "$assign_file"
    return 0
}

config_has_only_keys() {
    # Usage: config_has_only_keys ALLOWED_NEWLINE_LIST; checks OW_CONFIG_KEYS.
    local allowed=$1 key
    local IFS=$'\n'
    for key in $OW_CONFIG_KEYS; do
        if ! printf '%s\n' "$allowed" | grep -Fqx -- "$key"; then
            ow_lib_error="unsupported provider config key: $key"
            return 1
        fi
    done
    return 0
}

timeout_exec() {
    local secs=$1
    shift
    if command -v timeout >/dev/null 2>&1; then
        timeout "$secs" "$@"
    else
        perl -e 'my $s = shift; alarm $s; exec @ARGV or exit 126;' "$secs" "$@"
    fi
}

json_parse_provider_record() {
    # Usage: json_parse_provider_record OPERATION FILE -> sets OWR_* globals.
    local op=$1 file=$2 assign_file
    OWR_SCHEMA=""
    OWR_OPERATION=""
    OWR_STATUS=""
    OWR_KEY=""
    OWR_VERSION_ID=""
    OWR_SHA256=""
    OWR_BYTES=""
    OWR_OBJECT_LOCK_MODE=""
    OWR_RETAIN_UNTIL_UTC=""
    OWR_RETAIN_IS_NULL=""
    OWR_WORM_PROVEN=""
    OWR_PROVIDER=""
    OWR_ETAG=""
    OWR_ETAG_IS_NULL=""
    assign_file=$(mktemp "${TMPDIR:-/tmp}/pgrust-ow-result.XXXXXX") || return 1
    chmod 600 "$assign_file" 2>/dev/null || true
    if ! perl "$OW_JSON_HELPER" record "$op" "$file" > "$assign_file" 2>/dev/null; then
        rm -f -- "$assign_file"
        return 1
    fi
    # shellcheck disable=SC1090
    . "$assign_file"
    rm -f -- "$assign_file"
    return 0
}
