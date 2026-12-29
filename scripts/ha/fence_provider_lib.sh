#!/bin/bash
# Shared helpers for pgrust HA external fencing provider adapters (W252).
#
# Contract: docs/production/ha-fencing-providers.md
#
# Sourced by fence_provider_{redfish,ipmi,ssh}.sh. Provides:
#   - safe PATH sanitization (the supervisor runs providers with env_clear)
#   - private temp dir + cleanup traps
#   - PGRUST_FENCE_* contract parsing/validation
#   - strict owner-only 0600 non-symlink config/secret/trust file checks
#   - strict JSON/key=value provider config parser (Perl core JSON::PP)
#   - bounded child execution helper
#   - tool resolution and safe identifier validation
#
# Nothing in this library prints secret values to stdout/stderr or logs.

fence_sanitize_path() {
    local old_path=${PATH:-}
    local new_path=""
    local rest="$old_path"
    local item=""
    while [ -n "$rest" ]; do
        case "$rest" in
            *:*) item=${rest%%:*}; rest=${rest#*:} ;;
            *) item=$rest; rest="" ;;
        esac
        case "$item" in
            ''|.) continue ;;
        esac
        if [ -z "$new_path" ]; then
            new_path=$item
        else
            new_path="$new_path:$item"
        fi
    done
    if [ -z "$new_path" ]; then
        new_path="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
    fi
    PATH=$new_path
    export PATH
}

fence_sanitize_path

FENCE_TMP=""
FENCE_CFG_KEYS=()
FENCE_CFG_VALS=()
FENCE_TOOL_PATH=""
FENCE_CLUSTER=""
FENCE_NODE=""
FENCE_TERM=""
FENCE_NEW_TERM=""
FENCE_REASON=""
FENCE_PARSER_READY=0

fence_die() {
    printf '%s: error: %s\n' "${SCRIPT_NAME:-fence-provider}" "$*" >&2
    exit 1
}

fence_usage_error() {
    printf '%s: usage error: %s\n' "${SCRIPT_NAME:-fence-provider}" "$*" >&2
    exit 2
}

fence_has_control() {
    [[ "$1" =~ [[:cntrl:]] ]]
}

fence_cleanup() {
    if [ -n "${FENCE_TMP:-}" ] && [ -d "$FENCE_TMP" ]; then
        rm -rf -- "$FENCE_TMP"
    fi
    FENCE_TMP=""
}

