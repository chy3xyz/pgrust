#!/usr/bin/env bash
# pgrust HA lab etcd setup helper (node-local reference implementation).
#
# W249 uses this script as the sanitized, parameterized reference for the
# three-node TLS/mTLS + auth/RBAC etcd v3.5 lab. It contains no passwords,
# private keys, or host IP addresses: pass hosts, peers, ports, and paths as
# arguments (or environment via the flags documented below).
#
# Run on each lab node (as root for install/start/stop/firewall/cleanup).
#
# Usage:
#   etcd_lab_setup.sh <subcommand> [options]
#   etcd_lab_setup.sh --help
#
# Subcommands:
#   install           verify release tarball SHA-256 and install etcd/etcdctl
#   gen-ca            create CA key/cert (idempotent, never overwrites)
#   issue-cert        issue server/peer/client/gateway cert (idempotent)
#   render-config     render etcd YAML config (idempotent, no secrets)
#   start             start etcd as unprivileged owner with setsid/runuser
#   stop              stop etcd processes owned by owner (SIGTERM, idempotent)
#   status            show owner etcd PIDs/listening sockets
#   firewall-apply    restrict etcd ports to peer IPs (iptables or ufw)
#   firewall-cleanup  remove lab firewall rules only (idempotent)
#   auth-bootstrap    create RBAC users/roles and enable auth (idempotent)
#   cleanup           stop etcd, optionally remove firewall/data/secrets/certs
#
# All subcommands accept --help. Defaults are lab paths (/opt/pgrust-lab/etcd,
# owner/group pgrustlab, ports 2379,2380) overridable by flags.

set -euo pipefail

PROG=${0##*/}
PREFIX=${ETCD_LAB_PREFIX:-/opt/pgrust-lab/etcd}
OWNER=${ETCD_LAB_OWNER:-pgrustlab}
GROUP=${ETCD_LAB_GROUP:-pgrustlab}
DRY_RUN=0

die() {
    echo "$PROG: error: $*" >&2
    exit 2
}

info() {
    echo "$PROG: $*"
}

need_arg() {
    [ "$#" -ge 2 ] || die "option $1 requires a value"
}

usage() {
    cat <<'EOF'
usage: etcd_lab_setup.sh <subcommand> [options]

Global options (may appear with any subcommand):
  --prefix DIR        lab etcd root (default: /opt/pgrust-lab/etcd)
  --owner USER        unprivileged service owner (default: pgrustlab)
  --group GROUP       service group (default: pgrustlab)
  --dry-run           print mutating commands without executing them

Subcommands:
  install       --tarball FILE --checksums FILE [--prefix DIR]
                Verify the release tarball against an official SHA256SUMS
                line, install bin/etcd + bin/etcdctl (0755), create
                data/ logs/ certs/ secrets/ (secrets 0700).
  gen-ca        --cert-dir DIR [--ca-cn NAME] [--org ORG] [--days N]
                Create ca.key (0600) + ca.crt (0644); idempotent if both
                exist and match, fails on partial/mismatched state.
  issue-cert    --ca-key FILE --ca-cert FILE --out-dir DIR --name BASE
                --eku LIST [--cn CN | --empty-cn] [--sans LIST]
                [--org ORG] [--days N] [--renew]
                Issue BASE.key (0600) + BASE.crt (0644); idempotent if both
                exist, key matches cert, and --renew is not set.
  render-config --node-name NAME --node-ip IP --peers NAME=IP[,NAME=IP...]
                --cert-dir DIR --data-dir DIR --config FILE
                --cluster-token TOKEN [--state new|existing]
                [--client-port N] [--peer-port N]
                Render TLS/mTLS etcd YAML config (no secrets, atomic write,
                no change if content is identical).
  start         --config FILE [--log FILE] [--bin PATH]
                Start etcd as owner via setsid/runuser (root) or directly
                if already running as owner; idempotent if already running.
  stop          [--timeout SECONDS]
                SIGTERM owner etcd processes and wait; idempotent.
  status
                Print owner etcd PIDs and listening sockets; exit 1 if none.
  firewall-apply --mode iptables|ufw --peers IP[,IP...]
                [--ports 2379,2380] [--chain NAME] [--comment TEXT]
                Allow etcd ports from peer IPs only (and loopback for
                iptables); leaves SSH and other rules untouched.
  firewall-cleanup --mode iptables|ufw --peers IP[,IP...]
                [--ports 2379,2380] [--chain NAME]
                Remove only the lab rules created by firewall-apply.
  auth-bootstrap --endpoint URL --cert-dir DIR --secrets-dir DIR
                [--key-prefix /pgrust/] [--controller-cn pgrust-controller]
                [--bin PATH]
                Generate random root.pw and pgrust.pw (mode 0600) if
                missing; create root role/user, pgrust-ha role (readwrite
                prefix /pgrust/), user pgrust (password), user
                pgrust-controller (CN-based, --no-password), and enable
                auth. Idempotent; never prints passwords.
  cleanup       [--mode iptables|ufw --peers IP[,IP...] [--ports P]]
                [--timeout SECONDS] [--purge-data] [--purge-secrets]
                [--purge-certs] [--purge-bin] [--purge-all]
                Stop etcd, optionally remove lab firewall rules, and remove
                only explicitly requested state/secrets/certs/bin.

Examples:
  etcd_lab_setup.sh gen-ca --cert-dir /opt/pgrust-lab/etcd/certs \
      --ca-cn pgrust-etcd-lab-ca
  etcd_lab_setup.sh issue-cert --ca-key /opt/pgrust-lab/etcd/secrets/ca.key \
      --ca-cert /opt/pgrust-lab/etcd/certs/ca.crt \
      --out-dir /opt/pgrust-lab/etcd/certs --name server \
      --cn etcd-vps1 --eku serverAuth,clientAuth \
      --sans DNS:localhost,IP:127.0.0.1,IP:203.0.113.10
  etcd_lab_setup.sh render-config --node-name vps1 --node-ip 203.0.113.10 \
      --peers vps1=203.0.113.10,vps2=203.0.113.11,vps3=203.0.113.12 \
      --cert-dir /opt/pgrust-lab/etcd/certs \
      --data-dir /opt/pgrust-lab/etcd/data \
      --config /opt/pgrust-lab/etcd/etcd.conf.yml \
      --cluster-token unique-lab-token
EOF
}

run_cmd() {
    if [ "$DRY_RUN" -eq 1 ]; then
        printf '[dry-run]'
        printf ' %s' "$@"
        printf '\n'
        return 0
    fi
    "$@"
}

need_root() {
    if [ "$DRY_RUN" -eq 1 ]; then
        return 0
    fi
    [ "$(id -u)" -eq 0 ] || die "must run as root (or use --dry-run for preview)"
}

chown_lab() {
    # chown_lab PATH MODE
    local path=$1 mode=$2
    if [ "$DRY_RUN" -eq 1 ]; then
        info "[dry-run] chown $OWNER:$GROUP $path; chmod $mode $path"
        return 0
    fi
    if [ "$(id -u)" -eq 0 ]; then
        chown "$OWNER:$GROUP" "$path"
    elif [ "$(id -un)" != "$OWNER" ]; then
        die "cannot chown $path to $OWNER:$GROUP (run as root or $OWNER)"
    fi
    chmod "$mode" "$path"
}

sha256_file() {
    local file=$1
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$file" | awk '{print $1}'
    elif command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "$file" | awk '{print $1}'
    else
        die "sha256sum/shasum not found"
    fi
}

cert_key_match() {
    # cert_key_match CERT KEY ; exit 0 if public keys match
    local cert=$1 key=$2 c k
    [ -r "$cert" ] && [ -r "$key" ] || return 1
    c=$(openssl x509 -in "$cert" -noout -pubkey 2>/dev/null | openssl sha256 2>/dev/null || true)
    k=$(openssl pkey -in "$key" -pubout 2>/dev/null | openssl sha256 2>/dev/null || true)
    [ -n "$c" ] && [ "$c" = "$k" ]
}

# --- global flags ----------------------------------------------------------
# Allow --prefix/--owner/--group/--dry-run before or after the subcommand.
SUBCMD=""
ARGS=()
while [ "$#" -gt 0 ]; do
    case "$1" in
        --prefix) need_arg "$@"; PREFIX=$2; shift 2 ;;
        --owner) need_arg "$@"; OWNER=$2; shift 2 ;;
        --group) need_arg "$@"; GROUP=$2; shift 2 ;;
        --dry-run) DRY_RUN=1; shift ;;
        -h|--help)
            if [ -n "$SUBCMD" ]; then
                SUBCMD="help-$SUBCMD"
            else
                usage
                exit 0
            fi
            shift
            ;;
        *)
            if [ -z "$SUBCMD" ]; then
                SUBCMD=$1
            else
                ARGS+=("$1")
            fi
            shift
            ;;
    esac
