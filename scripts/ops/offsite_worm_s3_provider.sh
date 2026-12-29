#!/usr/bin/env bash
# Reference AWS S3 Object Lock WORM provider adapter (W244).
#
# Contract (W243 offsite/WORM provider):
#   offsite_worm_s3_provider.sh <subcommand> --config FILE [operation args]
#   subcommands: put | stat | get | list | --help
#
# The provider is a thin, fail-closed adapter over the standard `aws` CLI
# (aws s3api). Credentials are NEVER read, copied, or logged by this script:
# the `aws` CLI inherits the operator's standard AWS environment/profile/role
# credential chain. No secret is placed in argv, output, or error messages.
#
# Config (operator-owned regular non-symlink file, owner-only mode 0600;
# mode 0600 is required exactly, JSON is recommended):
#   JSON object or simple key=value lines. Allowed fields:
#     bucket (required, AWS bucket name)
#     prefix (optional safe relative S3 key prefix)
#     region (optional AWS region passed to aws)
#     endpoint_url (optional http(s) endpoint for S3-compatible Object Lock)
#     object_lock_mode (COMPLIANCE default, or GOVERNANCE)
#     retention_days (required integer >= 1)
#     kms_key_id (optional SSE-KMS key id/ARN/alias)
#     aws_cli (optional path/command, default aws; no shell splitting)
#     storage_class (optional S3 storage class)
# Unknown/duplicate fields, unsafe values, bad modes/keys, and symlinks fail
# closed. Config JSON is parsed with Perl core JSON::PP (available in the
# official postgres:18 image, which has no python3); provider runtime needs
# bash (3.2+), perl (JSON::PP/Time::Local/IO::Handle), sha256sum or shasum,
# and executable aws (or configured fake/real aws CLI).
#
# Put is write-once:
#   1. head-object: if key exists, require identical stored pgrust-sha256/
#      pgrust-bytes metadata, same lock mode, and adequate future retention
#      (>= now + requested_days - 60s tolerance); return status "exists".
#      Any difference fails closed without calling put-object/overwriting.
#   2. absent: put-object --if-none-match '*' with Object Lock mode/date,
#      checksum algorithm SHA256, and pgrust-sha256/pgrust-bytes/pgrust-schema
#      metadata; optional SSE-KMS and storage class from config. Conditional
#      create conflicts/unsupported writes fail closed.
#   3. head-object verification: mode, future/requested retention, version id,
#      content length, and metadata hash/bytes must all prove the object is
#      locked (worm_proven true); otherwise nonzero with no success JSON.
#
# Result JSON (single stdout line, schema pgrust-offsite-worm-provider-result-v1):
#   put/stat/get: schema, operation, status, key, version_id, etag, sha256,
#                 bytes, object_lock_mode, retain_until_utc, worm_proven,
#                 provider ("aws-s3-object-lock")
#   list: schema, operation:"list", provider, objects:[{key,bytes,etag,
#         last_modified_utc,sha256,version_id,object_lock_mode,
#         retain_until_utc,worm_proven}] (head-only fields null/false)
#
# Exit codes: 0 success/help, 1 validation/provider/runtime error, 2 usage error.
# Real AWS/Object Lock live validation is operator-owned; see
# docs/production/offsite-worm-s3-provider.md for prerequisites and limits.
set -euo pipefail
umask 077
export LC_ALL=C

SCRIPT_NAME=$(basename "$0")
OBJECT_SCHEMA="pgrust-offsite-worm-object-v1"
RETAIN_TOLERANCE_SECONDS=60
MAX_LIST_PAGES=100
MAX_RETENTION_DAYS=365000

TMP_ROOT=""
GET_TMP=""
PERL_HELPER=""

# CLI / config state.
CONFIG_FILE=""
CONFIG_SET=0
KEY_ARG=""
KEY_SET=0
LOCAL_FILE=""
LOCAL_FILE_SET=0
PUT_SHA_ARG=""
PUT_SHA_SET=0
PUT_BYTES_ARG=""
PUT_BYTES_SET=0
PUT_RETENTION_ARG=""
PUT_RETENTION_SET=0
PUT_MODE_ARG=""
PUT_MODE_SET=0
OUTPUT_FILE=""
OUTPUT_SET=0
EXPECTED_SHA=""
EXPECTED_SHA_SET=0
EXPECTED_BYTES=""
EXPECTED_BYTES_SET=0
LIST_PREFIX_ARG=""
LIST_PREFIX_SET=0

CFG_BUCKET=""
CFG_PREFIX=""
CFG_PREFIX_SET=0
CFG_REGION=""
CFG_REGION_SET=0
CFG_ENDPOINT_URL=""
CFG_ENDPOINT_URL_SET=0
CFG_MODE=""
CFG_MODE_SET=0
CFG_RETENTION_DAYS=""
CFG_RETENTION_DAYS_SET=0
CFG_KMS_KEY_ID=""
CFG_KMS_KEY_ID_SET=0
CFG_AWS_CLI=""
CFG_AWS_CLI_SET=0
CFG_STORAGE_CLASS=""
CFG_STORAGE_CLASS_SET=0

FULL_KEY=""
AWS_GLOBAL_ARGS=()
AWS_OUT=""
AWS_ERR=""
AWS_RC=0

# Head-object parsed fields.
H_VERSION_ID=""
H_ETAG=""
H_CONTENT_LENGTH=""
H_LOCK_MODE=""
H_RETAIN_EPOCH=""
H_RETAIN_ISO=""
H_META_SHA256=""
H_META_BYTES=""

# Get-object parsed fields.
G_VERSION_ID=""
G_ETAG=""
G_CONTENT_LENGTH=""

# Proof outputs.
PROOF_WORM_PROVEN="false"
PROOF_LOCK_MODE_OUT="none"
PROOF_SHA_OUT=""
PROOF_BYTES_OUT=""
PROOF_RETAIN_OUT=""

LIST_OBJECTS_FILE=""
LIST_TRUNCATED="0"
LIST_NEXT_TOKEN=""
LIST_TOKEN=""

RETAIN_EPOCH=""
RETAIN_ISO=""

usage() {
    cat <<'EOF'
Usage: offsite_worm_s3_provider.sh <subcommand> --config FILE [args]
       offsite_worm_s3_provider.sh --help

Reference AWS S3 Object Lock WORM provider adapter.

Subcommands:
  put  --config FILE --key KEY --file LOCAL --sha256 HEX --bytes N
       --retention-days D [--object-lock-mode COMPLIANCE|GOVERNANCE]
       Verify local file SHA-256/bytes, conditionally create a locked S3
       object (If-None-Match '*'), and verify Object Lock proof. Existing
       identical locked object returns status "exists"; differing/unlocked/
       under-retained/conflicting objects fail closed without overwrite.
  stat --config FILE --key KEY
       Head the object and report present Object Lock proof (worm_proven true
       only with valid lock mode, future retention, VersionId, and sha/bytes
       metadata); missing object is nonzero.
  get  --config FILE --key KEY --output FILE
       [--expected-sha256 HEX] [--expected-bytes N]
       Download through a private temp file in the output directory, verify
       expected hash/bytes and stored metadata, fsync, and publish atomically
       without overwriting differing/symlink targets (identical=exists).
  list --config FILE [--prefix PREFIX]
       List objects under the configured prefix (optional extra subprefix)
       with continuation-token pagination (bounded at 100 pages).

Config is an operator-owned non-symlink mode-0600 JSON object or key=value
file (bucket and retention_days required; prefix/region/endpoint_url/
object_lock_mode/kms_key_id/aws_cli/storage_class optional). AWS credentials
come only from the standard inherited aws CLI credential chain and are never
read, copied, or logged by this provider.

Output: one JSON line per successful operation (put/stat/get schema
pgrust-offsite-worm-provider-result-v1; list schema includes objects array).
Exit codes: 0 success/help, 1 validation/provider error, 2 usage error.
EOF
}

die() {
    printf '%s: error: %s\n' "$SCRIPT_NAME" "$*" >&2
    exit 1
}

usage_error() {
    printf '%s: usage error: %s\n' "$SCRIPT_NAME" "$*" >&2
    usage >&2
    exit 2
}

cleanup_tmp() {
    set +e
    if [ -n "${GET_TMP:-}" ] && [ -e "$GET_TMP" ]; then
        rm -f -- "$GET_TMP"
    fi
    if [ -n "${TMP_ROOT:-}" ] && [ -d "$TMP_ROOT" ]; then
        rm -rf -- "$TMP_ROOT"
    fi
}

trap_rc=0
trap 'trap_rc=$?; cleanup_tmp; exit "$trap_rc"' EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

# --- dependency / helper bootstrap -----------------------------------------

command -v perl >/dev/null 2>&1 || die "perl is required (core JSON::PP/Time::Local/IO::Handle)"
perl -MJSON::PP -MTime::Local -MIO::Handle -e 1 >/dev/null 2>&1 ||
    die "perl core modules JSON::PP, Time::Local, and IO::Handle are required"

TMP_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/pgrust-worm-s3.XXXXXX") ||
    die "cannot create private temp directory"