fence_init() {
    umask 077
    local base="${TMPDIR:-/tmp}"
    case "$base" in
        /*) ;;
        *) base=/tmp ;;
    esac
    case "$base/" in
        *//*|*/./*|*/../*) base=/tmp ;;
    esac
    FENCE_TMP=$(mktemp -d "$base/pgrust-ha-fence.XXXXXX") ||
        fence_die "cannot create private temp directory"
    trap 'rc=$?; fence_cleanup; exit "$rc"' EXIT
    trap 'fence_cleanup; exit 129' HUP
    trap 'fence_cleanup; exit 130' INT
    trap 'fence_cleanup; exit 143' TERM
    command -v perl >/dev/null 2>&1 ||
        fence_die "perl is required (core JSON::PP)"
    perl -MJSON::PP -e 1 >/dev/null 2>&1 ||
        fence_die "perl core JSON::PP module is required"
}

fence_validate_safe_id() {
    local name=$1 value=$2
    [ -n "$value" ] || fence_die "$name must not be empty"
    [ "${#value}" -le 128 ] || fence_die "$name is too long (max 128 bytes)"
    fence_has_control "$value" && fence_die "$name contains control characters"
    [ "$value" != "." ] && [ "$value" != ".." ] ||
        fence_die "$name must not be . or .."
    [[ "$value" =~ ^[A-Za-z0-9._-]+$ ]] ||
        fence_die "$name may only contain [A-Za-z0-9._-]"
}

fence_require_abs_path() {
    local name=$1 value=$2
    [ -n "$value" ] || fence_die "$name is required"
    [ "${#value}" -le 4096 ] || fence_die "$name is too long"
    fence_has_control "$value" && fence_die "$name contains control characters"
    case "$value" in
        /*) ;;
        *) fence_die "$name must be an absolute path" ;;
    esac
    case "$value/" in
        *//*|*/./*|*/../*) fence_die "$name contains an empty, . or .. path component" ;;
    esac
}

fence_parse_env() {
    [ "${PGRUST_FENCE_CLUSTER+x}" = "x" ] ||
        fence_die "missing PGRUST_FENCE_CLUSTER"
    [ "${PGRUST_FENCE_NODE+x}" = "x" ] ||
        fence_die "missing PGRUST_FENCE_NODE"
    [ "${PGRUST_FENCE_TERM+x}" = "x" ] ||
        fence_die "missing PGRUST_FENCE_TERM"
    [ "${PGRUST_FENCE_NEW_TERM+x}" = "x" ] ||
        fence_die "missing PGRUST_FENCE_NEW_TERM"
    [ "${PGRUST_FENCE_REASON+x}" = "x" ] ||
        fence_die "missing PGRUST_FENCE_REASON"

    FENCE_CLUSTER=$PGRUST_FENCE_CLUSTER
    FENCE_NODE=$PGRUST_FENCE_NODE
    fence_validate_safe_id "PGRUST_FENCE_CLUSTER" "$FENCE_CLUSTER"
    fence_validate_safe_id "PGRUST_FENCE_NODE" "$FENCE_NODE"

    FENCE_TERM=$PGRUST_FENCE_TERM
    FENCE_NEW_TERM=$PGRUST_FENCE_NEW_TERM
    case "$FENCE_TERM" in
        ''|*[!0-9]*) fence_die "PGRUST_FENCE_TERM must be an unsigned integer" ;;
    esac
    case "$FENCE_NEW_TERM" in
        ''|*[!0-9]*) fence_die "PGRUST_FENCE_NEW_TERM must be an unsigned integer" ;;
    esac
    [ "${#FENCE_TERM}" -le 20 ] || fence_die "PGRUST_FENCE_TERM is too long"
    [ "${#FENCE_NEW_TERM}" -le 20 ] || fence_die "PGRUST_FENCE_NEW_TERM is too long"

    FENCE_REASON=${PGRUST_FENCE_REASON}
    [ "${#FENCE_REASON}" -le 4096 ] || fence_die "PGRUST_FENCE_REASON is too long"
    fence_has_control "$FENCE_REASON" &&
        fence_die "PGRUST_FENCE_REASON contains control characters"
    return 0
}

fence_file_mode() {
    if stat -c '%a' "$1" >/dev/null 2>&1; then
        stat -c '%a' "$1"
    else
        stat -f '%Lp' "$1"
    fi
}

fence_file_uid() {
    if stat -c '%u' "$1" >/dev/null 2>&1; then
        stat -c '%u' "$1"
    else
        stat -f '%u' "$1"
    fi
}

fence_file_size() {
    wc -c < "$1" | tr -d '[:space:]'
}

fence_require_config_file() {
    local path=$1 mode=""
    fence_require_abs_path "config file" "$path"
    [ -L "$path" ] && fence_die "config file must not be a symlink"
    [ -e "$path" ] || fence_die "config file not found: $path"
    [ -f "$path" ] || fence_die "config file must be a regular file: $path"
    mode=$(fence_file_mode "$path") || fence_die "cannot stat config file: $path"
    [ "$mode" = "600" ] ||
        fence_die "config file mode must be 0600 (got $mode): $path"
    [ "$(fence_file_uid "$path")" = "$(id -u)" ] ||
        fence_die "config file must be owned by the current user: $path"
    local size
    size=$(fence_file_size "$path") || fence_die "cannot size config file: $path"
    [ "$size" -gt 0 ] || fence_die "config file is empty: $path"
    [ "$size" -le 65536 ] || fence_die "config file is too large (max 65536 bytes)"
}

fence_require_secret_file() {
    local path=$1 label=$2 mode=""
    fence_require_abs_path "$label" "$path"
    [ -L "$path" ] && fence_die "$label must not be a symlink"
    [ -e "$path" ] || fence_die "$label not found: $path"
    [ -f "$path" ] || fence_die "$label must be a regular file: $path"
    mode=$(fence_file_mode "$path") || fence_die "cannot stat $label: $path"
    [ "$mode" = "600" ] ||
        fence_die "$label mode must be 0600 (got $mode): $path"
    [ "$(fence_file_uid "$path")" = "$(id -u)" ] ||
        fence_die "$label must be owned by the current user: $path"
    local size
    size=$(fence_file_size "$path") || fence_die "cannot size $label: $path"
    [ "$size" -gt 0 ] || fence_die "$label is empty: $path"
    [ "$size" -le 65536 ] || fence_die "$label is too large (max 65536 bytes)"
}

fence_require_trust_file() {
    local path=$1 label=$2 mode="" uid="" euid="" m=0
    fence_require_abs_path "$label" "$path"
    [ -L "$path" ] && fence_die "$label must not be a symlink"
    [ -e "$path" ] || fence_die "$label not found: $path"
    [ -f "$path" ] || fence_die "$label must be a regular file: $path"
    mode=$(fence_file_mode "$path") || fence_die "cannot stat $label: $path"
    m=$((8#$mode))
    [ $((m & 8#022)) -eq 0 ] ||
        fence_die "$label must not be group or world writable (mode $mode): $path"
    uid=$(fence_file_uid "$path") || fence_die "cannot stat $label: $path"
    euid=$(id -u)
    [ "$uid" = "$euid" ] || [ "$uid" = "0" ] ||
        fence_die "$label must be owned by the current user or root: $path"
    local size
    size=$(fence_file_size "$path") || fence_die "cannot size $label: $path"
    [ "$size" -gt 0 ] || fence_die "$label is empty: $path"
    [ "$size" -le 1048576 ] || fence_die "$label is too large"
}

fence_read_secret_file() {
    local path=$1 label=$2
    fence_require_secret_file "$path" "$label"
    local value
    value=$(perl -e '
        my $path = shift;
        open my $fh, "<:raw", $path or exit 1;
        my $line = <$fh>;
        exit 1 unless defined $line;
        $line =~ s/\r?\n\z//;
        exit 1 if length($line) == 0 || length($line) > 4096;
        exit 1 if $line =~ /[\x00-\x1f\x7f]/;
        print $line;
    ' "$path" 2>/dev/null) || fence_die "$label content is invalid or empty"
    printf '%s' "$value"
}

fence_resolve_tool() {
    local spec=$1 label=$2 found=""
    [ -n "$spec" ] || fence_die "$label must not be empty"
    fence_has_control "$spec" && fence_die "$label contains control characters"
    case "$spec" in
        */*)
            fence_require_abs_path "$label" "$spec"
            [ -f "$spec" ] || fence_die "$label not found: $spec"
            [ -x "$spec" ] || fence_die "$label is not executable: $spec"
            # shellcheck disable=SC2034
            FENCE_TOOL_PATH=$spec
            ;;
        -*)
            fence_die "$label must not start with '-'"
            ;;
        *)
            [[ "$spec" =~ ^[A-Za-z0-9._-]+$ ]] ||
                fence_die "$label contains unsupported characters"
            found=$(type -P "$spec" 2>/dev/null || true)
            [ -n "$found" ] || fence_die "$label command not found: $spec"
            [ -x "$found" ] || fence_die "$label is not executable: $found"
            # shellcheck disable=SC2034
            FENCE_TOOL_PATH=$found
            ;;
    esac
}