done

[ -n "$SUBCMD" ] || { usage >&2; exit 2; }
set -- ${ARGS[@]+"${ARGS[@]}"}

# --- subcommands -----------------------------------------------------------

cmd_install() {
    local tarball="" checksums=""
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --tarball) need_arg "$@"; tarball=$2; shift 2 ;;
            --checksums) need_arg "$@"; checksums=$2; shift 2 ;;
            --help) usage; exit 0 ;;
            *) die "install: unknown option $1" ;;
        esac
    done
    [ -n "$tarball" ] || die "install: --tarball is required"
    [ -n "$checksums" ] || die "install: --checksums (official SHA256SUMS) is required"
    [ -r "$tarball" ] || die "install: cannot read tarball $tarball"
    [ -r "$checksums" ] || die "install: cannot read checksums $checksums"
    local base expected actual
    base=$(basename "$tarball")
    expected=$(awk -v f="$base" '$2 == f { print $1; exit }' "$checksums")
    if ! [[ "$expected" =~ ^[0-9a-f]{64}$ ]]; then
        die "install: no valid 64-hex SHA-256 entry for $base in $checksums"
    fi
    actual=$(sha256_file "$tarball")
    [ "$actual" = "$expected" ] || die "install: SHA-256 mismatch for $base (expected $expected got $actual)"
    info "verified $base SHA-256 $actual"

    need_root
    if [ "$DRY_RUN" -eq 1 ]; then
        info "[dry-run] extract etcd/etcdctl from $tarball and install into $PREFIX/bin (0755 $OWNER:$GROUP)"
        info "[dry-run] create $PREFIX/{data,logs,certs} (0755) and secrets (0700)"
        return 0
    fi
    local tmpdir
    tmpdir=$(mktemp -d "${TMPDIR:-/tmp}/etcd-install.XXXXXX")
    trap 'rm -rf "${tmpdir:-}"' EXIT HUP INT TERM
    tar -xzf "$tarball" -C "$tmpdir"
    local src_etcd src_ctl
    src_etcd=$(find "$tmpdir" -maxdepth 2 -type f -name etcd | head -1)
    src_ctl=$(find "$tmpdir" -maxdepth 2 -type f -name etcdctl | head -1)
    [ -n "$src_etcd" ] && [ -n "$src_ctl" ] || die "install: tarball missing etcd/etcdctl"
    install -d "$PREFIX" "$PREFIX/bin" "$PREFIX/data" "$PREFIX/logs" "$PREFIX/certs"
    install -d -m 0700 "$PREFIX/secrets"
    local dst new_hash old_hash
    for pair in "$src_etcd:etcd" "$src_ctl:etcdctl"; do
        dst=${pair%%:*}; new_hash=$(sha256_file "$dst")
        if [ -x "$PREFIX/bin/${pair##*:}" ]; then
            old_hash=$(sha256_file "$PREFIX/bin/${pair##*:}")
            if [ "$old_hash" = "$new_hash" ]; then
                info "$PREFIX/bin/${pair##*:} already installed (SHA-256 $old_hash)"
                continue
            fi
        fi
        run_cmd install -o "$OWNER" -g "$GROUP" -m 0755 "$dst" "$PREFIX/bin/${pair##*:}"
        info "installed $PREFIX/bin/${pair##*:} (SHA-256 $new_hash)"
    done
    chown_lab "$PREFIX" 0755
    chown_lab "$PREFIX/bin" 0755
    chown_lab "$PREFIX/data" 0755
    chown_lab "$PREFIX/logs" 0755
    chown_lab "$PREFIX/certs" 0755
    chown_lab "$PREFIX/secrets" 0700
}