PERL_HELPER="$TMP_ROOT/helper.pl"

cat > "$PERL_HELPER" <<'PERL'
use strict;
use warnings;
use JSON::PP;
use Time::Local qw(timegm);
use IO::Handle;

sub fail {
    my ($msg) = @_;
    print STDERR $msg . "\n";
    exit 1;
}

sub read_all {
    my ($path) = @_;
    open my $fh, '<:raw', $path or fail("cannot read file");
    local $/;
    my $data = <$fh>;
    return defined $data ? $data : '';
}

sub norm_time {
    my ($raw) = @_;
    return (undef, undef) unless defined $raw;
    my $s = "$raw";
    $s =~ s/^\s+|\s+$//g;
    my $epoch;
    if ($s =~ /^(\d{4})-(\d{2})-(\d{2})[T ](\d{2}):(\d{2}):(\d{2})(?:\.\d+)?(?:Z|([+-])(\d{2}):?(\d{2}))?$/) {
        my ($Y, $M, $D, $h, $m, $sec, $sign, $oh, $om) =
            ($1, $2, $3, $4, $5, $6, $7, $8, $9);
        return (undef, undef) if $M < 1 || $M > 12 || $D < 1 || $D > 31;
        return (undef, undef) if $h > 23 || $m > 59 || $sec > 59;
        my $base = eval { timegm($sec, $m, $h, $D, $M - 1, $Y) };
        return (undef, undef) if $@ || !defined $base;
        my @g = gmtime($base);
        return (undef, undef) unless $g[5] + 1900 == $Y && $g[4] + 1 == $M &&
            $g[3] == $D && $g[2] == $h && $g[1] == $m && $g[0] == $sec;
        my $off = 0;
        if (defined $sign) {
            return (undef, undef) if $oh > 23 || $om > 59;
            $off = ($oh * 3600 + $om * 60) * ($sign eq '+' ? 1 : -1);
        }
        $epoch = $base - $off;
    } elsif ($s =~ /^([0-9]+)(?:\.([0-9]+))?$/) {
        $epoch = int($1);
    } else {
        return (undef, undef);
    }
    return (undef, undef) unless $epoch >= 0 && $epoch <= 253402300799;
    my @g = gmtime($epoch);
    my $iso = sprintf('%04d-%02d-%02dT%02d:%02d:%02dZ',
        $g[5] + 1900, $g[4] + 1, $g[3], $g[2], $g[1], $g[0]);
    return ($epoch, $iso);
}

sub scalar_str {
    my ($v, $name) = @_;
    return '' unless defined $v;
    return '' if ref $v;
    my $s = "$v";
    fail("invalid control character in aws response field") if $s =~ /[\x00-\x1f\x7f]/;
    return $s;
}

sub load_response {
    my ($path) = @_;
    my $raw = read_all($path);
    my $j = eval { JSON::PP->new->decode($raw) };
    fail("invalid JSON response") if $@;
    fail("JSON response must be an object") unless ref($j) eq 'HASH';
    return $j;
}

sub metadata_map {
    my ($j) = @_;
    my %m;
    my $meta = $j->{Metadata};
    return %m unless ref($meta) eq 'HASH';
    for my $k (keys %$meta) {
        fail("invalid control character in aws metadata key") if $k =~ /[\x00-\x1f\x7f]/;
        my $v = $meta->{$k};
        next if !defined $v || ref $v;
        my $s = "$v";
        fail("invalid control character in aws metadata value") if $s =~ /[\x00-\x1f\x7f]/;
        $m{lc $k} = $s;
    }
    return %m;
}

my $mode = shift @ARGV // '';