fence_write_parser_helper() {
    local helper="$FENCE_TMP/parse_config.pl"
    cat > "$helper" <<'PERL'
use strict;
use warnings;
use JSON::PP;

sub fail {
    my ($msg) = @_;
    print STDERR $msg . "\n";
    exit 1;
}

sub has_control {
    my ($s) = @_;
    return 1 if !defined $s;
    return $s =~ /[\x00-\x1f\x7f]/ ? 1 : 0;
}

sub safe_id {
    my ($id, $label) = @_;
    fail("$label is empty") if !defined $id || $id eq '';
    fail("$label is too long") if length($id) > 128;
    fail("$label contains control characters") if has_control($id);
    fail("$label must not be . or ..") if $id eq '.' || $id eq '..';
    fail("$label contains unsupported characters")
        unless $id =~ /\A[A-Za-z0-9._-]+\z/;
}

my %fields_for = (
    redfish => {
        settings => {
            username => 'str',
            password_file => 'str',
            ca_file => 'str',
            insecure_tls => 'bool',
            reset_type => 'str',
            request_timeout_seconds => 'int',
            verify_timeout_seconds => 'int',
            poll_interval_seconds => 'int',
            curl_bin => 'str',
        },
        node => {
            endpoint => 'str',
            system_id => 'str',
        },
    },
    ipmi => {
        settings => {
            username => 'str',
            password_file => 'str',
            interface => 'str',
            cipher_suite => 'int',
            power_action => 'str',
            request_timeout_seconds => 'int',
            verify_timeout_seconds => 'int',
            poll_interval_seconds => 'int',
            ipmitool_bin => 'str',
        },
        node => {
            host => 'str',
        },
    },
    ssh => {
        settings => {
            user => 'str',
            identity_file => 'str',
            known_hosts_file => 'str',
            process_user => 'str',
            process_name => 'str',
            request_timeout_seconds => 'int',
            connect_timeout_seconds => 'int',
            verify_timeout_seconds => 'int',
            poll_interval_seconds => 'int',
            ssh_bin => 'str',
        },
        node => {
            host => 'str',
            port => 'int',
        },
    },
);

my %providers = map { $_ => 1 } qw(redfish ipmi ssh);

sub norm_value {
    my ($ctx, $name, $v, $type, $from_kv) = @_;
    fail("$ctx field $name is required") unless defined $v;
    if ($type eq 'bool') {
        if (ref $v) {
            return $v ? 'true' : 'false' if ref($v) eq 'JSON::PP::Boolean';
            fail("$ctx field $name must be a boolean");
        }
        if ($from_kv && ($v eq 'true' || $v eq 'false')) {
            return $v;
        }
        fail("$ctx field $name must be a boolean");
    }
    fail("$ctx field $name must be a scalar") if ref $v;
    my $s = "$v";
    fail("$ctx field $name contains control characters") if has_control($s);
    if ($type eq 'int') {
        fail("$ctx field $name must be a non-negative integer")
            unless $s =~ /\A(0|[1-9][0-9]*)\z/;
        return $s;
    }
    fail("$ctx field $name is too long") if length($s) > 4096;
    fail("$ctx field $name must not be empty") if length($s) == 0;
    return $s;
}

sub validate_settings {
    my ($provider, $hash, $from_kv) = @_;
    fail("provider section must be an object") unless ref($hash) eq 'HASH';
    my $allowed = $fields_for{$provider}{settings};
    my %out;
    for my $k (sort keys %$hash) {
        fail("unknown config field") unless exists $allowed->{$k};
        $out{$k} = norm_value($provider, $k, $hash->{$k}, $allowed->{$k}, $from_kv);
    }
    return %out;
}

sub validate_node {
    my ($provider, $hash, $from_kv) = @_;
    fail("node entry must be an object") unless ref($hash) eq 'HASH';
    my $allowed = $fields_for{$provider}{node};
    my %out;
    for my $k (sort keys %$hash) {
        fail("unknown node config field") unless exists $allowed->{$k};
        $out{$k} = norm_value("$provider node", $k, $hash->{$k}, $allowed->{$k}, $from_kv);
    }
    return %out;
}

my ($want_provider, $want_cluster, $want_node) = @ARGV;
fail("internal config parser arguments missing")
    unless defined $want_provider && defined $want_cluster && defined $want_node;
fail("unknown provider") unless $providers{$want_provider};
safe_id($want_cluster, "cluster id");
safe_id($want_node, "node id");

local $/;
my $data = <STDIN>;
$data = '' unless defined $data;
fail("config contains NUL byte") if index($data, "\0") >= 0;
fail("config too large") if length($data) > 65536;
fail("empty config") if $data !~ /\S/;

my %all; # provider => { settings => {}, clusters => { c => { n => {} } } }

if ($data =~ /^\s*\{/) {
    my $j = eval { JSON::PP->new->decode($data) };
    fail("invalid JSON config") if $@;
    fail("JSON config must be an object") unless ref($j) eq 'HASH';
    for my $k (keys %$j) {
        fail("unknown top-level config field")
            unless $k eq 'schema' || $k eq 'providers';
    }
    my $schema = $j->{schema};
    fail("config schema is required")
        unless defined $schema && !ref $schema && $schema eq 'pgrust-ha-fencing-providers-v1';
    my $prov = $j->{providers};
    fail("providers must be an object") unless ref($prov) eq 'HASH';
    fail("providers must not be empty") unless keys %$prov;
    for my $p (keys %$prov) {
        fail("unknown provider section") unless $providers{$p};
        my $ps = $prov->{$p};
        fail("provider section must be an object") unless ref($ps) eq 'HASH';
        my %settings_hash;
        my $clusters;
        for my $k (keys %$ps) {
            if ($k eq 'clusters') {
                $clusters = $ps->{$k};
            } else {
                $settings_hash{$k} = $ps->{$k};
            }
        }
        my %settings = validate_settings($p, \%settings_hash, 0);
        fail("provider clusters must be an object") unless ref($clusters) eq 'HASH';
        fail("provider clusters must not be empty") unless keys %$clusters;
        my %clusters_out;
        for my $cid (keys %$clusters) {
            safe_id($cid, "cluster id");
            my $cs = $clusters->{$cid};
            fail("cluster entry must be an object") unless ref($cs) eq 'HASH';
            for my $k (keys %$cs) {
                fail("unknown cluster config field") unless $k eq 'nodes';
            }
            my $nodes = $cs->{nodes};
            fail("cluster nodes must be an object") unless ref($nodes) eq 'HASH';
            fail("cluster nodes must not be empty") unless keys %$nodes;
            my %nodes_out;
            for my $nid (keys %$nodes) {
                safe_id($nid, "node id");
                my %nf = validate_node($p, $nodes->{$nid}, 0);
                $nodes_out{$nid} = \%nf;
            }
            $clusters_out{$cid} = \%nodes_out;
        }
        $all{$p} = { settings => \%settings, clusters => \%clusters_out };
    }
} else {
    my %top;
    my %nodes; # "$cid/$nid" => { field => value }
    my %seen;
    my $provider = '';
    my $schema = '';
    my $lineno = 0;
    for my $line (split /\n/, $data) {
        $lineno++;
        $line =~ s/\r\z//;
        next if $line =~ /^\s*$/ || $line =~ /^\s*#/;
        fail("invalid key=value config line $lineno")
            unless $line =~ /\A([A-Za-z_][A-Za-z0-9_.\/-]*)=(.*)\z/;
        my ($k, $v) = ($1, $2);
        fail("config value contains control characters on line $lineno")
            if has_control($v);
        fail("duplicate config field on line $lineno") if $seen{$k}++;
        if ($k eq 'schema') {
            $schema = $v;
        } elsif ($k eq 'provider') {
            $provider = $v;
        } elsif ($k =~ /\Anode\.(.+)\/(.+)\.([A-Za-z_][A-Za-z0-9_]*)\z/) {
            my ($cid, $nid, $field) = ($1, $2, $3);
            safe_id($cid, "cluster id");
            safe_id($nid, "node id");
            $nodes{"$cid/$nid"}{$field} = $v;
        } else {
            $top{$k} = $v;
        }
    }
    fail("config schema is required or invalid")
        unless $schema eq 'pgrust-ha-fencing-providers-v1';
    fail("provider is required or unknown") unless $providers{$provider};
    my %settings = validate_settings($provider, \%top, 1);
    my %clusters_out;
    for my $key (keys %nodes) {
        my ($cid, $nid) = split m{/}, $key, 2;
        my %nf = validate_node($provider, $nodes{$key}, 1);
        $clusters_out{$cid}{$nid} = \%nf;
    }
    $all{$provider} = { settings => \%settings, clusters => \%clusters_out };
}

fail("config has no section for provider $want_provider")
    unless exists $all{$want_provider};
my $section = $all{$want_provider};
fail("node mapping not found for cluster/node")
    unless exists $section->{clusters}{$want_cluster}
        && exists $section->{clusters}{$want_cluster}{$want_node};
my $node = $section->{clusters}{$want_cluster}{$want_node};

my @out;
for my $k (sort keys %{$section->{settings}}) {
    push @out, $k, $section->{settings}{$k};
}
for my $k (sort keys %$node) {
    push @out, "node.$k", $node->{$k};
}
for my $i (0 .. $#out) {
    print $out[$i], "\0";
}
exit 0;
PERL
    chmod 600 "$helper"
    FENCE_PARSER_READY=1
}

fence_load_config() {
    local provider=$1 path=$2 msg=""
    fence_require_config_file "$path"
    [ "$FENCE_PARSER_READY" -eq 1 ] || fence_write_parser_helper
    local out="$FENCE_TMP/cfg.nul"
    local err="$FENCE_TMP/cfg.err"
    : > "$out"
    : > "$err"
    if ! perl "$FENCE_TMP/parse_config.pl" "$provider" "$FENCE_CLUSTER" "$FENCE_NODE" \
        < "$path" > "$out" 2> "$err"; then
        msg=$(tr '\r\n\t' '   ' < "$err" | cut -c 1-300)
        fence_die "invalid config: $msg"
    fi
    FENCE_CFG_KEYS=()
    FENCE_CFG_VALS=()
    local k="" v=""
    while IFS= read -r -d '' k; do
        if ! IFS= read -r -d '' v; then
            fence_die "malformed config parser output"
        fi
        FENCE_CFG_KEYS+=("$k")
        FENCE_CFG_VALS+=("$v")
    done < "$out"
}

fence_wait_pid() {
    local limit=$1 pid=$2
    # Wait directly on the child instead of polling `kill -0`: an exited child
    # that has not been reaped yet is a zombie and `kill -0` still succeeds,
    # which made fast commands race the timeout watchdog. A background
    # watchdog enforces the bound; `wait` reaps immediately when the child ends.
    (
        sleep "$limit"
        kill -KILL "$pid" 2>/dev/null || true
    ) &
    local watchdog=$!
    local rc=0
    if wait "$pid" 2>/dev/null; then
        rc=0
    else
        rc=$?
    fi
    kill "$watchdog" 2>/dev/null || true
    wait "$watchdog" 2>/dev/null || true
    return "$rc"
}

fence_run_bounded() {
    local limit=$1 out=$2
    shift 2
    : > "$out"
    "$@" > "$out" 2>/dev/null &
    local pid=$!
    fence_wait_pid "$limit" "$pid"
}

fence_require_bounded_int() {
    local name=$1 value=$2 min=$3 max=$4
    case "$value" in
        ''|*[!0-9]*) fence_die "$name must be an integer" ;;
    esac
    [ "${#value}" -le 6 ] || fence_die "$name is out of range"
    [ "$value" -ge "$min" ] && [ "$value" -le "$max" ] ||
        fence_die "$name must be in $min..=$max"
}