cmd_gen_ca() {
    local cert_dir="" ca_cn="pgrust-etcd-lab-ca" org="pgrust-lab" days=825
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --cert-dir) need_arg "$@"; cert_dir=$2; shift 2 ;;
            --ca-cn) need_arg "$@"; ca_cn=$2; shift 2 ;;
            --org) need_arg "$@"; org=$2; shift 2 ;;
            --days) need_arg "$@"; days=$2; shift 2 ;;
            --help) usage; exit 0 ;;
            *) die "gen-ca: unknown option $1" ;;
        esac
    done
    [ -n "$cert_dir" ] || die "gen-ca: --cert-dir is required"
    local ca_key="$cert_dir/ca.key" ca_crt="$cert_dir/ca.crt"
    if [ -e "$ca_key" ] || [ -e "$ca_crt" ]; then
        [ -e "$ca_key" ] && [ -e "$ca_crt" ] || die "gen-ca: partial CA state in $cert_dir (refusing to overwrite)"
        cert_key_match "$ca_crt" "$ca_key" || die "gen-ca: existing ca.crt/ca.key mismatch in $cert_dir"
        info "CA already exists in $cert_dir (not overwritten)"
        return 0
    fi
    run_cmd install -d "$cert_dir"
    if [ "$DRY_RUN" -eq 1 ]; then
        info "[dry-run] generate $ca_key (0600) and $ca_crt (0644) CN=$ca_cn"
        return 0
    fi
    local old_umask tmpdir
    tmpdir=$(mktemp -d "${TMPDIR:-/tmp}/etcd-ca.XXXXXX")
    old_umask=$(umask)
    umask 077
    openssl genrsa -out "$tmpdir/ca.key" 2048 2>/dev/null
    openssl req -x509 -new -key "$tmpdir/ca.key" -sha256 -days "$days" \
        -subj "/CN=$ca_cn/O=$org" \
        -addext "basicConstraints=critical,CA:TRUE,pathlen:0" \
        -addext "keyUsage=critical,keyCertSign,cRLSign" \
        -out "$tmpdir/ca.crt" 2>/dev/null
    umask "$old_umask"
    install -d "$cert_dir"
    install -m 0644 "$tmpdir/ca.crt" "$ca_crt"
    install -m 0600 "$tmpdir/ca.key" "$ca_key"
    rm -rf "$tmpdir"
    chown_lab "$ca_crt" 0644
    chown_lab "$ca_key" 0600
    info "created CA $ca_crt and key $ca_key (CN=$ca_cn days=$days)"
}