if ($mode eq 'config') {
    local $/;
    my $data = <STDIN>;
    $data = '' unless defined $data;
    fail("config contains NUL byte") if index($data, "\0") >= 0;
    fail("config too large") if length($data) > 65536;
    my %allowed = map { $_ => 1 } qw(
        bucket prefix region endpoint_url object_lock_mode retention_days
        kms_key_id aws_cli storage_class
    );
    my %out;
    my %seen;
    if ($data =~ /^\s*\{/) {
        my $j = eval { JSON::PP->new->decode($data) };
        fail("invalid JSON config") if $@;
        fail("JSON config must be an object") unless ref($j) eq 'HASH';
        for my $k (keys %$j) {
            fail("unknown config field") unless $allowed{$k};
            my $v = $j->{$k};
            fail("config field must be a string or integer") if !defined $v || ref $v;
            if ($k eq 'retention_days') {
                fail("config retention_days must be an integer") unless "$v" =~ /^(0|[1-9][0-9]*)$/;
            }
            my $s = "$v";
            fail("config field contains control character") if $s =~ /[\x00-\x1f\x7f]/;
            $out{$k} = $s;
        }
    } else {
        for my $line (split /\n/, $data) {
            $line =~ s/\r$//;
            next if $line =~ /^\s*$/ || $line =~ /^\s*#/;
            fail("invalid key=value config line") unless $line =~ /^([A-Za-z_][A-Za-z0-9_]*)=(.*)$/;
            my ($k, $v) = ($1, $2);
            fail("unknown config field") unless $allowed{$k};
            fail("duplicate config field") if $seen{$k}++;
            fail("config field contains control character") if $v =~ /[\x00-\x1f\x7f]/;
            $out{$k} = $v;
        }
    }
    fail("empty config") unless keys %out;
    for my $k (sort keys %out) {
        print "$k\0$out{$k}\0";
    }
    exit 0;
}

if ($mode eq 'head') {
    my $j = load_response(shift @ARGV // '');
    my %m = metadata_map($j);
    my $ret_raw = scalar_str($j->{ObjectLockRetainUntilDate}, 'ObjectLockRetainUntilDate');
    my ($ret_epoch, $ret_iso) = norm_time($ret_raw);
    my $clen = '';
    if (defined $j->{ContentLength} && !ref $j->{ContentLength} &&
        "$j->{ContentLength}" =~ /^(0|[1-9][0-9]*)$/) {
        $clen = "$j->{ContentLength}";
    }
    my @vals = (
        scalar_str($j->{VersionId}, 'VersionId'),
        scalar_str($j->{ETag}, 'ETag'),
        $clen,
        scalar_str($j->{ObjectLockMode}, 'ObjectLockMode'),
        (defined $ret_epoch ? $ret_epoch : ''),
        (defined $ret_iso ? $ret_iso : ''),
        (defined $m{'pgrust-sha256'} ? $m{'pgrust-sha256'} : ''),
        (defined $m{'pgrust-bytes'} ? $m{'pgrust-bytes'} : ''),
    );
    print join("\n", @vals), "\n";
    exit 0;
}

if ($mode eq 'get') {
    my $j = load_response(shift @ARGV // '');
    my $clen = '';
    if (defined $j->{ContentLength} && !ref $j->{ContentLength} &&
        "$j->{ContentLength}" =~ /^(0|[1-9][0-9]*)$/) {
        $clen = "$j->{ContentLength}";
    }
    my @vals = (
        scalar_str($j->{VersionId}, 'VersionId'),
        scalar_str($j->{ETag}, 'ETag'),
        $clen,
    );
    print join("\n", @vals), "\n";
    exit 0;
}

if ($mode eq 'list') {
    my $json = JSON::PP->new->canonical;
    my $j = load_response(shift @ARGV // '');
    my $tr = 0;
    if (defined $j->{IsTruncated}) {
        if (ref $j->{IsTruncated}) {
            $tr = ("$j->{IsTruncated}" eq '1') ? 1 : 0;
        } else {
            $tr = ($j->{IsTruncated} && "$j->{IsTruncated}" ne '0') ? 1 : 0;
        }
    }
    my $token = scalar_str($j->{NextContinuationToken}, 'NextContinuationToken');
    fail("truncated list response missing NextContinuationToken") if $tr && $token eq '';
    print "$tr\n$token\n";
    my $contents = $j->{Contents};
    if (defined $contents) {
        fail("list Contents is not an array") unless ref($contents) eq 'ARRAY';
        for my $e (@$contents) {
            fail("list entry is not an object") unless ref($e) eq 'HASH';
            my $key = scalar_str($e->{Key}, 'Key');
            fail("list entry missing Key") if $key eq '';
            my $size;
            if (defined $e->{Size} && !ref $e->{Size} &&
                "$e->{Size}" =~ /^(0|[1-9][0-9]*)$/) {
                $size = 0 + "$e->{Size}";
            }
            my $etag = scalar_str($e->{ETag}, 'ETag');
            my $lm_raw = scalar_str($e->{LastModified}, 'LastModified');
            my (undef, $lm_iso) = norm_time($lm_raw);
            my %obj = (
                key => $key,
                bytes => $size,
                etag => ($etag ne '' ? $etag : undef),
                last_modified_utc => (defined $lm_iso ? $lm_iso : undef),
                sha256 => undef,
                version_id => undef,
                object_lock_mode => undef,
                retain_until_utc => undef,
                worm_proven => $json->false,
            );
            print $json->encode(\%obj), "\n";
        }
    }
    exit 0;
}

if ($mode eq 'result') {
    my $json = JSON::PP->new->canonical;
    my $raw = read_all(shift @ARGV // '');
    my @parts = split /\0/, $raw, -1;
    pop @parts if @parts && $parts[-1] eq '';
    my %v;
    while (@parts >= 2) {
        my $k = shift @parts;
        my $val = shift @parts;
        $v{$k} = $val;
    }
    my %res = (
        schema => 'pgrust-offsite-worm-provider-result-v1',
        operation => ($v{operation} // ''),
        status => ($v{status} // ''),
        key => ($v{key} // ''),
        version_id => (defined $v{version_id} && $v{version_id} ne '' ? $v{version_id} : undef),
        etag => (defined $v{etag} && $v{etag} ne '' ? $v{etag} : undef),
        sha256 => (defined $v{sha256} && $v{sha256} ne '' ? $v{sha256} : undef),
        bytes => (defined $v{bytes} && $v{bytes} ne '' ? 0 + $v{bytes} : undef),
        object_lock_mode => (defined $v{object_lock_mode} && $v{object_lock_mode} ne '' ? $v{object_lock_mode} : 'none'),
        retain_until_utc => (defined $v{retain_until_utc} && $v{retain_until_utc} ne '' ? $v{retain_until_utc} : undef),
        worm_proven => (($v{worm_proven} // 'false') eq 'true' ? $json->true : $json->false),
        provider => 'aws-s3-object-lock',
    );
    print $json->encode(\%res), "\n";
    exit 0;
}

if ($mode eq 'wrap-list') {
    my $json = JSON::PP->new->canonical;
    my $raw = read_all(shift @ARGV // '');
    my @objs;
    for my $line (split /\n/, $raw) {
        next if $line =~ /^\s*$/;
        my $o = eval { JSON::PP->new->decode($line) };
        fail("invalid list object JSON") if $@;
        push @objs, $o;
    }
    my %res = (
        schema => 'pgrust-offsite-worm-provider-result-v1',
        operation => 'list',
        provider => 'aws-s3-object-lock',
        objects => \@objs,
    );
    print $json->encode(\%res), "\n";
    exit 0;
}

fail("unsupported helper mode");
PERL

# --- generic helpers --------------------------------------------------------

has_control() {
    [[ "$1" =~ [[:cntrl:]] ]]
}

file_mode() {
    if stat -c '%a' "$1" >/dev/null 2>&1; then
        stat -c '%a' "$1"
    else
        stat -f '%Lp' "$1"
    fi
}

file_uid() {
    if stat -c '%u' "$1" >/dev/null 2>&1; then
        stat -c '%u' "$1"
    else
        stat -f '%u' "$1"
    fi
}

normalize_uint() {
    local val=$1 max_len=${2:-15} digits prefix
    case "$val" in
        ''|*[!0-9]*) return 1 ;;
    esac
    [ "${#val}" -le "$max_len" ] || return 1
    prefix=${val%%[!0]*}
    digits=${val#"$prefix"}
    if [ -z "$digits" ]; then
        digits=0
    fi
    printf '%s\n' "$digits"
}

sha_hex_valid() {
    local h=$1
    [ "${#h}" -eq 64 ] || return 1
    case "$h" in
        *[!0-9a-fA-F]*) return 1 ;;
    esac
    return 0
}

sha_lower() {
    printf '%s' "$1" | tr 'A-F' 'a-f'
}

sha256_file() {
    local file=$1 out=""
    if command -v sha256sum >/dev/null 2>&1; then
        out=$(sha256sum -- "$file") || return 1
    elif command -v shasum >/dev/null 2>&1; then
        out=$(shasum -a 256 -- "$file") || return 1
    else
        return 2
    fi
    out=${out%% *}
    case "$out" in
        *[!0-9a-f]*) return 1 ;;
    esac
    [ "${#out}" -eq 64 ] || return 1
    printf '%s\n' "$out"
}

bytes_of() {
    local b
    b=$(wc -c < "$1" | tr -d '[:space:]')
    normalize_uint "$b" 15 || return 1
}

epoch_to_utc() {
    local epoch=$1 out=""
    if out=$(date -u -d "@$epoch" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null) &&
        [[ "$out" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]]; then
        printf '%s\n' "$out"
        return 0
    fi
    if out=$(date -u -r "$epoch" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null) &&
        [[ "$out" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]]; then
        printf '%s\n' "$out"
        return 0
    fi
    return 1
}

fsync_path() {
    local path=$1
    if perl -MIO::Handle -e 'open(my $fh, "<", $ARGV[0]) or exit 1; $fh->sync or exit 1;' "$path" >/dev/null 2>&1; then
        return 0
    fi
    if command -v sync >/dev/null 2>&1; then
        sync >/dev/null 2>&1 && return 0
    fi
    return 1
}

resolve_command() {
    local cmd=$1 found=""
    case "$cmd" in
        ''|*' '*) return 1 ;;
        */*)
            [ -f "$cmd" ] && [ -x "$cmd" ] || return 1
            printf '%s\n' "$cmd"
            return 0
            ;;
        -*)
            return 1
            ;;
    esac
    found=$(type -P "$cmd" 2>/dev/null || true)
    [ -n "$found" ] && [ -x "$found" ] || return 1
    printf '%s\n' "$found"
}

# --- validation helpers -----------------------------------------------------

validate_bucket() {
    local b=$1
    [ -n "$b" ] || die "config bucket is required"
    [ "${#b}" -le 63 ] || die "config bucket is too long"
    [[ "$b" =~ ^[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$ ]] ||
        die "config bucket must be a valid lowercase S3 bucket name"
    case "$b" in
        *..*|*.-*|*-.*) die "config bucket has invalid dot placement" ;;
    esac
}

validate_prefix_value() {
    local name=$1 val=$2 max_len=$3 trimmed
    [ -n "$val" ] || return 0
    has_control "$val" && die "$name contains control characters"
    [ "${#val}" -le "$max_len" ] || die "$name is too long"
    case "$val" in
        /*) die "$name must be relative (no leading slash)" ;;
    esac
    [[ "$val" =~ ^[A-Za-z0-9._/-]+$ ]] || die "$name contains unsupported characters"
    trimmed=${val%/}
    case "/$trimmed/" in
        *//*|*/../*|*/./*) die "$name contains empty or traversal segment" ;;
    esac
}

validate_key_arg() {
    local name=$1 val=$2
    [ -n "$val" ] || die "$name is required"
    [ "${#val}" -le 1024 ] || die "$name is too long (max 1024)"
    has_control "$val" && die "$name contains control characters"
    case "$val" in
        /*) die "$name must be relative (no leading slash)" ;;
        */) die "$name must not end with slash" ;;
    esac
    [[ "$val" =~ ^[A-Za-z0-9._/-]+$ ]] || die "$name contains unsupported characters"
    case "/$val/" in
        *//*|*/../*|*/./*) die "$name contains empty or traversal segment" ;;
    esac
}

validate_sha_arg() {
    local name=$1 val=$2
    sha_hex_valid "$val" || die "$name must be a 64-character hex SHA-256"
}

validate_bytes_arg() {
    local name=$1 val=$2 norm
    norm=$(normalize_uint "$val" 15) || die "$name must be a non-negative integer"
    printf '%s\n' "$norm"
}

validate_retention_days() {
    local name=$1 val=$2 norm
    norm=$(normalize_uint "$val" 7) || die "$name must be an integer >= 1"
    [ "$norm" -ge 1 ] || die "$name must be >= 1"
    [ "$norm" -le "$MAX_RETENTION_DAYS" ] || die "$name exceeds maximum ($MAX_RETENTION_DAYS)"
    printf '%s\n' "$norm"
}

validate_mode() {
    local name=$1 val=$2
    case "$val" in
        COMPLIANCE|GOVERNANCE) ;;
        *) die "$name must be COMPLIANCE or GOVERNANCE" ;;
    esac
}

# --- config loading ---------------------------------------------------------

load_config() {
    local path=$1 mode uid euid size ck cv msg
    [ -n "$path" ] || die "--config is required"
    has_control "$path" && die "config path contains control characters"
    [ -L "$path" ] && die "config file must not be a symlink: $path"
    [ -e "$path" ] || die "config file not found: $path"
    [ -f "$path" ] || die "config file must be a regular file: $path"
    mode=$(file_mode "$path") || die "cannot stat config file: $path"
    [ "$mode" = "600" ] || die "config file mode must be 0600 (got $mode): $path"
    uid=$(file_uid "$path") || die "cannot stat config owner: $path"
    euid=$(id -u)
    [ "$uid" = "$euid" ] || die "config file must be owned by the current user: $path"
    size=$(wc -c < "$path" | tr -d '[:space:]')
    [ "$size" -le 65536 ] || die "config file is too large (max 65536 bytes)"

    if ! perl "$PERL_HELPER" config < "$path" > "$TMP_ROOT/cfg.nul" 2> "$TMP_ROOT/cfg.err"; then
        msg=$(tr '\r\n\t' '   ' < "$TMP_ROOT/cfg.err" | cut -c 1-300)
        die "invalid config: $msg"
    fi

    while IFS= read -r -d '' ck; do
        if ! IFS= read -r -d '' cv; then
            die "malformed config parser output"
        fi
        case "$ck" in
            bucket) CFG_BUCKET=$cv ;;
            prefix) CFG_PREFIX=$cv; CFG_PREFIX_SET=1 ;;
            region) CFG_REGION=$cv; CFG_REGION_SET=1 ;;
            endpoint_url) CFG_ENDPOINT_URL=$cv; CFG_ENDPOINT_URL_SET=1 ;;
            object_lock_mode) CFG_MODE=$cv; CFG_MODE_SET=1 ;;
            retention_days) CFG_RETENTION_DAYS=$cv; CFG_RETENTION_DAYS_SET=1 ;;
            kms_key_id) CFG_KMS_KEY_ID=$cv; CFG_KMS_KEY_ID_SET=1 ;;
            aws_cli) CFG_AWS_CLI=$cv; CFG_AWS_CLI_SET=1 ;;
            storage_class) CFG_STORAGE_CLASS=$cv; CFG_STORAGE_CLASS_SET=1 ;;
            *) die "unknown config field" ;;
        esac
    done < "$TMP_ROOT/cfg.nul"

    validate_bucket "$CFG_BUCKET"
    validate_prefix_value "config prefix" "$CFG_PREFIX" 512
    if [ "$CFG_PREFIX_SET" -eq 1 ] && [ -n "$CFG_PREFIX" ]; then
        CFG_PREFIX=${CFG_PREFIX%/}
    fi

    if [ "$CFG_RETENTION_DAYS_SET" -ne 1 ] || [ -z "$CFG_RETENTION_DAYS" ]; then
        die "config retention_days is required"
    fi
    CFG_RETENTION_DAYS=$(validate_retention_days "config retention_days" "$CFG_RETENTION_DAYS")

    if [ "$CFG_MODE_SET" -eq 1 ]; then
        validate_mode "config object_lock_mode" "$CFG_MODE"
    else
        CFG_MODE="COMPLIANCE"
    fi

    if [ "$CFG_REGION_SET" -eq 1 ]; then
        [ -n "$CFG_REGION" ] || die "config region must not be empty"
        [[ "$CFG_REGION" =~ ^[A-Za-z0-9-]{1,64}$ ]] ||
            die "config region contains unsupported characters"
    fi
    if [ "$CFG_ENDPOINT_URL_SET" -eq 1 ]; then
        [ -n "$CFG_ENDPOINT_URL" ] || die "config endpoint_url must not be empty"
        has_control "$CFG_ENDPOINT_URL" && die "config endpoint_url contains control characters"
        case "$CFG_ENDPOINT_URL" in
            *[[:space:]]*) die "config endpoint_url must not contain whitespace" ;;
        esac
        [[ "$CFG_ENDPOINT_URL" =~ ^https?://.+$ ]] ||
            die "config endpoint_url must be an http:// or https:// URL"
    fi
    if [ "$CFG_KMS_KEY_ID_SET" -eq 1 ]; then
        [ -n "$CFG_KMS_KEY_ID" ] || die "config kms_key_id must not be empty"
        [ "${#CFG_KMS_KEY_ID}" -le 2048 ] || die "config kms_key_id is too long"
        [[ "$CFG_KMS_KEY_ID" =~ ^[A-Za-z0-9._:/+@=-]+$ ]] ||
            die "config kms_key_id contains unsupported characters"
        case "$CFG_KMS_KEY_ID" in
            -*) die "config kms_key_id must not start with '-'" ;;
        esac
    fi
    if [ "$CFG_STORAGE_CLASS_SET" -eq 1 ]; then
        [ -n "$CFG_STORAGE_CLASS" ] || die "config storage_class must not be empty"
        [[ "$CFG_STORAGE_CLASS" =~ ^[A-Z][A-Z0-9_]{0,63}$ ]] ||
            die "config storage_class is invalid"
    fi

    if [ "$CFG_AWS_CLI_SET" -eq 1 ]; then
        [ -n "$CFG_AWS_CLI" ] || die "config aws_cli must not be empty"
    else
        CFG_AWS_CLI="aws"
    fi
    has_control "$CFG_AWS_CLI" && die "config aws_cli contains control characters"
    [[ "$CFG_AWS_CLI" =~ ^[A-Za-z0-9._/+-]+$ ]] ||
        die "config aws_cli contains unsupported characters"
    CFG_AWS_CLI=$(resolve_command "$CFG_AWS_CLI") ||
        die "config aws_cli is not an executable file/command"

    AWS_GLOBAL_ARGS=(--output json)
    if [ "$CFG_REGION_SET" -eq 1 ]; then
        AWS_GLOBAL_ARGS+=(--region "$CFG_REGION")
    fi
    if [ "$CFG_ENDPOINT_URL_SET" -eq 1 ]; then
        AWS_GLOBAL_ARGS+=(--endpoint-url "$CFG_ENDPOINT_URL")
    fi

    AWS_OUT="$TMP_ROOT/aws.out"
    AWS_ERR="$TMP_ROOT/aws.err"
}