cmd_issue_cert() {
    local ca_key="" ca_cert="" out_dir="" name="" cn="" empty_cn=0 eku="clientAuth" sans="" org="pgrust-lab" days=825 renew=0
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --ca-key) need_arg "$@"; ca_key=$2; shift 2 ;;
            --ca-cert) need_arg "$@"; ca_cert=$2; shift 2 ;;
            --out-dir) need_arg "$@"; out_dir=$2; shift 2 ;;
            --name) need_arg "$@"; name=$2; shift 2 ;;
            --cn) need_arg "$@"; cn=$2; shift 2 ;;
            --empty-cn) empty_cn=1; shift ;;
            --eku) need_arg "$@"; eku=$2; shift 2 ;;
            --sans) need_arg "$@"; sans=$2; shift 2 ;;
            --org) need_arg "$@"; org=$2; shift 2 ;;
            --days) need_arg "$@"; days=$2; shift 2 ;;
            --renew) renew=1; shift ;;
            --help) usage; exit 0 ;;
            *) die "issue-cert: unknown option $1" ;;
        esac
    done
    [ -n "$ca_key" ] && [ -r "$ca_key" ] || die "issue-cert: --ca-key is required and readable"
    [ -n "$ca_cert" ] && [ -r "$ca_cert" ] || die "issue-cert: --ca-cert is required and readable"
    [ -n "$out_dir" ] || die "issue-cert: --out-dir is required"
    [ -n "$name" ] || die "issue-cert: --name is required"
    [ -n "$eku" ] || die "issue-cert: --eku is required"
    if [ "$empty_cn" -eq 0 ] && [ -z "$cn" ]; then
        die "issue-cert: --cn is required unless --empty-cn is set"
    fi
    local crt="$out_dir/$name.crt" key="$out_dir/$name.key"
    if [ -e "$crt" ] || [ -e "$key" ]; then
        if [ "$renew" -eq 0 ] && [ -e "$crt" ] && [ -e "$key" ] && cert_key_match "$crt" "$key"; then
            info "$crt / $key already exist and match (not overwritten; use --renew to rotate)"
            return 0
        fi
        if [ "$renew" -eq 0 ]; then
            die "issue-cert: partial or mismatched existing cert/key for $name (use --renew to replace)"
        fi
    fi
    local subj
    if [ "$empty_cn" -eq 1 ]; then
        subj="/O=$org"
    else
        subj="/CN=$cn/O=$org"
    fi
    if [ "$DRY_RUN" -eq 1 ]; then
        info "[dry-run] issue $crt / $key subject=$subj eku=$eku sans=${sans:-none} days=$days"
        return 0
    fi
    local tmpdir old_umask
    tmpdir=$(mktemp -d "${TMPDIR:-/tmp}/etcd-cert.XXXXXX")
    old_umask=$(umask)
    umask 077
    openssl genrsa -out "$tmpdir/key" 2048 2>/dev/null
    {
        echo "basicConstraints=CA:FALSE"
        echo "keyUsage=critical,digitalSignature,keyEncipherment"
        echo "extendedKeyUsage=$eku"
        if [ -n "$sans" ]; then
            echo "subjectAltName=$sans"
        fi
    } > "$tmpdir/ext"
    openssl req -new -key "$tmpdir/key" -subj "$subj" -out "$tmpdir/csr" 2>/dev/null
    openssl x509 -req -in "$tmpdir/csr" -CA "$ca_cert" -CAkey "$ca_key" -CAcreateserial \
        -out "$tmpdir/crt" -days "$days" -sha256 -extfile "$tmpdir/ext" 2>/dev/null
    umask "$old_umask"
    openssl verify -CAfile "$ca_cert" "$tmpdir/crt" >/dev/null
    cert_key_match "$tmpdir/crt" "$tmpdir/key" || die "issue-cert: generated key does not match cert"
    install -d "$out_dir"
    install -m 0644 "$tmpdir/crt" "$crt"
    install -m 0600 "$tmpdir/key" "$key"
    rm -rf "$tmpdir"
    chown_lab "$crt" 0644
    chown_lab "$key" 0600
    info "issued $crt and $key (subject=$subj eku=$eku days=$days)"
}

cmd_render_config() {
    local node_name="" node_ip="" peers="" cert_dir="" data_dir="" config="" token="" state="new" client_port=2379 peer_port=2380
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --node-name) need_arg "$@"; node_name=$2; shift 2 ;;
            --node-ip) need_arg "$@"; node_ip=$2; shift 2 ;;
            --peers) need_arg "$@"; peers=$2; shift 2 ;;
            --cert-dir) need_arg "$@"; cert_dir=$2; shift 2 ;;
            --data-dir) need_arg "$@"; data_dir=$2; shift 2 ;;
            --config) need_arg "$@"; config=$2; shift 2 ;;
            --cluster-token) need_arg "$@"; token=$2; shift 2 ;;
            --state) need_arg "$@"; state=$2; shift 2 ;;
            --client-port) need_arg "$@"; client_port=$2; shift 2 ;;
            --peer-port) need_arg "$@"; peer_port=$2; shift 2 ;;
            --help) usage; exit 0 ;;
            *) die "render-config: unknown option $1" ;;
        esac
    done
    [ -n "$node_name" ] || die "render-config: --node-name is required"
    [ -n "$node_ip" ] || die "render-config: --node-ip is required"
    [ -n "$peers" ] || die "render-config: --peers is required"
    [ -n "$cert_dir" ] || die "render-config: --cert-dir is required"
    [ -n "$data_dir" ] || die "render-config: --data-dir is required"
    [ -n "$config" ] || die "render-config: --config is required"
    [ -n "$token" ] || die "render-config: --cluster-token is required (use a unique value)"
    case "$state" in new|existing) ;; *) die "render-config: --state must be new or existing" ;; esac
    local initial_cluster="" pair pname pip found_self=0
    local IFS_SAVE=$IFS
    IFS=,
    for pair in $peers; do
        pname=${pair%%=*}; pip=${pair#*=}
        [ -n "$pname" ] && [ "$pname" != "$pair" ] && [ -n "$pip" ] || die "render-config: bad --peers entry '$pair' (want name=ip)"
        if [ "$pname" = "$node_name" ]; then
            [ "$pip" = "$node_ip" ] || die "render-config: self peer $node_name=$pip does not match --node-ip $node_ip"
            found_self=1
        fi
        if [ -n "$initial_cluster" ]; then
            initial_cluster="$initial_cluster,"
        fi
        initial_cluster="${initial_cluster}${pname}=https://${pip}:${peer_port}"
    done
    IFS=$IFS_SAVE
    [ "$found_self" -eq 1 ] || die "render-config: --peers must include --node-name $node_name"
    local content
    content=$(cat <<EOF
# pgrust etcd HA lab config generated by $PROG (no secrets; key/cert paths only)
name: $node_name
data-dir: $data_dir
listen-client-urls: https://0.0.0.0:$client_port
advertise-client-urls: https://$node_ip:$client_port
listen-peer-urls: https://0.0.0.0:$peer_port
initial-advertise-peer-urls: https://$node_ip:$peer_port
initial-cluster: $initial_cluster
initial-cluster-token: $token
initial-cluster-state: $state
client-transport-security:
  cert-file: $cert_dir/server.crt
  key-file: $cert_dir/server.key
  trusted-ca-file: $cert_dir/ca.crt
  client-cert-auth: true
peer-transport-security:
  cert-file: $cert_dir/peer.crt
  key-file: $cert_dir/peer.key
  trusted-ca-file: $cert_dir/ca.crt
  peer-client-cert-auth: true
enable-grpc-gateway: true
logger: zap
log-level: info
EOF
)
    if [ "$DRY_RUN" -eq 1 ]; then
        info "[dry-run] write config $config"
        printf '%s\n' "$content"
        return 0
    fi
    local dir tmp
    dir=$(dirname "$config")
    mkdir -p "$dir"
    tmp=$(mktemp "$dir/.etcd-config.XXXXXX")
    printf '%s\n' "$content" > "$tmp"
    chmod 0644 "$tmp"
    if [ -f "$config" ] && cmp -s "$tmp" "$config"; then
        rm -f "$tmp"
        info "config $config already up to date"
        return 0
    fi
    if [ "$(id -u)" -eq 0 ]; then
        chown "$OWNER:$GROUP" "$tmp"
    fi
    mv "$tmp" "$config"
    info "wrote config $config"
}

cmd_start() {
    local config="" log="" bin="$PREFIX/bin/etcd"
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --config) need_arg "$@"; config=$2; shift 2 ;;
            --log) need_arg "$@"; log=$2; shift 2 ;;
            --bin) need_arg "$@"; bin=$2; shift 2 ;;
            --help) usage; exit 0 ;;
            *) die "start: unknown option $1" ;;
        esac
    done
    [ -n "$config" ] || die "start: --config is required"
    [ -n "$log" ] || log="$PREFIX/logs/etcd.log"
    [ -x "$bin" ] || die "start: etcd binary not executable: $bin"
    [ -r "$config" ] || die "start: cannot read config: $config"
    local pids
    pids=$(pgrep -u "$OWNER" -x etcd 2>/dev/null || true)
    if [ -n "$pids" ]; then
        info "etcd already running for $OWNER: pids $(echo "$pids" | tr '\n' ' ')"
        return 0
    fi
    if [ "$DRY_RUN" -eq 1 ]; then
        info "[dry-run] start $bin --config-file $config as $OWNER (setsid, log $log)"
        return 0
    fi
    need_root
    install -d "$(dirname "$log")"
    if [ ! -e "$log" ]; then
        install -o "$OWNER" -g "$GROUP" -m 0640 /dev/null "$log"
    else
        chown_lab "$log" 0640
    fi
    local launch_pid
    nohup setsid runuser -u "$OWNER" -- "$bin" --config-file "$config" >> "$log" 2>&1 < /dev/null &
    launch_pid=$!
    echo "$launch_pid" > "$(dirname "$log")/etcd.launch.pid"
    sleep 2
    pids=$(pgrep -u "$OWNER" -x etcd 2>/dev/null || true)
    if [ -z "$pids" ]; then
        die "start: etcd did not stay running (see $log)"
    fi
    echo "$pids" | head -1 > "$(dirname "$log")/etcd.pid"
    info "started etcd pids $(echo "$pids" | tr '\n' ' ') (log $log)"
}

cmd_stop() {
    local timeout=15
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --timeout) need_arg "$@"; timeout=$2; shift 2 ;;
            --help) usage; exit 0 ;;
            *) die "stop: unknown option $1" ;;
        esac
    done
    local pids
    pids=$(pgrep -u "$OWNER" -x etcd 2>/dev/null || true)
    if [ -z "$pids" ]; then
        info "no etcd process running for $OWNER"
        return 0
    fi
    if [ "$DRY_RUN" -eq 1 ]; then
        info "[dry-run] SIGTERM etcd pids $(echo "$pids" | tr '\n' ' ') (timeout ${timeout}s)"
        return 0
    fi
    need_root
    local pid
    for pid in $pids; do
        kill -TERM "$pid" 2>/dev/null || true
    done
    local waited=0 alive
    while [ "$waited" -lt "$timeout" ]; do
        alive=$(pgrep -u "$OWNER" -x etcd 2>/dev/null || true)
        [ -z "$alive" ] && break
        sleep 0.2
        waited=$((waited + 1))
    done
    alive=$(pgrep -u "$OWNER" -x etcd 2>/dev/null || true)
    if [ -n "$alive" ]; then
        die "stop: etcd pids $alive still running after ${timeout}s"
    fi
    info "stopped etcd pids $(echo "$pids" | tr '\n' ' ')"
}