build_full_key() {
    local key=$1
    validate_key_arg "--key" "$key"
    if [ -n "$CFG_PREFIX" ]; then
        FULL_KEY="$CFG_PREFIX/$key"
    else
        FULL_KEY=$key
    fi
    [ "${#FULL_KEY}" -le 1024 ] || die "combined object key is too long (max 1024)"
}

# --- aws CLI wrapper --------------------------------------------------------

aws_call() {
    local op=$1
    shift
    : > "$AWS_OUT"
    : > "$AWS_ERR"
    if "$CFG_AWS_CLI" "${AWS_GLOBAL_ARGS[@]}" s3api "$op" "$@" > "$AWS_OUT" 2> "$AWS_ERR"; then
        AWS_RC=0
    else
        AWS_RC=$?
    fi
}

aws_error_text() {
    local msg
    msg=$(tr '\r\n\t' '   ' < "$AWS_ERR" | cut -c 1-400)
    if [ -z "$msg" ]; then
        msg=$(tr '\r\n\t' '   ' < "$AWS_OUT" | cut -c 1-400)
    fi
    if [ -z "$msg" ]; then
        msg="no error output"
    fi
    printf '%s\n' "$msg"
}

aws_fail() {
    local op=$1
    die "aws s3api $op failed (rc=$AWS_RC): $(aws_error_text)"
}

aws_is_not_found() {
    if grep -Eqi '\(404\)|Not Found|NoSuchKey|NotFound|"statusCode"[[:space:]]*:[[:space:]]*404' "$AWS_ERR" 2>/dev/null; then
        return 0
    fi
    if grep -Eqi 'NoSuchKey|NotFound|"statusCode"[[:space:]]*:[[:space:]]*404' "$AWS_OUT" 2>/dev/null; then
        return 0
    fi
    return 1
}

# --- response parsing / proof evaluation -----------------------------------

parse_head_response() {
    local json=$1 msg
    if ! perl "$PERL_HELPER" head "$json" > "$TMP_ROOT/head.lines" 2> "$TMP_ROOT/helper.err"; then
        msg=$(tr '\r\n\t' '   ' < "$TMP_ROOT/helper.err" | cut -c 1-300)
        die "invalid head-object response: $msg"
    fi
    {
        IFS= read -r H_VERSION_ID || H_VERSION_ID=""
        IFS= read -r H_ETAG || H_ETAG=""
        IFS= read -r H_CONTENT_LENGTH || H_CONTENT_LENGTH=""
        IFS= read -r H_LOCK_MODE || H_LOCK_MODE=""
        IFS= read -r H_RETAIN_EPOCH || H_RETAIN_EPOCH=""
        IFS= read -r H_RETAIN_ISO || H_RETAIN_ISO=""
        IFS= read -r H_META_SHA256 || H_META_SHA256=""
        IFS= read -r H_META_BYTES || H_META_BYTES=""
    } < "$TMP_ROOT/head.lines"
}

parse_get_response() {
    local json=$1 msg
    if ! perl "$PERL_HELPER" get "$json" > "$TMP_ROOT/get.lines" 2> "$TMP_ROOT/helper.err"; then
        msg=$(tr '\r\n\t' '   ' < "$TMP_ROOT/helper.err" | cut -c 1-300)
        die "invalid get-object response: $msg"
    fi
    {
        IFS= read -r G_VERSION_ID || G_VERSION_ID=""
        IFS= read -r G_ETAG || G_ETAG=""
        IFS= read -r G_CONTENT_LENGTH || G_CONTENT_LENGTH=""
    } < "$TMP_ROOT/get.lines"
}

parse_list_response() {
    local json=$1 msg
    if ! perl "$PERL_HELPER" list "$json" > "$TMP_ROOT/list.page" 2> "$TMP_ROOT/helper.err"; then
        msg=$(tr '\r\n\t' '   ' < "$TMP_ROOT/helper.err" | cut -c 1-300)
        die "invalid list-objects-v2 response: $msg"
    fi
    {
        IFS= read -r LIST_TRUNCATED || LIST_TRUNCATED="0"
        IFS= read -r LIST_NEXT_TOKEN || LIST_NEXT_TOKEN=""
    } < "$TMP_ROOT/list.page"
    tail -n +3 "$TMP_ROOT/list.page" >> "$LIST_OBJECTS_FILE"
}