cmd_status() {
    local pids
    pids=$(pgrep -u "$OWNER" -x etcd 2>/dev/null || true)
    if [ -z "$pids" ]; then
        info "etcd not running for $OWNER"
        return 1
    fi
    info "etcd running for $OWNER: pids $(echo "$pids" | tr '\n' ' ')"
    if command -v ss >/dev/null 2>&1; then
        ss -lntp 2>/dev/null | grep -E ':(2379|2380)[[:space:]]' || true
    fi
    return 0
}

fw_apply_iptables() {
    local peers=$1 ports=$2 chain=$3
    if [ "$DRY_RUN" -eq 0 ]; then
        command -v iptables >/dev/null 2>&1 || die "iptables not found"
    fi
    run_cmd iptables -N "$chain" 2>/dev/null || true
    run_cmd iptables -F "$chain"
    run_cmd iptables -A "$chain" -i lo -j ACCEPT
    local ip old_ifs=$IFS
    IFS=,
    for ip in $peers; do
        [ -n "$ip" ] || die "firewall: empty peer IP"
        run_cmd iptables -A "$chain" -s "$ip" -j ACCEPT
    done
    IFS=$old_ifs
    run_cmd iptables -A "$chain" -j DROP
    if [ "$DRY_RUN" -eq 1 ]; then
        run_cmd iptables -I INPUT 1 -p tcp -m multiport --dports "$ports" -j "$chain"
    elif ! iptables -C INPUT -p tcp -m multiport --dports "$ports" -j "$chain" 2>/dev/null; then
        run_cmd iptables -I INPUT 1 -p tcp -m multiport --dports "$ports" -j "$chain"
    fi
    info "iptables guard $chain applied for ports $ports peers $peers"
}

fw_cleanup_iptables() {
    local chain=$1 ports=$2
    if [ "$DRY_RUN" -eq 1 ]; then
        info "[dry-run] remove INPUT jump(s) for ports $ports -> $chain; flush and delete $chain"
        return 0
    fi
    command -v iptables >/dev/null 2>&1 || die "iptables not found"
    while iptables -C INPUT -p tcp -m multiport --dports "$ports" -j "$chain" 2>/dev/null; do
        run_cmd iptables -D INPUT -p tcp -m multiport --dports "$ports" -j "$chain"
    done
    if iptables -L "$chain" >/dev/null 2>&1; then
        run_cmd iptables -F "$chain"
        run_cmd iptables -X "$chain"
    fi
    info "iptables guard $chain removed for ports $ports"
}

fw_apply_ufw() {
    local peers=$1 ports=$2 comment=$3
    if [ "$DRY_RUN" -eq 0 ]; then
        command -v ufw >/dev/null 2>&1 || die "ufw not found"
    fi
    local ip port old_ifs=$IFS
    IFS=,
    for ip in $peers; do
        [ -n "$ip" ] || die "firewall: empty peer IP"
        local old_pifs=$IFS
        IFS=,
        for port in $ports; do
            run_cmd ufw allow proto tcp from "$ip" to any port "$port" comment "$comment"
        done
        IFS=$old_pifs
    done
    IFS=$old_ifs
    info "ufw allow rules applied for peers $peers ports $ports (existing policy/rules untouched)"
}

fw_cleanup_ufw() {
    local peers=$1 ports=$2
    local ip port old_ifs=$IFS ufw_added=""
    if [ "$DRY_RUN" -eq 0 ]; then
        command -v ufw >/dev/null 2>&1 || die "ufw not found"
        ufw_added=$(ufw show added 2>/dev/null || true)
    fi
    IFS=,
    for ip in $peers; do
        [ -n "$ip" ] || die "firewall: empty peer IP"
        local old_pifs=$IFS
        IFS=,
        for port in $ports; do
            if [ "$DRY_RUN" -eq 1 ] || grep -Fq "ufw allow proto tcp from $ip to any port $port" <<< "$ufw_added"; then
                run_cmd ufw --force delete allow proto tcp from "$ip" to any port "$port"
            fi
        done
        IFS=$old_pifs
    done
    IFS=$old_ifs
    info "ufw allow rules removed for peers $peers ports $ports"
}

cmd_firewall_apply() {
    local mode="" peers="" ports="2379,2380" chain="PGRUST_ETCD_GUARD" comment="pgrust-etcd-lab"
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --mode) need_arg "$@"; mode=$2; shift 2 ;;
            --peers) need_arg "$@"; peers=$2; shift 2 ;;
            --ports) need_arg "$@"; ports=$2; shift 2 ;;
            --chain) need_arg "$@"; chain=$2; shift 2 ;;
            --comment) need_arg "$@"; comment=$2; shift 2 ;;
            --help) usage; exit 0 ;;
            *) die "firewall-apply: unknown option $1" ;;
        esac
    done
    [ -n "$mode" ] || die "firewall-apply: --mode iptables|ufw is required"
    [ -n "$peers" ] || die "firewall-apply: --peers is required"
    need_root
    case "$mode" in
        iptables) fw_apply_iptables "$peers" "$ports" "$chain" ;;
        ufw) fw_apply_ufw "$peers" "$ports" "$comment" ;;
        *) die "firewall-apply: --mode must be iptables or ufw" ;;
    esac
}

cmd_firewall_cleanup() {
    local mode="" peers="" ports="2379,2380" chain="PGRUST_ETCD_GUARD"
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --mode) need_arg "$@"; mode=$2; shift 2 ;;
            --peers) need_arg "$@"; peers=$2; shift 2 ;;
            --ports) need_arg "$@"; ports=$2; shift 2 ;;
            --chain) need_arg "$@"; chain=$2; shift 2 ;;
            --help) usage; exit 0 ;;
            *) die "firewall-cleanup: unknown option $1" ;;
        esac
    done
    [ -n "$mode" ] || die "firewall-cleanup: --mode iptables|ufw is required"
    [ -n "$peers" ] || die "firewall-cleanup: --peers is required"
    need_root
    case "$mode" in
        iptables) fw_cleanup_iptables "$chain" "$ports" ;;
        ufw) fw_cleanup_ufw "$peers" "$ports" ;;
        *) die "firewall-cleanup: --mode must be iptables or ufw" ;;
    esac
}

cmd_auth_bootstrap() {
    local endpoint="" cert_dir="" secrets_dir="" key_prefix="/pgrust/" controller_cn="pgrust-controller" bin="$PREFIX/bin/etcdctl"
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --endpoint) need_arg "$@"; endpoint=$2; shift 2 ;;
            --cert-dir) need_arg "$@"; cert_dir=$2; shift 2 ;;
            --secrets-dir) need_arg "$@"; secrets_dir=$2; shift 2 ;;
            --key-prefix) need_arg "$@"; key_prefix=$2; shift 2 ;;
            --controller-cn) need_arg "$@"; controller_cn=$2; shift 2 ;;
            --bin) need_arg "$@"; bin=$2; shift 2 ;;
            --help) usage; exit 0 ;;
            *) die "auth-bootstrap: unknown option $1" ;;
        esac
    done
    [ -n "$endpoint" ] || die "auth-bootstrap: --endpoint is required"
    [ -n "$cert_dir" ] || die "auth-bootstrap: --cert-dir is required"
    [ -n "$secrets_dir" ] || die "auth-bootstrap: --secrets-dir is required"
    [ -x "$bin" ] || die "auth-bootstrap: etcdctl not executable at $bin"
    local root_pw="$secrets_dir/root.pw" pgrust_pw="$secrets_dir/pgrust.pw"
    if [ ! -s "$root_pw" ] || [ ! -s "$pgrust_pw" ]; then
        if [ "$DRY_RUN" -eq 1 ]; then
            info "[dry-run] generate missing $root_pw and/or $pgrust_pw (0600)"
        else
            install -d -m 0700 "$secrets_dir"
            local f old_umask
            old_umask=$(umask); umask 077
            for f in "$root_pw" "$pgrust_pw"; do
                if [ ! -s "$f" ]; then
                    openssl rand -hex 24 > "$f"
                    chmod 0600 "$f"
                    chown_lab "$f" 0600
                fi
            done
            umask "$old_umask"
        fi
    fi
    local tls_args=(--endpoints="$endpoint" --cacert="$cert_dir/ca.crt" --cert="$cert_dir/client.crt" --key="$cert_dir/client.key")
    local ctl=(env ETCDCTL_API=3 "$bin" "${tls_args[@]}")
    local status_out en=0 root_status
    status_out=$("${ctl[@]}" auth status 2>&1 || true)
    case "$status_out" in
        *"Authentication Status: true"*) en=1 ;;
        *"Authentication Status: false"*) en=0 ;;
        *)
            # With auth enabled and a restricted mTLS client cert, auth status
            # can fail closed; retry with root credentials below.
            if [ -s "$root_pw" ]; then
                en=1
            else
                die "auth-bootstrap: cannot determine auth state: $status_out"
            fi
            ;;
    esac
    local root_ctl=("${ctl[@]}" --user "root:$(cat "$root_pw")")
    if [ "$en" -eq 1 ]; then
        root_status=$("${root_ctl[@]}" auth status 2>&1 || true)
        case "$root_status" in
            *"Authentication Status: true"*) ;;
            *) die "auth-bootstrap: auth appears enabled but root credentials from $root_pw failed: $root_status" ;;
        esac
        info "auth already enabled; verifying RBAC users/roles idempotently"
        printf '%s\n' "$root_status"
        "${root_ctl[@]}" role grant-permission pgrust-ha --prefix=true readwrite "$key_prefix" >/dev/null
        "${root_ctl[@]}" user grant-role pgrust pgrust-ha >/dev/null
        "${root_ctl[@]}" user grant-role "$controller_cn" pgrust-ha >/dev/null
        "${root_ctl[@]}" user list
        "${root_ctl[@]}" role list
        return 0
    fi
    if [ "$DRY_RUN" -eq 1 ]; then
        info "[dry-run] create roles root + pgrust-ha (prefix $key_prefix), users root, pgrust (password), $controller_cn (--no-password), enable auth"
        return 0
    fi
    local _users _roles
    _roles=$("${ctl[@]}" role list 2>/dev/null || true)
    if ! grep -Fxq "root" <<< "$_roles"; then
        "${ctl[@]}" role add root >/dev/null
    fi
    "${ctl[@]}" role grant-permission root --prefix=true readwrite / >/dev/null
    if ! grep -Fxq "pgrust-ha" <<< "$_roles"; then
        "${ctl[@]}" role add pgrust-ha >/dev/null
    fi
    "${ctl[@]}" role grant-permission pgrust-ha --prefix=true readwrite "$key_prefix" >/dev/null
    _users=$("${ctl[@]}" user list 2>/dev/null || true)
    if ! grep -Fxq "root" <<< "$_users"; then
        "${ctl[@]}" user add root --new-user-password "$(cat "$root_pw")" >/dev/null
    fi
    "${ctl[@]}" user grant-role root root >/dev/null
    if ! grep -Fxq "pgrust" <<< "$_users"; then
        "${ctl[@]}" user add pgrust --new-user-password "$(cat "$pgrust_pw")" >/dev/null
    fi
    "${ctl[@]}" user grant-role pgrust pgrust-ha >/dev/null
    if ! grep -Fxq "$controller_cn" <<< "$_users"; then
        "${ctl[@]}" user add "$controller_cn" --no-password >/dev/null
    fi
    "${ctl[@]}" user grant-role "$controller_cn" pgrust-ha >/dev/null
    "${ctl[@]}" auth enable >/dev/null
    "${ctl[@]}" --user "root:$(cat "$root_pw")" auth status
    "${ctl[@]}" --user "root:$(cat "$root_pw")" user list
    info "auth enabled; secrets stored under $secrets_dir (mode 0600; contents never printed)"
}