head_current_object() {
    aws_call head-object --bucket "$CFG_BUCKET" --key "$FULL_KEY"
    if [ "$AWS_RC" -ne 0 ]; then
        return 1
    fi
    parse_head_response "$AWS_OUT"
    return 0
}

evaluate_head_proof() {
    local now ok=1
    now=$(date +%s)
    case "$now" in
        ''|*[!0-9]*) die "system clock is not a valid epoch" ;;
    esac

    PROOF_LOCK_MODE_OUT="none"
    case "$H_LOCK_MODE" in
        COMPLIANCE|GOVERNANCE) PROOF_LOCK_MODE_OUT=$H_LOCK_MODE ;;
    esac
    PROOF_SHA_OUT=""
    if sha_hex_valid "$H_META_SHA256"; then
        PROOF_SHA_OUT=$(sha_lower "$H_META_SHA256")
    fi
    PROOF_BYTES_OUT=""
    if [ -n "$H_CONTENT_LENGTH" ]; then
        PROOF_BYTES_OUT=$H_CONTENT_LENGTH
    fi
    PROOF_RETAIN_OUT=""
    if [ -n "$H_RETAIN_ISO" ]; then
        PROOF_RETAIN_OUT=$H_RETAIN_ISO
    fi

    case "$H_LOCK_MODE" in
        COMPLIANCE|GOVERNANCE) ;;
        *) ok=0 ;;
    esac
    [ -n "$H_VERSION_ID" ] || ok=0
    [ -n "$H_RETAIN_EPOCH" ] || ok=0
    if [ -n "$H_RETAIN_EPOCH" ]; then
        [ "$H_RETAIN_EPOCH" -gt "$now" ] || ok=0
    fi
    sha_hex_valid "$H_META_SHA256" || ok=0
    normalize_uint "$H_META_BYTES" 15 >/dev/null 2>&1 || ok=0
    normalize_uint "$H_CONTENT_LENGTH" 15 >/dev/null 2>&1 || ok=0
    if [ "$ok" -eq 1 ]; then
        local mb cb
        mb=$(normalize_uint "$H_META_BYTES" 15)
        cb=$(normalize_uint "$H_CONTENT_LENGTH" 15)
        if [ "$mb" -ne "$cb" ]; then
            ok=0
        fi
    fi
    if [ "$ok" -eq 1 ]; then
        PROOF_WORM_PROVEN="true"
    else
        PROOF_WORM_PROVEN="false"
    fi
}

emit_result() {
    local op=$1 status=$2 version_id=$3 etag=$4 sha=$5 bytes=$6 mode=$7 retain=$8 worm=$9
    local rf="$TMP_ROOT/result.nul" msg
    {
        printf 'operation\0%s\0' "$op"
        printf 'status\0%s\0' "$status"
        printf 'key\0%s\0' "$FULL_KEY"
        printf 'version_id\0%s\0' "$version_id"
        printf 'etag\0%s\0' "$etag"
        printf 'sha256\0%s\0' "$sha"
        printf 'bytes\0%s\0' "$bytes"
        printf 'object_lock_mode\0%s\0' "$mode"
        printf 'retain_until_utc\0%s\0' "$retain"
        printf 'worm_proven\0%s\0' "$worm"
    } > "$rf"
    if ! perl "$PERL_HELPER" result "$rf" > "$TMP_ROOT/result.json" 2> "$TMP_ROOT/helper.err"; then
        msg=$(tr '\r\n\t' '   ' < "$TMP_ROOT/helper.err" | cut -c 1-300)
        die "failed to encode result JSON: $msg"
    fi
    cat "$TMP_ROOT/result.json"
}

# --- option parsing ---------------------------------------------------------

need_arg() {
    local opt=$1 count=$2
    [ "$count" -ge 2 ] || usage_error "option $opt requires a value"
}

# --- subcommands ------------------------------------------------------------

parse_put_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --help|-h) usage; exit 0 ;;
            --config)
                need_arg "$1" "$#"
                [ "$CONFIG_SET" -eq 0 ] || usage_error "duplicate --config"
                CONFIG_FILE=$2; CONFIG_SET=1; shift 2 ;;
            --config=*)
                [ "$CONFIG_SET" -eq 0 ] || usage_error "duplicate --config"
                CONFIG_FILE=${1#*=}; CONFIG_SET=1; shift ;;
            --key)
                need_arg "$1" "$#"
                [ "$KEY_SET" -eq 0 ] || usage_error "duplicate --key"
                KEY_ARG=$2; KEY_SET=1; shift 2 ;;
            --key=*)
                [ "$KEY_SET" -eq 0 ] || usage_error "duplicate --key"
                KEY_ARG=${1#*=}; KEY_SET=1; shift ;;
            --file)
                need_arg "$1" "$#"
                [ "$LOCAL_FILE_SET" -eq 0 ] || usage_error "duplicate --file"
                LOCAL_FILE=$2; LOCAL_FILE_SET=1; shift 2 ;;
            --file=*)
                [ "$LOCAL_FILE_SET" -eq 0 ] || usage_error "duplicate --file"
                LOCAL_FILE=${1#*=}; LOCAL_FILE_SET=1; shift ;;
            --sha256)
                need_arg "$1" "$#"
                [ "$PUT_SHA_SET" -eq 0 ] || usage_error "duplicate --sha256"
                PUT_SHA_ARG=$2; PUT_SHA_SET=1; shift 2 ;;
            --sha256=*)
                [ "$PUT_SHA_SET" -eq 0 ] || usage_error "duplicate --sha256"
                PUT_SHA_ARG=${1#*=}; PUT_SHA_SET=1; shift ;;
            --bytes)
                need_arg "$1" "$#"
                [ "$PUT_BYTES_SET" -eq 0 ] || usage_error "duplicate --bytes"
                PUT_BYTES_ARG=$2; PUT_BYTES_SET=1; shift 2 ;;
            --bytes=*)
                [ "$PUT_BYTES_SET" -eq 0 ] || usage_error "duplicate --bytes"
                PUT_BYTES_ARG=${1#*=}; PUT_BYTES_SET=1; shift ;;
            --retention-days)
                need_arg "$1" "$#"
                [ "$PUT_RETENTION_SET" -eq 0 ] || usage_error "duplicate --retention-days"
                PUT_RETENTION_ARG=$2; PUT_RETENTION_SET=1; shift 2 ;;
            --retention-days=*)
                [ "$PUT_RETENTION_SET" -eq 0 ] || usage_error "duplicate --retention-days"
                PUT_RETENTION_ARG=${1#*=}; PUT_RETENTION_SET=1; shift ;;
            --object-lock-mode)
                need_arg "$1" "$#"
                [ "$PUT_MODE_SET" -eq 0 ] || usage_error "duplicate --object-lock-mode"
                PUT_MODE_ARG=$2; PUT_MODE_SET=1; shift 2 ;;
            --object-lock-mode=*)
                [ "$PUT_MODE_SET" -eq 0 ] || usage_error "duplicate --object-lock-mode"
                PUT_MODE_ARG=${1#*=}; PUT_MODE_SET=1; shift ;;
            *)
                usage_error "unexpected argument for put: $1" ;;
        esac
    done
    [ "$CONFIG_SET" -eq 1 ] || usage_error "--config is required"
    [ "$KEY_SET" -eq 1 ] || usage_error "--key is required"
    [ "$LOCAL_FILE_SET" -eq 1 ] || usage_error "--file is required"
    [ "$PUT_SHA_SET" -eq 1 ] || usage_error "--sha256 is required"
    [ "$PUT_BYTES_SET" -eq 1 ] || usage_error "--bytes is required"
    [ "$PUT_RETENTION_SET" -eq 1 ] || usage_error "--retention-days is required"
}

parse_stat_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --help|-h) usage; exit 0 ;;
            --config)
                need_arg "$1" "$#"
                [ "$CONFIG_SET" -eq 0 ] || usage_error "duplicate --config"
                CONFIG_FILE=$2; CONFIG_SET=1; shift 2 ;;
            --config=*)
                [ "$CONFIG_SET" -eq 0 ] || usage_error "duplicate --config"
                CONFIG_FILE=${1#*=}; CONFIG_SET=1; shift ;;
            --key)
                need_arg "$1" "$#"
                [ "$KEY_SET" -eq 0 ] || usage_error "duplicate --key"
                KEY_ARG=$2; KEY_SET=1; shift 2 ;;
            --key=*)
                [ "$KEY_SET" -eq 0 ] || usage_error "duplicate --key"
                KEY_ARG=${1#*=}; KEY_SET=1; shift ;;
            *)
                usage_error "unexpected argument for stat: $1" ;;
        esac
    done
    [ "$CONFIG_SET" -eq 1 ] || usage_error "--config is required"
    [ "$KEY_SET" -eq 1 ] || usage_error "--key is required"
}

parse_get_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --help|-h) usage; exit 0 ;;
            --config)
                need_arg "$1" "$#"
                [ "$CONFIG_SET" -eq 0 ] || usage_error "duplicate --config"
                CONFIG_FILE=$2; CONFIG_SET=1; shift 2 ;;
            --config=*)
                [ "$CONFIG_SET" -eq 0 ] || usage_error "duplicate --config"
                CONFIG_FILE=${1#*=}; CONFIG_SET=1; shift ;;
            --key)
                need_arg "$1" "$#"
                [ "$KEY_SET" -eq 0 ] || usage_error "duplicate --key"
                KEY_ARG=$2; KEY_SET=1; shift 2 ;;
            --key=*)
                [ "$KEY_SET" -eq 0 ] || usage_error "duplicate --key"
                KEY_ARG=${1#*=}; KEY_SET=1; shift ;;
            --output)
                need_arg "$1" "$#"
                [ "$OUTPUT_SET" -eq 0 ] || usage_error "duplicate --output"
                OUTPUT_FILE=$2; OUTPUT_SET=1; shift 2 ;;
            --output=*)
                [ "$OUTPUT_SET" -eq 0 ] || usage_error "duplicate --output"
                OUTPUT_FILE=${1#*=}; OUTPUT_SET=1; shift ;;
            --expected-sha256)
                need_arg "$1" "$#"
                [ "$EXPECTED_SHA_SET" -eq 0 ] || usage_error "duplicate --expected-sha256"
                EXPECTED_SHA=$2; EXPECTED_SHA_SET=1; shift 2 ;;
            --expected-sha256=*)
                [ "$EXPECTED_SHA_SET" -eq 0 ] || usage_error "duplicate --expected-sha256"
                EXPECTED_SHA=${1#*=}; EXPECTED_SHA_SET=1; shift ;;
            --expected-bytes)
                need_arg "$1" "$#"
                [ "$EXPECTED_BYTES_SET" -eq 0 ] || usage_error "duplicate --expected-bytes"
                EXPECTED_BYTES=$2; EXPECTED_BYTES_SET=1; shift 2 ;;
            --expected-bytes=*)
                [ "$EXPECTED_BYTES_SET" -eq 0 ] || usage_error "duplicate --expected-bytes"
                EXPECTED_BYTES=${1#*=}; EXPECTED_BYTES_SET=1; shift ;;
            *)
                usage_error "unexpected argument for get: $1" ;;
        esac
    done
    [ "$CONFIG_SET" -eq 1 ] || usage_error "--config is required"
    [ "$KEY_SET" -eq 1 ] || usage_error "--key is required"
    [ "$OUTPUT_SET" -eq 1 ] || usage_error "--output is required"
}

parse_list_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --help|-h) usage; exit 0 ;;
            --config)
                need_arg "$1" "$#"
                [ "$CONFIG_SET" -eq 0 ] || usage_error "duplicate --config"
                CONFIG_FILE=$2; CONFIG_SET=1; shift 2 ;;
            --config=*)
                [ "$CONFIG_SET" -eq 0 ] || usage_error "duplicate --config"
                CONFIG_FILE=${1#*=}; CONFIG_SET=1; shift ;;
            --prefix)
                need_arg "$1" "$#"
                [ "$LIST_PREFIX_SET" -eq 0 ] || usage_error "duplicate --prefix"
                LIST_PREFIX_ARG=$2; LIST_PREFIX_SET=1; shift 2 ;;
            --prefix=*)
                [ "$LIST_PREFIX_SET" -eq 0 ] || usage_error "duplicate --prefix"
                LIST_PREFIX_ARG=${1#*=}; LIST_PREFIX_SET=1; shift ;;
            *)
                usage_error "unexpected argument for list: $1" ;;
        esac
    done
    [ "$CONFIG_SET" -eq 1 ] || usage_error "--config is required"
}

cmd_put() {
    local now local_sha actual_bytes actual_sha local_mode reason
    local head_rc
    local -a put_args

    now=$(date +%s)
    case "$now" in
        ''|*[!0-9]*) die "system clock is not a valid epoch" ;;
    esac

    validate_sha_arg "--sha256" "$PUT_SHA_ARG"
    PUT_SHA_ARG=$(sha_lower "$PUT_SHA_ARG")
    PUT_BYTES_ARG=$(validate_bytes_arg "--bytes" "$PUT_BYTES_ARG")
    PUT_RETENTION_ARG=$(validate_retention_days "--retention-days" "$PUT_RETENTION_ARG")
    if [ "$PUT_MODE_SET" -eq 1 ]; then
        validate_mode "--object-lock-mode" "$PUT_MODE_ARG"
        local_mode=$PUT_MODE_ARG
    else
        local_mode=$CFG_MODE
    fi

    [ -n "$LOCAL_FILE" ] || die "--file is required"
    has_control "$LOCAL_FILE" && die "local file path contains control characters"
    [ -L "$LOCAL_FILE" ] && die "local file must not be a symlink: $LOCAL_FILE"
    [ -e "$LOCAL_FILE" ] || die "local file not found: $LOCAL_FILE"
    [ -f "$LOCAL_FILE" ] || die "local file must be a regular file: $LOCAL_FILE"
    [ -r "$LOCAL_FILE" ] || die "local file is not readable: $LOCAL_FILE"

    actual_bytes=$(bytes_of "$LOCAL_FILE") || die "cannot determine local file size"
    [ "$actual_bytes" = "$PUT_BYTES_ARG" ] ||
        die "local file size ($actual_bytes) does not match --bytes ($PUT_BYTES_ARG)"
    if ! local_sha=$(sha256_file "$LOCAL_FILE"); then
        die "cannot compute local file SHA-256 (sha256sum or shasum required)"
    fi
    [ "$local_sha" = "$PUT_SHA_ARG" ] ||
        die "local file SHA-256 ($local_sha) does not match --sha256 ($PUT_SHA_ARG)"

    local add_seconds target_epoch
    add_seconds=$((PUT_RETENTION_ARG * 86400))
    target_epoch=$((now + add_seconds))
    [ "$target_epoch" -le 253402300799 ] || die "retention date is out of range"
    RETAIN_EPOCH=$target_epoch
    RETAIN_ISO=$(epoch_to_utc "$RETAIN_EPOCH") || die "cannot format retain-until timestamp"

    # 1. Check for an existing object first; never overwrite.
    aws_call head-object --bucket "$CFG_BUCKET" --key "$FULL_KEY"
    head_rc=$AWS_RC
    if [ "$head_rc" -eq 0 ]; then
        parse_head_response "$AWS_OUT"
        local stored_sha=""
        if sha_hex_valid "$H_META_SHA256"; then
            stored_sha=$(sha_lower "$H_META_SHA256")
        fi
        reason=""
        if [ -z "$H_VERSION_ID" ]; then
            reason="existing object has no VersionId"
        elif [ -z "$stored_sha" ] || [ "$stored_sha" != "$PUT_SHA_ARG" ]; then
            reason="existing object metadata pgrust-sha256 differs"
        elif [ -z "$H_META_BYTES" ] || ! normalize_uint "$H_META_BYTES" 15 >/dev/null 2>&1 ||
            [ "$(normalize_uint "$H_META_BYTES" 15)" -ne "$PUT_BYTES_ARG" ] ||
            [ -z "$H_CONTENT_LENGTH" ] || [ "$H_CONTENT_LENGTH" -ne "$PUT_BYTES_ARG" ]; then
            reason="existing object bytes differ"
        elif [ "$H_LOCK_MODE" != "$local_mode" ]; then
            reason="existing object lock mode differs"
        elif [ -z "$H_RETAIN_EPOCH" ]; then
            reason="existing object has no Object Lock retain-until date"
        elif [ "$H_RETAIN_EPOCH" -le "$now" ]; then
            reason="existing object Object Lock retention has expired"
        elif [ "$H_RETAIN_EPOCH" -lt "$((RETAIN_EPOCH - RETAIN_TOLERANCE_SECONDS))" ]; then
            reason="existing object Object Lock retention is shorter than requested"
        fi
        if [ -n "$reason" ]; then
            die "existing object at key $FULL_KEY is not identical/adequately locked ($reason); refusing to overwrite"
        fi
        emit_result "put" "exists" "$H_VERSION_ID" "$H_ETAG" "$PUT_SHA_ARG" "$PUT_BYTES_ARG" \
            "$H_LOCK_MODE" "$H_RETAIN_ISO" "true"
        return 0
    fi
    if ! aws_is_not_found; then
        aws_fail "head-object"
    fi

    # 2. Conditional create with Object Lock and metadata.
    put_args=(
        --bucket "$CFG_BUCKET"
        --key "$FULL_KEY"
        --body "$LOCAL_FILE"
        --if-none-match '*'
        --object-lock-mode "$local_mode"
        --object-lock-retain-until-date "$RETAIN_ISO"
        --checksum-algorithm SHA256
        --metadata "pgrust-sha256=$PUT_SHA_ARG,pgrust-bytes=$PUT_BYTES_ARG,pgrust-schema=$OBJECT_SCHEMA"
    )
    if [ "$CFG_KMS_KEY_ID_SET" -eq 1 ]; then
        put_args+=(--server-side-encryption aws:kms --ssekms-key-id "$CFG_KMS_KEY_ID")
    fi
    if [ "$CFG_STORAGE_CLASS_SET" -eq 1 ]; then
        put_args+=(--storage-class "$CFG_STORAGE_CLASS")
    fi
    aws_call put-object "${put_args[@]}"
    if [ "$AWS_RC" -ne 0 ]; then
        if grep -Eqi 'PreconditionFailed|ConditionalRequestConflict|\(409\)' "$AWS_ERR" 2>/dev/null; then
            die "conditional put-object failed (key already exists or concurrent write conflict); refusing to overwrite"
        fi
        if grep -Eqi 'Object Lock|ObjectLock|object-lock' "$AWS_ERR" 2>/dev/null; then
            die "S3 Object Lock is not enabled/configured for bucket $CFG_BUCKET; refusing unlocked write: $(aws_error_text)"
        fi
        if grep -Eqi 'If-None-Match|conditional' "$AWS_ERR" 2>/dev/null &&
            grep -Eqi 'NotImplemented|InvalidRequest|\(501\)|not supported|unsupported' "$AWS_ERR" 2>/dev/null; then
            die "conditional put-object (If-None-Match '*') is not supported by this S3 endpoint; refusing non-atomic overwrite"
        fi
        aws_fail "put-object"
    fi

    # 3. Fetch and verify proof from head-object (never trust put output).
    aws_call head-object --bucket "$CFG_BUCKET" --key "$FULL_KEY"
    if [ "$AWS_RC" -ne 0 ]; then
        aws_fail "head-object (after put-object; object may exist and must be inspected)"
    fi
    parse_head_response "$AWS_OUT"

    local stored_sha=""
    if sha_hex_valid "$H_META_SHA256"; then
        stored_sha=$(sha_lower "$H_META_SHA256")
    fi
    reason=""
    if [ -z "$H_VERSION_ID" ]; then
        reason="head-object returned no VersionId"
    elif [ "$H_LOCK_MODE" != "$local_mode" ]; then
        reason="head-object ObjectLockMode does not match requested $local_mode (got ${H_LOCK_MODE:-none})"
    elif [ -z "$H_RETAIN_EPOCH" ]; then
        reason="head-object returned no valid ObjectLockRetainUntilDate (Object Lock may not be enabled)"
    elif [ "$H_RETAIN_EPOCH" -le "$now" ]; then
        reason="head-object retention date is not in the future"
    elif [ "$H_RETAIN_EPOCH" -lt "$((RETAIN_EPOCH - RETAIN_TOLERANCE_SECONDS))" ]; then
        reason="head-object retention date is shorter than requested"
    elif [ -z "$H_CONTENT_LENGTH" ] || ! normalize_uint "$H_CONTENT_LENGTH" 15 >/dev/null 2>&1 ||
        [ "$(normalize_uint "$H_CONTENT_LENGTH" 15)" -ne "$PUT_BYTES_ARG" ]; then
        reason="head-object ContentLength does not match --bytes"
    elif [ -z "$stored_sha" ] || [ "$stored_sha" != "$PUT_SHA_ARG" ]; then
        reason="head-object metadata pgrust-sha256 does not match --sha256"
    elif [ -z "$H_META_BYTES" ] || ! normalize_uint "$H_META_BYTES" 15 >/dev/null 2>&1 ||
        [ "$(normalize_uint "$H_META_BYTES" 15)" -ne "$PUT_BYTES_ARG" ]; then
        reason="head-object metadata pgrust-bytes does not match --bytes"
    fi
    if [ -n "$reason" ]; then
        die "put-object verification failed (worm_proven=false): $reason"
    fi

    emit_result "put" "stored" "$H_VERSION_ID" "$H_ETAG" "$PUT_SHA_ARG" "$PUT_BYTES_ARG" \
        "$H_LOCK_MODE" "$H_RETAIN_ISO" "true"
}