cmd_cleanup() {
    local mode="" peers="" ports="2379,2380" timeout=15 chain="PGRUST_ETCD_GUARD"
    local purge_data=0 purge_secrets=0 purge_certs=0 purge_bin=0 purge_all=0
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --mode) need_arg "$@"; mode=$2; shift 2 ;;
            --peers) need_arg "$@"; peers=$2; shift 2 ;;
            --ports) need_arg "$@"; ports=$2; shift 2 ;;
            --chain) need_arg "$@"; chain=$2; shift 2 ;;
            --timeout) need_arg "$@"; timeout=$2; shift 2 ;;
            --purge-data) purge_data=1; shift ;;
            --purge-secrets) purge_secrets=1; shift ;;
            --purge-certs) purge_certs=1; shift ;;
            --purge-bin) purge_bin=1; shift ;;
            --purge-all) purge_all=1; shift ;;
            --help) usage; exit 0 ;;
            *) die "cleanup: unknown option $1" ;;
        esac
    done
    cmd_stop --timeout "$timeout"
    if [ -n "$mode" ] && [ -n "$peers" ]; then
        case "$mode" in
            iptables) need_root; fw_cleanup_iptables "$chain" "$ports" ;;
            ufw) need_root; fw_cleanup_ufw "$peers" "$ports" ;;
            *) die "cleanup: --mode must be iptables or ufw" ;;
        esac
    elif [ -n "$mode" ] || [ -n "$peers" ]; then
        die "cleanup: --mode and --peers must be given together for firewall cleanup"
    fi
    if [ "$purge_all" -eq 1 ]; then
        [ "$PREFIX" != "/" ] && [ -n "$PREFIX" ] || die "cleanup: refusing --purge-all with unsafe prefix"
        run_cmd rm -rf "$PREFIX"
        info "purged $PREFIX (etcd stopped, firewall cleaned if requested)"
        return 0
    fi
    if [ "$purge_data" -eq 1 ]; then run_cmd rm -rf "$PREFIX/data"; fi
    if [ "$purge_secrets" -eq 1 ]; then run_cmd rm -rf "$PREFIX/secrets"; fi
    if [ "$purge_certs" -eq 1 ]; then run_cmd rm -rf "$PREFIX/certs"; fi
    if [ "$purge_bin" -eq 1 ]; then run_cmd rm -rf "$PREFIX/bin"; fi
    info "cleanup finished (only explicitly purged data/secrets/certs/bin removed; shared prefix preserved)"
}

case "$SUBCMD" in
    help-install|help-gen-ca|help-issue-cert|help-render-config|help-start|help-stop|help-status|help-firewall-apply|help-firewall-cleanup|help-auth-bootstrap|help-cleanup)
        usage; exit 0 ;;
    install) cmd_install "$@" ;;
    gen-ca) cmd_gen_ca "$@" ;;
    issue-cert) cmd_issue_cert "$@" ;;
    render-config) cmd_render_config "$@" ;;
    start) cmd_start "$@" ;;
    stop) cmd_stop "$@" ;;
    status) cmd_status "$@" ;;
    firewall-apply) cmd_firewall_apply "$@" ;;
    firewall-cleanup) cmd_firewall_cleanup "$@" ;;
    auth-bootstrap) cmd_auth_bootstrap "$@" ;;
    cleanup) cmd_cleanup "$@" ;;
    *) die "unknown subcommand: $SUBCMD (try --help)" ;;
esac