cmd_stat() {
    aws_call head-object --bucket "$CFG_BUCKET" --key "$FULL_KEY"
    if [ "$AWS_RC" -ne 0 ]; then
        if aws_is_not_found; then
            die "object not found: $FULL_KEY"
        fi
        aws_fail "head-object"
    fi
    parse_head_response "$AWS_OUT"
    evaluate_head_proof
    emit_result "stat" "present" "$H_VERSION_ID" "$H_ETAG" "$PROOF_SHA_OUT" "$PROOF_BYTES_OUT" \
        "$PROOF_LOCK_MODE_OUT" "$PROOF_RETAIN_OUT" "$PROOF_WORM_PROVEN"
}

cmd_get() {
    local out_dir out_base out_dir_real actual_bytes actual_sha
    local etag_use version_use final_status
    local head_meta_sha=""

    has_control "$OUTPUT_FILE" && die "output path contains control characters"
    [ -n "$OUTPUT_FILE" ] || die "--output must not be empty"
    case "$OUTPUT_FILE" in
        */) die "--output must name a file, not a directory" ;;
    esac
    out_dir=$(dirname -- "$OUTPUT_FILE")
    out_base=$(basename -- "$OUTPUT_FILE")
    case "$out_base" in
        ''|.|..) die "--output must name a file" ;;
    esac
    [ -d "$out_dir" ] || die "output parent directory does not exist: $out_dir"
    out_dir_real=$(cd -P -- "$out_dir" && pwd -P) || die "cannot resolve output parent directory: $out_dir"
    OUTPUT_FILE="$out_dir_real/$out_base"
    [ -L "$OUTPUT_FILE" ] && die "output target must not be a symlink: $OUTPUT_FILE"
    if [ -e "$OUTPUT_FILE" ]; then
        [ -f "$OUTPUT_FILE" ] || die "output target exists and is not a regular file: $OUTPUT_FILE"
    fi
    if [ "$EXPECTED_SHA_SET" -eq 1 ]; then
        validate_sha_arg "--expected-sha256" "$EXPECTED_SHA"
        EXPECTED_SHA=$(sha_lower "$EXPECTED_SHA")
    fi
    if [ "$EXPECTED_BYTES_SET" -eq 1 ]; then
        EXPECTED_BYTES=$(validate_bytes_arg "--expected-bytes" "$EXPECTED_BYTES")
    fi

    aws_call head-object --bucket "$CFG_BUCKET" --key "$FULL_KEY"
    if [ "$AWS_RC" -ne 0 ]; then
        if aws_is_not_found; then
            die "object not found: $FULL_KEY"
        fi
        aws_fail "head-object"
    fi
    parse_head_response "$AWS_OUT"
    evaluate_head_proof
    if [ -n "$H_META_SHA256" ]; then
        sha_hex_valid "$H_META_SHA256" || die "head-object metadata pgrust-sha256 is invalid"
        head_meta_sha=$(sha_lower "$H_META_SHA256")
    fi
    if [ -n "$H_META_BYTES" ]; then
        normalize_uint "$H_META_BYTES" 15 >/dev/null 2>&1 ||
            die "head-object metadata pgrust-bytes is invalid"
    fi

    GET_TMP=$(mktemp "$out_dir_real/.pgrust-worm-get.XXXXXX") ||
        die "cannot create private temp file in output directory"
    chmod 600 "$GET_TMP"

    local -a get_args
    get_args=(--bucket "$CFG_BUCKET" --key "$FULL_KEY")
    if [ -n "$H_VERSION_ID" ]; then
        get_args+=(--version-id "$H_VERSION_ID")
    fi
    get_args+=("$GET_TMP")
    aws_call get-object "${get_args[@]}"
    if [ "$AWS_RC" -ne 0 ]; then
        rm -f -- "$GET_TMP"
        GET_TMP=""
        aws_fail "get-object"
    fi
    parse_get_response "$AWS_OUT"

    if [ -n "$H_VERSION_ID" ] && [ -n "$G_VERSION_ID" ] && [ "$H_VERSION_ID" != "$G_VERSION_ID" ]; then
        rm -f -- "$GET_TMP"
        GET_TMP=""
        die "get-object VersionId does not match head-object VersionId"
    fi

    [ -f "$GET_TMP" ] && [ ! -L "$GET_TMP" ] || die "download target is not a regular non-symlink file"
    actual_bytes=$(bytes_of "$GET_TMP") || die "cannot determine downloaded file size"
    if ! actual_sha=$(sha256_file "$GET_TMP"); then
        rm -f -- "$GET_TMP"
        GET_TMP=""
        die "cannot compute downloaded file SHA-256"
    fi

    if [ "$EXPECTED_BYTES_SET" -eq 1 ] && [ "$actual_bytes" != "$EXPECTED_BYTES" ]; then
        rm -f -- "$GET_TMP"; GET_TMP=""
        die "downloaded bytes ($actual_bytes) do not match --expected-bytes ($EXPECTED_BYTES)"
    fi
    if [ "$EXPECTED_SHA_SET" -eq 1 ] && [ "$actual_sha" != "$EXPECTED_SHA" ]; then
        rm -f -- "$GET_TMP"; GET_TMP=""
        die "downloaded SHA-256 ($actual_sha) does not match --expected-sha256"
    fi
    if [ -n "$head_meta_sha" ] && [ "$actual_sha" != "$head_meta_sha" ]; then
        rm -f -- "$GET_TMP"; GET_TMP=""
        die "downloaded SHA-256 does not match stored pgrust-sha256 metadata"
    fi
    if [ -n "$H_META_BYTES" ] &&
        [ "$(normalize_uint "$H_META_BYTES" 15)" -ne "$actual_bytes" ]; then
        rm -f -- "$GET_TMP"; GET_TMP=""
        die "downloaded bytes do not match stored pgrust-bytes metadata"
    fi
    if [ -n "$H_CONTENT_LENGTH" ] && [ "$H_CONTENT_LENGTH" -ne "$actual_bytes" ]; then
        rm -f -- "$GET_TMP"; GET_TMP=""
        die "downloaded bytes do not match head-object ContentLength"
    fi
    if [ -n "$G_CONTENT_LENGTH" ] && [ "$G_CONTENT_LENGTH" -ne "$actual_bytes" ]; then
        rm -f -- "$GET_TMP"; GET_TMP=""
        die "downloaded bytes do not match get-object ContentLength"
    fi

    # Metadata proof requires stored sha/bytes metadata that matches actual bytes.
    if [ "$PROOF_WORM_PROVEN" = "true" ] && [ -n "$head_meta_sha" ] &&
        [ "$actual_sha" = "$head_meta_sha" ] && [ -n "$H_META_BYTES" ] &&
        [ "$(normalize_uint "$H_META_BYTES" 15)" -eq "$actual_bytes" ]; then
        PROOF_WORM_PROVEN="true"
    else
        PROOF_WORM_PROVEN="false"
    fi

    version_use=$G_VERSION_ID
    if [ -z "$version_use" ]; then
        version_use=$H_VERSION_ID
    fi
    etag_use=$G_ETAG
    if [ -z "$etag_use" ]; then
        etag_use=$H_ETAG
    fi

    if [ -L "$OUTPUT_FILE" ]; then
        rm -f -- "$GET_TMP"; GET_TMP=""
        die "output target must not be a symlink: $OUTPUT_FILE"
    fi
    if [ -e "$OUTPUT_FILE" ]; then
        [ -f "$OUTPUT_FILE" ] || { rm -f -- "$GET_TMP"; GET_TMP=""; die "output target exists and is not a regular file"; }
        local dest_bytes dest_sha
        dest_bytes=$(bytes_of "$OUTPUT_FILE") || { rm -f -- "$GET_TMP"; GET_TMP=""; die "cannot stat existing output target"; }
        if [ "$dest_bytes" = "$actual_bytes" ]; then
            if dest_sha=$(sha256_file "$OUTPUT_FILE") && [ "$dest_sha" = "$actual_sha" ]; then
                rm -f -- "$GET_TMP"
                GET_TMP=""
                emit_result "get" "exists" "$version_use" "$etag_use" "$actual_sha" "$actual_bytes" \
                    "$PROOF_LOCK_MODE_OUT" "$PROOF_RETAIN_OUT" "$PROOF_WORM_PROVEN"
                return 0
            fi
        fi
        rm -f -- "$GET_TMP"
        GET_TMP=""
        die "output target exists with differing content; refusing to overwrite: $OUTPUT_FILE"
    fi

    fsync_path "$GET_TMP" || die "failed to fsync downloaded temp file"
    chmod 600 "$GET_TMP"
    if ! ln -- "$GET_TMP" "$OUTPUT_FILE" 2>/dev/null; then
        # Race-safe no-overwrite publish: either another identical writer won
        # or a differing/symlink target appeared; re-evaluate without overwrite.
        if [ -L "$OUTPUT_FILE" ]; then
            rm -f -- "$GET_TMP"; GET_TMP=""
            die "output target became a symlink; refusing to overwrite"
        fi
        if [ -f "$OUTPUT_FILE" ]; then
            local race_bytes race_sha
            race_bytes=$(bytes_of "$OUTPUT_FILE" || true)
            if [ "$race_bytes" = "$actual_bytes" ] &&
                race_sha=$(sha256_file "$OUTPUT_FILE" 2>/dev/null || true) &&
                [ "$race_sha" = "$actual_sha" ]; then
                rm -f -- "$GET_TMP"; GET_TMP=""
                emit_result "get" "exists" "$version_use" "$etag_use" "$actual_sha" "$actual_bytes" \
                    "$PROOF_LOCK_MODE_OUT" "$PROOF_RETAIN_OUT" "$PROOF_WORM_PROVEN"
                return 0
            fi
        fi
        rm -f -- "$GET_TMP"; GET_TMP=""
        die "failed to atomically publish output without overwrite: $OUTPUT_FILE"
    fi
    rm -f -- "$GET_TMP"
    GET_TMP=""
    fsync_path "$out_dir_real" >/dev/null 2>&1 || true
    final_status="downloaded"
    emit_result "get" "$final_status" "$version_use" "$etag_use" "$actual_sha" "$actual_bytes" \
        "$PROOF_LOCK_MODE_OUT" "$PROOF_RETAIN_OUT" "$PROOF_WORM_PROVEN"
}

cmd_list() {
    local sub_prefix page msg full_prefix
    local -a list_args
    sub_prefix=""
    if [ "$LIST_PREFIX_SET" -eq 1 ]; then
        validate_prefix_value "--prefix" "$LIST_PREFIX_ARG" 512
        sub_prefix=$LIST_PREFIX_ARG
    fi
    if [ -n "$CFG_PREFIX" ] && [ -n "$sub_prefix" ]; then
        case "$sub_prefix" in
            "$CFG_PREFIX"|"$CFG_PREFIX"/*) full_prefix=$sub_prefix ;;
            *) full_prefix="$CFG_PREFIX/$sub_prefix" ;;
        esac
    elif [ -n "$CFG_PREFIX" ]; then
        full_prefix="$CFG_PREFIX/"
    else
        full_prefix=$sub_prefix
    fi
    [ "${#full_prefix}" -le 1024 ] || die "list prefix is too long (max 1024)"

    LIST_OBJECTS_FILE="$TMP_ROOT/list.objects.jsonl"
    : > "$LIST_OBJECTS_FILE"
    : > "$TMP_ROOT/list.tokens"
    LIST_TOKEN=""
    page=0
    while :; do
        page=$((page + 1))
        [ "$page" -le "$MAX_LIST_PAGES" ] ||
            die "aws list-objects-v2 exceeded maximum page bound ($MAX_LIST_PAGES)"
        list_args=(--bucket "$CFG_BUCKET")
        if [ -n "$full_prefix" ]; then
            list_args+=(--prefix "$full_prefix")
        fi
        list_args+=(--max-keys 1000)
        if [ -n "$LIST_TOKEN" ]; then
            list_args+=(--continuation-token "$LIST_TOKEN")
        fi
        aws_call list-objects-v2 "${list_args[@]}"
        if [ "$AWS_RC" -ne 0 ]; then
            aws_fail "list-objects-v2"
        fi
        parse_list_response "$AWS_OUT"
        if [ "$LIST_TRUNCATED" = "1" ]; then
            [ -n "$LIST_NEXT_TOKEN" ] ||
                die "truncated list-objects-v2 response missing NextContinuationToken"
            if grep -Fxq -e "$LIST_NEXT_TOKEN" "$TMP_ROOT/list.tokens" 2>/dev/null; then
                die "aws list-objects-v2 repeated continuation token; refusing pagination loop"
            fi
            printf '%s\n' "$LIST_NEXT_TOKEN" >> "$TMP_ROOT/list.tokens"
            LIST_TOKEN=$LIST_NEXT_TOKEN
        else
            break
        fi
    done

    if ! perl "$PERL_HELPER" wrap-list "$LIST_OBJECTS_FILE" > "$TMP_ROOT/list.out" 2> "$TMP_ROOT/helper.err"; then
        msg=$(tr '\r\n\t' '   ' < "$TMP_ROOT/helper.err" | cut -c 1-300)
        die "failed to encode list result JSON: $msg"
    fi
    cat "$TMP_ROOT/list.out"
}

# --- main -------------------------------------------------------------------

if [ "$#" -lt 1 ]; then
    usage_error "missing subcommand"
fi
SUBCMD=$1
shift
case "$SUBCMD" in
    --help|-h)
        usage
        exit 0
        ;;
    put)
        parse_put_args "$@"
        load_config "$CONFIG_FILE"
        build_full_key "$KEY_ARG"
        cmd_put
        ;;
    stat)
        parse_stat_args "$@"
        load_config "$CONFIG_FILE"
        build_full_key "$KEY_ARG"
        cmd_stat
        ;;
    get)
        parse_get_args "$@"
        load_config "$CONFIG_FILE"
        build_full_key "$KEY_ARG"
        cmd_get
        ;;
    list)
        parse_list_args "$@"
        load_config "$CONFIG_FILE"
        cmd_list
        ;;
    *)
        usage_error "unknown subcommand: $SUBCMD"
        ;;
esac
