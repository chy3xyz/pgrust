#!/usr/bin/env bash
# Read-only single-node deployment preflight for pgrust v0.4-beta.
#
# Inspects the installed pgrust artifact tree, official PostgreSQL 18 tools,
# deploy templates, optional installed backup env file/secret-file metadata,
# optional PGDATA metadata, and unsupported/experimental configuration. With
# --online it also runs one read-only SELECT batch through the official
# PostgreSQL 18 psql to verify the live single-node runtime/encoding/HA-off
# baseline. It never starts/stops a server, never mutates any directory or
# file, never executes backup env values, and never prints secret file contents
# or values.
#
# Output: human-readable PASS/WARN/FAIL lines, or one JSON document with
# --json. Exit codes: 0 no FAIL (WARN allowed unless --strict), 1 FAIL or
# strict warning, 2 usage error.
set -euo pipefail

SCRIPT_NAME=$(basename "$0")
SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd -P)
REPO_ROOT=$(cd -- "$SCRIPT_DIR/../.." && pwd -P)

EXPECTED_PGRUST_VERSION="0.4-beta"
EXPECTED_PG_MAJOR=18
EXPECTED_PG_COMPAT="18.6"
EXPECTED_OWNER="postgres"
EXPECTED_PG_CONTROL_VERSION=1800
EXPECTED_CATALOG_VERSION_NO=202506291
EXPECTED_PGRUST_MARKER_VERSION=1
EXPECTED_PGRUST_FORMAT_VERSION=1
EXPECTED_PGRUST_XLOG_PAGE_MAGIC="0xd118"
EXPECTED_PGRUST_PGRC_FORMAT_VERSION=1
EXPECTED_PGRUST_FORMAT_MAX_BYTES=16384

PGRUST_DIR=${PGRUST_DIR:-/opt/pgrust}
PGRUST_BIN_DIR=""
PGRUST_BIN_EXPLICIT=0
SHARE_DIR=""
SHARE_DIR_EXPLICIT=0
PG_BIN_DIR=${PG_BIN:-/usr/lib/postgresql/18/bin}
DEPLOY_DIR="$REPO_ROOT/deploy"
BACKUP_ENV=""
DATA_DIR=""
ONLINE=0
ONLINE_HOST=${PGHOST:-/run/pgrust}
ONLINE_PORT=${PGPORT:-5432}
ONLINE_USER=${PGUSER:-postgres}
ONLINE_DB=${PGDATABASE:-postgres}
JSON=0
STRICT=0

CHECK_IDS=()
CHECK_STATUSES=()
CHECK_DETAILS=()
CHECK_COUNT=0
SUMMARY_PASS=0
SUMMARY_WARN=0
SUMMARY_FAIL=0

POSTGRES_VERSION_LINE=""

PGRUST_TOOLS=(postgres initdb psql pg_controldata pg_checksums pg_waldump)
PG_REQUIRED_TOOLS=(pg_dump pg_restore psql pg_basebackup pg_verifybackup pg_waldump initdb postgres)
PG_OPTIONAL_TOOLS=(pg_dumpall)
BACKUP_UNIT_GROUPS=(pgrust-backup pgrust-restore-verify pgrust-pitr-verify pgrust-pitr-encrypted-verify pgrust-backup-prune)

PGRUST_UNIT_REQUIRED_LINES=(
    "Type=simple"
    "User=postgres"
    "Group=postgres"
    "Environment=PGRUST_BIN=/opt/pgrust/bin/postgres"
    "Environment=PGRUST_PGSHAREDIR=/opt/pgrust/bin/share"
    "Environment=PGDATA=/var/lib/pgrust"
    "Environment=PGRUST_SOCKET_DIR=/run/pgrust"
    "Environment=PGRUST_LOG_DIR=/var/log/pgrust"
    "Environment=RUST_MIN_STACK=33554432"
    "EnvironmentFile=-/etc/pgrust/pgrust.env"
    "StartLimitIntervalSec=300"
    "StartLimitBurst=10"
    "Restart=on-failure"
    "RestartSec=5s"
    "OOMPolicy=continue"
    "KillSignal=SIGINT"
    "TimeoutStopSec=90s"
    "LimitSTACK=65520K"
    "LimitNOFILE=131072"
    "TasksMax=65536"
    "OOMScoreAdjust=-500"
    "ProtectSystem=strict"
    "ProtectHome=true"
    "PrivateTmp=true"
    "NoNewPrivileges=true"
    "MemoryDenyWriteExecute=false"
    "UMask=0077"
    "StateDirectory=pgrust"
    "StateDirectoryMode=0700"
    "LogsDirectory=pgrust"
    "RuntimeDirectory=pgrust"
)

BACKUP_SERVICE_REQUIRED_LINES=(
    "Type=oneshot"
    "User=postgres"
    "Group=postgres"
    "EnvironmentFile=-/etc/pgrust/backup.env"
    "RequiresMountsFor=/var/backups/pgrust /var/lib/pgrust-backup"
    "StateDirectory=pgrust-backup"
    "StateDirectoryMode=0700"
    "WorkingDirectory=/var/lib/pgrust-backup"
    "UMask=0077"
    "ProtectSystem=strict"
    "NoNewPrivileges=true"
)

PGRUST_ENV_EXAMPLE_REQUIRED_LINES=(
    "PGRUST_BIN=/opt/pgrust/bin/postgres"
    "PGRUST_PGSHAREDIR=/opt/pgrust/bin/share"
    "PGDATA=/var/lib/pgrust"
    "PGRUST_SOCKET_DIR=/run/pgrust"
    "PGRUST_LOG_DIR=/var/log/pgrust"
    "RUST_MIN_STACK=33554432"
)

BACKUP_ENV_EXAMPLE_REQUIRED_LINES=(
    "PG_BIN=/usr/lib/postgresql/18/bin"
    "PGPASSFILE=/etc/pgrust-backup/pgpass"
    "BACKUP_ENCRYPT_PASSPHRASE_FILE=/etc/pgrust-backup/backup-passphrase"
    "PITR_ENCRYPTED_PASSPHRASE_FILE=/etc/pgrust-backup/pitr-encrypted-passphrase"
)

usage() {
    cat <<'EOF'
Usage: single_node_preflight.sh [options]

Read-only single-node deployment preflight for pgrust v0.4-beta. Verifies the
pgrust artifact/share tree, official PostgreSQL 18 tool set, deploy systemd
units/env examples, optional installed backup env/secret-file metadata, and
optional PGDATA metadata. With --online it also connects via the official
PostgreSQL 18 psql and executes one read-only SELECT batch to verify the live
single-node baseline. It never starts/stops a server, writes files, reads
data-file contents, sources env files, or prints secret values.

Options:
  --pgrust-dir DIR          pgrust release tree containing bin/ (default:
                            /opt/pgrust). --pgrust-bin and --share-dir override
                            its derived bin/ and bin/share/ paths.
  --pgrust-bin DIR          pgrust binary dir (default: <pgrust-dir>/bin).
  --share-dir DIR           pgrust share dir (default: <pgrust-bin>/share).
  --pg-bin DIR              Official PostgreSQL 18 bin dir (default:
                            /usr/lib/postgresql/18/bin). Must provide
                            pg_dump, pg_restore, psql, pg_basebackup,
                            pg_verifybackup, pg_waldump, initdb, postgres (and
                            pg_dumpall optionally); outputs must be major 18
                            and must not be pgrust binaries.
  --deploy-dir DIR          Deploy template dir containing systemd/ and backup/
                            (default: <repo>/deploy, derived from this script).
  --backup-env FILE         Optional installed backup env file (for example
                            /etc/pgrust/backup.env). Parsed as KEY=VALUE
                            without sourcing/executing; secret-file variables
                            are checked by metadata only (regular non-symlink,
                            owner-only 0400/0600, expected owner).
  --data-dir DIR            Optional PGDATA metadata check (read-only): path,
                            mode 0700, owner, PG_VERSION, PGRUST_FORMAT marker,
                            control/layout presence, standby/HA markers and
                            postmaster.pid. No data-file contents are read.
  --online                  Opt-in read-only live baseline check using the
                            official PostgreSQL 18 psql from --pg-bin. Executes
                            one read-only SELECT batch and verifies pgrust
                            version()/build flavor, server_version 18.6 and
                            server_version_num 180006, server_encoding UTF8
                            with no non-UTF8 databases, data_checksums=on,
                            pg_is_in_recovery()=false, io_method=sync,
                            max_stack_depth=60000, and pgrust.ha_lease_file
                            unset. Uses psql -w (never prompts for a password)
                            and never prints credentials.
  --online-host HOST        Connection host or unix socket directory for
                            --online (default: $PGHOST or /run/pgrust).
  --online-port PORT        Connection port for --online (default: $PGPORT or
                            5432; must be numeric).
  --online-user USER        Connection user for --online (default: $PGUSER or
                            postgres).
  --online-db DB            Connection database for --online (default:
                            $PGDATABASE or postgres).
  --expected-owner USER     Expected owner for secret files and PGDATA
                            (default: postgres; name or numeric uid).
  --expected-version VER    Expected `postgres --version` pgrust version
                            (default: 0.4-beta).
  --expected-pg-major N     Expected major version for pgrust/PG18 tools
                            (default: 18).
  --expected-pg-compat VER  Expected PostgreSQL compatibility version in the
                            pgrust postgres version string and PGRUST_FORMAT
                            (default: 18.6).
  --json                    Print one JSON document to stdout (human lines are
                            suppressed; diagnostics go to stderr).
  --strict                  Treat WARN as failure for the exit status.
  -h, --help                Show this help and exit.

Exit codes:
  0  no FAIL (and no WARN with --strict)
  1  at least one FAIL (or WARN with --strict)
  2  usage error

Read-only and support boundary:
  - This tool is a prerequisite/deployment check, not a production
    certification. pgrust v0.4-beta remains v0.4-beta; see
    docs/production/single-node-support-matrix.md and docs/production/README.md.
  - PGDATA checks inspect metadata and small text markers (PG_VERSION,
    PGRUST_FORMAT, postgresql.conf/postgresql.auto.conf, signal/pid files)
    only. They do not read table/WAL/catalog data files and do not connect to
    a server. Server encoding (pgrust accepts UTF8 only at initdb and server
    startup), live runtime settings, recovery state, and pgrust.ha_lease_file
    are verified only with --online (one read-only SELECT batch via official
    PostgreSQL 18 psql; run as the service account or with local auth and
    libpq PGPASSFILE/PGPASSWORD from the environment; no password is accepted
    on the command line or printed). It still does not install/probe
    extensions or verify tables; see scripts/ops/preflight_upgrade.sh for
    online upgrade checks. --online does not prove backup/restore/PITR RTO/RPO,
    live workload behavior, fsync/power-loss, soak, or HA.
  - Official PostgreSQL 18 tools are still required for pg_dump/pg_restore/
    pg_basebackup/pg_verifybackup/PITR/migration; pgrust's bundled tools are
    not substitutes for the official backup/restore path.
  - WatchdogSec, non-sync io_method, or enabled pgrust HA lease settings are
    rejected as outside the frozen single-node baseline.
  - --backup-env never executes shell code, never sources the file, and never
    prints secret values or secret file contents.
EOF
}

usage_error() {
    printf '%s: error: %s\n' "$SCRIPT_NAME" "$*" >&2
    printf 'Try %s --help\n' "$SCRIPT_NAME" >&2
    exit 2
}

need_value() {
    if [ "$2" -lt 2 ]; then
        usage_error "option $1 requires a value"
    fi
}

record() {
    local id=$1 status=$2 detail=$3
    CHECK_IDS[CHECK_COUNT]=$id
    CHECK_STATUSES[CHECK_COUNT]=$status
    CHECK_DETAILS[CHECK_COUNT]=$detail
    CHECK_COUNT=$((CHECK_COUNT + 1))
    case "$status" in
        PASS) SUMMARY_PASS=$((SUMMARY_PASS + 1)) ;;
        WARN) SUMMARY_WARN=$((SUMMARY_WARN + 1)) ;;
        FAIL) SUMMARY_FAIL=$((SUMMARY_FAIL + 1)) ;;
    esac
    if [ "$JSON" -eq 0 ]; then
        printf '[%s] %s: %s\n' "$status" "$id" "$detail"
    fi
}

json_escape() {
    local s=$1
    s=$(printf '%s' "$s" | tr '\n\r\t' '   ' | LC_ALL=C sed -e 's/\\/\\\\/g' -e 's/"/\\"/g')
    printf '%s' "$s"
}

TRIM=""
trim_var() {
    TRIM=$1
    TRIM="${TRIM#"${TRIM%%[![:space:]]*}"}"
    TRIM="${TRIM%"${TRIM##*[![:space:]]}"}"
}

FIRST_LINE=""
first_line() {
    local s=$1
    s=${s%%$'\n'*}
    s=${s%$'\r'}
    trim_var "$s"
    FIRST_LINE=$TRIM
}

stat_mode_owner() {
    local path=$1 info
    if info=$(stat -c '%a %u:%g' "$path" 2>/dev/null); then
        printf '%s\n' "$info"
        return 0
    fi
    if info=$(stat -f '%Lp %u:%g' "$path" 2>/dev/null); then
        printf '%s\n' "$info"
        return 0
    fi
    return 1
}

owner_matches() {
    local uid=$1 expected=$2 actual exp_uid
    case "$expected" in
        ''|*[!0-9]*) ;;
        *) [ "$uid" = "$expected" ] && return 0; return 1 ;;
    esac
    if exp_uid=$(id -u "$expected" 2>/dev/null); then
        [ "$uid" = "$exp_uid" ] && return 0
        return 1
    fi
    actual=$(id -un "$uid" 2>/dev/null || true)
    [ -n "$actual" ] && [ "$actual" = "$expected" ]
}

path_looks_like_pgrust() {
    case "/$1/" in
        */pgrust/*) return 0 ;;
        *) return 1 ;;
    esac
}

is_owner_only_file_mode() {
    case "$1" in
        400|600|0400|0600) return 0 ;;
        *) return 1 ;;
    esac
}

is_env_file_mode() {
    case "$1" in
        400|600|640|440|0400|0600|0640|0440) return 0 ;;
        *) return 1 ;;
    esac
}

file_missing_lines() {
    local file=$1
    shift
    local IFS=$'\n'
    WANTS="$*" awk '
        BEGIN {
            n = split(ENVIRON["WANTS"], arr, "\n")
            for (i = 1; i <= n; i++) {
                if (arr[i] != "") wanted[arr[i]] = 1
            }
        }
        {
            line = $0
            sub(/^[[:space:]]+/, "", line)
            sub(/[[:space:]]+$/, "", line)
            if (line in wanted) found[line] = 1
        }
        END {
            bad = 0
            out = ""
            for (i = 1; i <= n; i++) {
                w = arr[i]
                if (w != "" && !(w in found)) {
                    out = out (out == "" ? "" : " ") w ";"
                    bad = 1
                }
            }
            if (bad) print out
            exit bad
        }
    ' "$file"
}

directive_missing_substrings() {
    local file=$1 key=$2
    shift 2
    local IFS=$'\n'
    NEEDLES="$*" awk -v key="$key" '
        BEGIN {
            sq = sprintf("%c", 39)
            n = split(ENVIRON["NEEDLES"], arr, "\n")
        }
        {
            line = $0
            sub(/^[[:space:]]+/, "", line)
            sub(/[[:space:]]+$/, "", line)
            prefix = key "="
            if (substr(line, 1, length(prefix)) == prefix) {
                key_seen = 1
                val = substr(line, length(prefix) + 1)
                for (i = 1; i <= n; i++) {
                    if (arr[i] != "" && index(val, arr[i]) > 0) found[arr[i]] = 1
                }
            }
        }
        END {
            bad = 0
            out = ""
            if (!key_seen) {
                out = key "=;"
                bad = 1
            } else {
                for (i = 1; i <= n; i++) {
                    if (arr[i] != "" && !(arr[i] in found)) {
                        out = out (out == "" ? "" : " ") key " contains " sq arr[i] sq ";"
                        bad = 1
                    }
                }
            }
            if (bad) print out
            exit bad
        }
    ' "$file"
}

directive_missing_tokens() {
    local file=$1 key=$2
    shift 2
    local IFS=$'\n'
    TOKENS="$*" awk -v key="$key" '
        BEGIN {
            n = split(ENVIRON["TOKENS"], arr, "\n")
        }
        {
            line = $0
            sub(/^[[:space:]]+/, "", line)
            sub(/[[:space:]]+$/, "", line)
            prefix = key "="
            if (substr(line, 1, length(prefix)) == prefix) {
                key_seen = 1
                val = substr(line, length(prefix) + 1)
                m = split(val, parts, /[[:space:]]+/)
                for (i = 1; i <= n; i++) {
                    for (j = 1; j <= m; j++) {
                        if (arr[i] != "" && parts[j] == arr[i]) found[arr[i]] = 1
                    }
                }
            }
        }
        END {
            bad = 0
            out = ""
            if (!key_seen) {
                out = key " token (missing " key "=);"
                bad = 1
            } else {
                for (i = 1; i <= n; i++) {
                    if (arr[i] != "" && !(arr[i] in found)) {
                        out = out (out == "" ? "" : " ") key " token " arr[i] ";"
                        bad = 1
                    }
                }
            }
            if (bad) print out
            exit bad
        }
    ' "$file"
}

service_unsupported_issues() {
    local file=$1
    awk '
        BEGIN { sq = sprintf("%c", 39) }
        {
            line = $0
            sub(/^[[:space:]]+/, "", line)
            sub(/[[:space:]]+$/, "", line)
            eq = index(line, "=")
            if (eq == 0) next
            key = substr(line, 1, eq - 1)
            val = substr(line, eq + 1)
            if (key == "WatchdogSec") watch = 1
            if (key == "Environment") {
                n = split("PGPASSWORD= BACKUP_ENCRYPT_PASSPHRASE= PITR_ENCRYPTED_PASSPHRASE= PITR_ENCRYPTED_MAC_KEY=", pats, " ")
                for (i = 1; i <= n; i++) {
                    if (index(val, pats[i]) > 0) envhit[pats[i]] = 1
                }
            }
            if (key == "ExecStart") {
                n = split("--experimental-pgrust-pitr|--mode pgrust", pats, "|")
                for (i = 1; i <= n; i++) {
                    if (index(val, pats[i]) > 0) exechit[pats[i]] = 1
                }
            }
        }
        END {
            out = ""
            if (watch) out = out (out == "" ? "" : " ") "WatchdogSec;"
            n = split("PGPASSWORD= BACKUP_ENCRYPT_PASSPHRASE= PITR_ENCRYPTED_PASSPHRASE= PITR_ENCRYPTED_MAC_KEY=", envpats, " ")
            for (i = 1; i <= n; i++) {
                if (envpats[i] in envhit) {
                    out = out (out == "" ? "" : " ") "Environment contains inline secret assignment " sq envpats[i] sq ";"
                }
            }
            n = split("--experimental-pgrust-pitr|--mode pgrust", execpats, "|")
            for (i = 1; i <= n; i++) {
                if (execpats[i] in exechit) {
                    out = out (out == "" ? "" : " ") "ExecStart contains experimental pgrust PITR flag " sq execpats[i] sq ";"
                }
            }
            if (out != "") {
                print out
                exit 1
            }
        }
    ' "$file"
}

timer_missing_items() {
    local file=$1 base=$2
    awk -v base="$base" '
        BEGIN { sq = sprintf("%c", 39) }
        {
            line = $0
            sub(/^[[:space:]]+/, "", line)
            sub(/[[:space:]]+$/, "", line)
            eq = index(line, "=")
            if (eq == 0) next
            key = substr(line, 1, eq - 1)
            val = substr(line, eq + 1)
            if (key == "OnCalendar" && val != "") has_oncal = 1
            if (key == "Persistent" && val == "true") has_persist = 1
            if (key == "AccuracySec" && val == "1m") has_accuracy = 1
            if (key == "RandomizedDelaySec") has_delay = 1
            if (key == "Unit" && val == base ".service") has_unit = 1
            if (key == "WantedBy") {
                n = split(val, parts, /[[:space:]]+/)
                for (i = 1; i <= n; i++) if (parts[i] == "timers.target") has_wanted = 1
            }
        }
        END {
            out = ""
            if (!has_oncal) out = out (out == "" ? "" : " ") sq "OnCalendar=" sq ";"
            if (!has_persist) out = out (out == "" ? "" : " ") sq "Persistent=true" sq ";"
            if (!has_accuracy) out = out (out == "" ? "" : " ") sq "AccuracySec=1m" sq ";"
            if (!has_delay) out = out (out == "" ? "" : " ") sq "RandomizedDelaySec=" sq ";"
            if (!has_unit) out = out (out == "" ? "" : " ") sq "Unit=" base ".service" sq ";"
            if (!has_wanted) out = out (out == "" ? "" : " ") sq "WantedBy=timers.target" sq ";"
            if (out != "") {
                print out
                exit 1
            }
        }
    ' "$file"
}

directive_key_present() {
    local file=$1 key=$2
    awk -v key="$key" '
        {
            line=$0
            sub(/^[[:space:]]+/, "", line)
            sub(/[[:space:]]+$/, "", line)
            prefix = key "="
            if (substr(line, 1, length(prefix)) == prefix) { found=1; exit }
        }
        END { exit(found ? 0 : 1) }
    ' "$file"
}

directive_values() {
    local file=$1 key=$2
    awk -v key="$key" '
        {
            line=$0
            sub(/^[[:space:]]+/, "", line)
            sub(/[[:space:]]+$/, "", line)
            prefix = key "="
            if (substr(line, 1, length(prefix)) == prefix) {
                print substr(line, length(prefix) + 1)
            }
        }
    ' "$file"
}

directive_all_values_equal() {
    local file=$1 key=$2 want=$3
    awk -v key="$key" -v want="$want" '
        {
            line=$0
            sub(/^[[:space:]]+/, "", line)
            sub(/[[:space:]]+$/, "", line)
            prefix = key "="
            if (substr(line, 1, length(prefix)) == prefix) {
                found=1
                val = substr(line, length(prefix) + 1)
                if (val != want) bad=1
            }
        }
        END { exit(found && !bad ? 0 : 1) }
    ' "$file"
}

version_major_matches() {
    local line=$1 major=$2
    [[ $line =~ (^|[^0-9])${major}([^0-9]|$) ]]
}

check_pgrust_tool() {
    local tool=$1 path out line expected
    path="$PGRUST_BIN_DIR/$tool"
    if [ ! -f "$path" ]; then
        record "artifact.pgrust.$tool" FAIL "missing pgrust binary: $path"
        return 0
    fi
    if [ ! -x "$path" ]; then
        record "artifact.pgrust.$tool" FAIL "pgrust binary is not executable: $path"
        return 0
    fi
    out=""
    if ! out=$("$path" --version 2>&1); then
        first_line "$out"
        record "artifact.pgrust.$tool" FAIL "$path --version failed: $FIRST_LINE"
        return 0
    fi
    first_line "$out"
    line=$FIRST_LINE
    if [ "$tool" = "postgres" ]; then
        POSTGRES_VERSION_LINE=$line
        expected="pgrust $EXPECTED_PGRUST_VERSION (PostgreSQL $EXPECTED_PG_COMPAT compatible)"
        if [ "$line" != "$expected" ]; then
            record "artifact.pgrust.$tool" FAIL "unexpected postgres --version: '$line' (expected '$expected')"
            return 0
        fi
        record "artifact.pgrust.$tool" PASS "$line"
        return 0
    fi
    case "$line" in
        *pgrust*) ;;
        *)
            record "artifact.pgrust.$tool" FAIL "version output does not identify a pgrust tool: '$line'"
            return 0
            ;;
    esac
    if ! version_major_matches "$line" "$EXPECTED_PG_MAJOR"; then
        record "artifact.pgrust.$tool" FAIL "version output does not target PostgreSQL major $EXPECTED_PG_MAJOR: '$line'"
        return 0
    fi
    record "artifact.pgrust.$tool" PASS "$line"
}

check_share_dir() {
    local missing="" count
    if [ ! -d "$SHARE_DIR" ]; then
        record "artifact.share" FAIL "share directory missing or not a directory: $SHARE_DIR"
        return 0
    fi
    [ -f "$SHARE_DIR/postgres.bki" ] || missing="$missing postgres.bki"
    [ -d "$SHARE_DIR/timezone" ] || missing="$missing timezone/"
    [ -d "$SHARE_DIR/extension" ] || missing="$missing extension/"
    if [ -n "$missing" ]; then
        record "artifact.share" FAIL "share directory $SHARE_DIR missing:$missing"
        return 0
    fi
    count=$(find "$SHARE_DIR/extension" -type f -name '*.control' 2>/dev/null | wc -l | tr -d ' ')
    record "artifact.share" PASS "share directory $SHARE_DIR has postgres.bki, timezone/ and extension/ ($count extension control file(s))"
}

check_pg_tool() {
    local tool=$1 required=$2 path out line
    path="$PG_BIN_DIR/$tool"
    if [ ! -f "$path" ] || [ ! -x "$path" ]; then
        if [ "$required" = "required" ]; then
            record "tools.pg.$tool" FAIL "required official PostgreSQL $EXPECTED_PG_MAJOR tool missing or not executable: $path"
        else
            record "tools.pg.$tool" WARN "optional official PostgreSQL $EXPECTED_PG_MAJOR tool missing or not executable: $path"
        fi
        return 0
    fi
    out=""
    if ! out=$("$path" --version 2>&1); then
        first_line "$out"
        record "tools.pg.$tool" FAIL "$path --version failed: $FIRST_LINE"
        return 0
    fi
    first_line "$out"
    line=$FIRST_LINE
    case "$line" in
        *pgrust*)
            record "tools.pg.$tool" FAIL "official PostgreSQL $EXPECTED_PG_MAJOR tool required, got pgrust-looking output: $line"
            return 0
            ;;
    esac
    if ! version_major_matches "$line" "$EXPECTED_PG_MAJOR"; then
        record "tools.pg.$tool" FAIL "official PostgreSQL $EXPECTED_PG_MAJOR tool required, got: $line"
        return 0
    fi
    if [ "$required" = "optional" ]; then
        record "tools.pg.$tool" PASS "optional tool present: $line"
    else
        record "tools.pg.$tool" PASS "$line"
    fi
}

check_pgrust_unit() {
    local unit="$DEPLOY_DIR/systemd/pgrust.service"
    local missing="" detail="" issues="" val
    if [ ! -f "$unit" ] || [ -L "$unit" ]; then
        record "deploy.pgrust_unit.baseline" FAIL "missing or non-regular systemd unit: $unit"
        record "deploy.pgrust_unit.unsupported" FAIL "cannot inspect missing unit: $unit"
        return 0
    fi

    if ! detail=$(file_missing_lines "$unit" "${PGRUST_UNIT_REQUIRED_LINES[@]}"); then
        missing="$missing $detail"
    fi
    if ! detail=$(directive_missing_substrings "$unit" ExecStart \
        'RUST_MIN_STACK=33554432' "\${PGRUST_BIN}" "-D \${PGDATA}" \
        'io_method=sync' 'max_stack_depth=60000' \
        "unix_socket_directories=\${PGRUST_SOCKET_DIR}"); then
        missing="$missing $detail"
    fi
    if ! detail=$(directive_missing_tokens "$unit" ReadWritePaths \
        /var/lib/pgrust /var/log/pgrust /run/pgrust); then
        missing="$missing $detail"
    fi

    if [ -n "$missing" ]; then
        record "deploy.pgrust_unit.baseline" FAIL "unit $unit missing baseline:$missing"
    else
        record "deploy.pgrust_unit.baseline" PASS "unit $unit matches single-node baseline (${#PGRUST_UNIT_REQUIRED_LINES[@]} directives plus ExecStart/ReadWritePaths tokens)"
    fi

    if directive_key_present "$unit" WatchdogSec; then
        issues="$issues WatchdogSec (hardware watchdog is not validated/supported in the v0.4-beta single-node baseline);"
    fi
    if directive_key_present "$unit" MemoryDenyWriteExecute; then
        if ! directive_all_values_equal "$unit" MemoryDenyWriteExecute false; then
            issues="$issues MemoryDenyWriteExecute must be false (JIT requires writable-then-executable mappings);"
        fi
    fi
    if [ -n "$issues" ]; then
        record "deploy.pgrust_unit.unsupported" FAIL "unsupported directive(s) in $unit:$issues"
    else
        record "deploy.pgrust_unit.unsupported" PASS "no WatchdogSec and MemoryDenyWriteExecute=false in $unit"
    fi
}

check_backup_units() {
    local base service timer missing="" issues="" detail val
    for base in "${BACKUP_UNIT_GROUPS[@]}"; do
        service="$DEPLOY_DIR/backup/$base.service"
        timer="$DEPLOY_DIR/backup/$base.timer"
        if [ ! -f "$service" ]; then
            missing="$missing backup/$base.service(missing);"
        else
            if ! detail=$(file_missing_lines "$service" "${BACKUP_SERVICE_REQUIRED_LINES[@]}"); then
                missing="$missing backup/$base.service($detail);"
            fi
            if ! directive_key_present "$service" ExecStart; then
                missing="$missing backup/$base.service('ExecStart=');"
            else
                while IFS= read -r val; do
                    case "$val" in
                        /opt/pgrust/scripts/ops/*) ;;
                        *) missing="$missing backup/$base.service('ExecStart not /opt/pgrust/scripts/ops/*');" ;;
                    esac
                done <<EOF
$(directive_values "$service" ExecStart)
EOF
            fi
        fi
        if [ ! -f "$timer" ]; then
            missing="$missing backup/$base.timer(missing);"
        else
            if ! detail=$(timer_missing_items "$timer" "$base"); then
                missing="$missing backup/$base.timer($detail);"
            fi
        fi
    done
    if [ -n "$missing" ]; then
        record "deploy.backup_units" FAIL "backup unit template issues:$missing"
    else
        record "deploy.backup_units" PASS "all ${#BACKUP_UNIT_GROUPS[@]} backup/pitr/prune service+timer templates match baseline"
    fi

    for base in "${BACKUP_UNIT_GROUPS[@]}"; do
        service="$DEPLOY_DIR/backup/$base.service"
        if [ ! -f "$service" ]; then
            continue
        fi
        if ! detail=$(service_unsupported_issues "$service"); then
            issues="$issues backup/$base.service $detail"
        fi
    done
    if [ -n "$issues" ]; then
        record "deploy.backup_units.unsupported" FAIL "unsupported backup unit configuration:$issues"
    else
        record "deploy.backup_units.unsupported" PASS "no WatchdogSec, inline secret assignments, or experimental pgrust PITR flags in backup units"
    fi
}

check_example_file() {
    local id=$1 file=$2
    shift 2
    local missing=""
    if [ ! -f "$file" ]; then
        record "$id" FAIL "missing example file: $file"
        return 0
    fi
    if ! missing=$(file_missing_lines "$file" "$@"); then
        record "$id" FAIL "example $file missing baseline: $missing"
    else
        record "$id" PASS "example $file matches baseline"
    fi
}

check_secret_file() {
    local id=$1 label=$2 path=$3 info mode rest uid gid
    case "$path" in
        /*) ;;
        *)
            record "$id" FAIL "$label path must be absolute: $path"
            return 0
            ;;
    esac
    if [ -L "$path" ]; then
        record "$id" FAIL "$label must not be a symlink: $path"
        return 0
    fi
    if [ ! -e "$path" ]; then
        record "$id" FAIL "$label missing: $path"
        return 0
    fi
    if [ ! -f "$path" ]; then
        record "$id" FAIL "$label is not a regular file: $path"
        return 0
    fi
    info=$(stat_mode_owner "$path") || {
        record "$id" FAIL "could not stat $label: $path"
        return 0
    }
    mode=${info%% *}
    rest=${info#* }
    uid=${rest%%:*}
    gid=${rest#*:}
    if [ "$uid" = "0" ]; then
        record "$id" FAIL "$label must not be owned by root: $path (uid=$uid gid=$gid mode=$mode)"
        return 0
    fi
    if ! owner_matches "$uid" "$EXPECTED_OWNER"; then
        record "$id" FAIL "$label owner uid=$uid does not match expected owner '$EXPECTED_OWNER': $path"
        return 0
    fi
    if ! is_owner_only_file_mode "$mode"; then
        record "$id" FAIL "$label $path mode=$mode must be 0400 or 0600 owned by '$EXPECTED_OWNER' (group/other access forbidden)"
        return 0
    fi
    record "$id" PASS "$label metadata-ok: $path mode=$mode owner='$EXPECTED_OWNER' (content not read)"
}

parse_env_line() {
    # Parses one non-comment KEY=VALUE env line into PARSE_KEY/PARSE_VAL or
    # sets PARSE_ERROR. Never evaluates shell syntax.
    local line=$1 rawkey rawval
    PARSE_KEY=""
    PARSE_VAL=""
    PARSE_ERROR=""
    case "$line" in
        *=*) ;;
        *) PARSE_ERROR="malformed env line without '='"; return 1 ;;
    esac
    rawkey=${line%%=*}
    rawval=${line#*=}
    trim_var "$rawkey"
    rawkey=$TRIM
    trim_var "$rawval"
    rawval=$TRIM
    case "$rawkey" in
        ''|*[!A-Za-z0-9_]*|[0-9]*)
            PARSE_ERROR="malformed env key"
            return 1
            ;;
    esac
    case "$rawval" in
        \"*\")
            rawval=${rawval#\"}
            rawval=${rawval%\"}
            ;;
        \'*\')
            rawval=${rawval#\'}
            rawval=${rawval%\'}
            ;;
    esac
    PARSE_KEY=$rawkey
    PARSE_VAL=$rawval
    return 0
}

check_backup_env() {
    local file=$1 info mode rest uid gid line
    local file_issues="" unsupported=""
    local PARSE_KEY="" PARSE_VAL="" PARSE_ERROR=""
    local BE_PGPASSFILE="" BE_BACKUP_ENCRYPT="" BE_BACKUP_PASSPHRASE_FILE=""
    local BE_PITR_PASSPHRASE_FILE="" BE_PITR_MAC_KEY_FILE="" BE_PG_BIN=""
    local BE_BACKUP_OFFSITE_IMMUTABLE="" BE_BACKUP_OFFSITE_KEEP="" BE_BACKUP_OFFSITE_DIR=""
    local BE_BACKUP_CADENCE_REQUIRE_ENCRYPTION="" BE_BACKUP_KMS_WRAP=""
    local BE_PITR_OFFSITE_IMMUTABLE="" BE_PITR_OFFSITE_DIR="" BE_PITR_WAL_OFFSITE_DIR=""
    local BE_PITR_ARGS="" BE_PITR_PGRUST_BIN_SET=0 BE_PITR_PGRUST_SHAREDIR_SET=0
    local forbidden_keys=""

    if [ -L "$file" ]; then
        record "backup_env.file" FAIL "backup env must not be a symlink: $file"
        return 0
    fi
    if [ ! -e "$file" ]; then
        record "backup_env.file" FAIL "backup env file missing: $file"
        return 0
    fi
    if [ ! -f "$file" ]; then
        record "backup_env.file" FAIL "backup env is not a regular file: $file"
        return 0
    fi
    if [ ! -r "$file" ]; then
        record "backup_env.file" FAIL "backup env is not readable: $file"
        return 0
    fi
    info=$(stat_mode_owner "$file") || {
        record "backup_env.file" FAIL "could not stat backup env: $file"
        return 0
    }
    mode=${info%% *}
    rest=${info#* }
    uid=${rest%%:*}
    gid=${rest#*:}
    if [ "$uid" != "0" ] && ! owner_matches "$uid" "$EXPECTED_OWNER"; then
        file_issues="$file_issues owner uid=$uid gid=$gid must be root or expected owner '$EXPECTED_OWNER';"
    fi
    if ! is_env_file_mode "$mode"; then
        file_issues="$file_issues mode=$mode must be 0400/0440/0600/0640 (no group-write or world access);"
    fi

    while IFS= read -r line || [ -n "$line" ]; do
        line=${line%$'\r'}
        trim_var "$line"
        line=$TRIM
        case "$line" in
            ''|'#'*) continue ;;
        esac
        if ! parse_env_line "$line"; then
            file_issues="$file_issues $PARSE_ERROR;"
            continue
        fi
        case "$PARSE_KEY" in
            PGPASSWORD|BACKUP_ENCRYPT_PASSPHRASE|PITR_ENCRYPTED_PASSPHRASE|PITR_ENCRYPTED_MAC_KEY)
                forbidden_keys="$forbidden_keys $PARSE_KEY"
                ;;
            PGPASSFILE) BE_PGPASSFILE=$PARSE_VAL ;;
            BACKUP_ENCRYPT) BE_BACKUP_ENCRYPT=$PARSE_VAL ;;
            BACKUP_ENCRYPT_PASSPHRASE_FILE) BE_BACKUP_PASSPHRASE_FILE=$PARSE_VAL ;;
            BACKUP_KMS_WRAP_COMMAND) BE_BACKUP_KMS_WRAP=$PARSE_VAL ;;
            BACKUP_OFFSITE_IMMUTABLE) BE_BACKUP_OFFSITE_IMMUTABLE=$PARSE_VAL ;;
            BACKUP_OFFSITE_KEEP) BE_BACKUP_OFFSITE_KEEP=$PARSE_VAL ;;
            BACKUP_OFFSITE_DIR) BE_BACKUP_OFFSITE_DIR=$PARSE_VAL ;;
            BACKUP_CADENCE_REQUIRE_ENCRYPTION) BE_BACKUP_CADENCE_REQUIRE_ENCRYPTION=$PARSE_VAL ;;
            PITR_ENCRYPTED_PASSPHRASE_FILE) BE_PITR_PASSPHRASE_FILE=$PARSE_VAL ;;
            PITR_ENCRYPTED_MAC_KEY_FILE) BE_PITR_MAC_KEY_FILE=$PARSE_VAL ;;
            PITR_ENCRYPTED_OFFSITE_IMMUTABLE) BE_PITR_OFFSITE_IMMUTABLE=$PARSE_VAL ;;
            PITR_ENCRYPTED_OFFSITE_DIR) BE_PITR_OFFSITE_DIR=$PARSE_VAL ;;
            PITR_ENCRYPTED_WAL_OFFSITE_DIR) BE_PITR_WAL_OFFSITE_DIR=$PARSE_VAL ;;
            PITR_ENCRYPTED_ARGS) BE_PITR_ARGS=$PARSE_VAL ;;
            PITR_ENCRYPTED_PGRUST_BIN) BE_PITR_PGRUST_BIN_SET=1 ;;
            PITR_ENCRYPTED_PGRUST_SHAREDIR) BE_PITR_PGRUST_SHAREDIR_SET=1 ;;
            PG_BIN) BE_PG_BIN=$PARSE_VAL ;;
        esac
    done < "$file"

    if [ -n "$file_issues" ]; then
        record "backup_env.file" FAIL "backup env $file:$file_issues"
    else
        record "backup_env.file" PASS "backup env $file metadata/syntax OK (mode=$mode owner='$EXPECTED_OWNER'; values not echoed)"
    fi

    if [ -n "$forbidden_keys" ]; then
        unsupported="$unsupported secret VALUE key(s) must not appear in env file:$forbidden_keys;"
    fi
    if [ "$BE_PITR_PGRUST_BIN_SET" -eq 1 ] || [ "$BE_PITR_PGRUST_SHAREDIR_SET" -eq 1 ]; then
        unsupported="$unsupported experimental pgrust-source PITR path configured (PITR_ENCRYPTED_PGRUST_*); native PG18 is the supported production path;"
    fi
    case "$BE_PITR_ARGS" in
        *--mode\ pgrust*|*--experimental-pgrust-pitr*|*--pgrust-bin*)
            unsupported="$unsupported experimental pgrust-source PITR flags in PITR_ENCRYPTED_ARGS (--mode pgrust/--experimental-pgrust-pitr);"
            ;;
    esac
    case "$BE_BACKUP_ENCRYPT" in
        ''|none|openssl-aes-256-cbc|kms-envelope|auto) ;;
        *)
            unsupported="$unsupported invalid BACKUP_ENCRYPT mode '$BE_BACKUP_ENCRYPT';"
            ;;
    esac
    if [ "$BE_BACKUP_ENCRYPT" = "none" ] && [ "$BE_BACKUP_CADENCE_REQUIRE_ENCRYPTION" = "1" ]; then
        unsupported="$unsupported BACKUP_ENCRYPT=none contradicts BACKUP_CADENCE_REQUIRE_ENCRYPTION=1;"
    fi
    if [ "$BE_BACKUP_OFFSITE_IMMUTABLE" = "1" ]; then
        if [ -n "$BE_BACKUP_OFFSITE_KEEP" ]; then
            unsupported="$unsupported BACKUP_OFFSITE_IMMUTABLE=1 is incompatible with non-empty BACKUP_OFFSITE_KEEP;"
        fi
        if [ -z "$BE_BACKUP_OFFSITE_DIR" ]; then
            unsupported="$unsupported BACKUP_OFFSITE_IMMUTABLE=1 requires BACKUP_OFFSITE_DIR;"
        fi
    fi
    if [ "$BE_PITR_OFFSITE_IMMUTABLE" = "1" ]; then
        if [ -z "$BE_PITR_OFFSITE_DIR" ] && [ -z "$BE_PITR_WAL_OFFSITE_DIR" ]; then
            unsupported="$unsupported PITR_ENCRYPTED_OFFSITE_IMMUTABLE=1 requires PITR_ENCRYPTED_OFFSITE_DIR or PITR_ENCRYPTED_WAL_OFFSITE_DIR;"
        fi
    fi
    if [ -n "$unsupported" ]; then
        record "backup_env.unsupported" FAIL "unsupported backup env configuration:$unsupported"
    else
        record "backup_env.unsupported" PASS "no secret VALUE keys, experimental pgrust PITR flags, or inconsistent encryption/immutable settings"
    fi

    if [ -z "$BE_PG_BIN" ]; then
        record "backup_env.pg_bin" WARN "PG_BIN not set in backup env (unit default /usr/lib/postgresql/18/bin may apply)"
    elif path_looks_like_pgrust "$BE_PG_BIN"; then
        record "backup_env.pg_bin" FAIL "PG_BIN points at pgrust tools, not official PostgreSQL $EXPECTED_PG_MAJOR tools: $BE_PG_BIN"
    elif [ "$BE_PG_BIN" != "$PG_BIN_DIR" ]; then
        record "backup_env.pg_bin" WARN "PG_BIN=$BE_PG_BIN differs from --pg-bin $PG_BIN_DIR; ensure both point at official PostgreSQL $EXPECTED_PG_MAJOR"
    else
        record "backup_env.pg_bin" PASS "PG_BIN matches --pg-bin ($PG_BIN_DIR)"
    fi

    if [ -n "$BE_PGPASSFILE" ]; then
        check_secret_file "backup_env.secret.pgpass" "PGPASSFILE" "$BE_PGPASSFILE"
    else
        record "backup_env.secret.pgpass" WARN "PGPASSFILE not set in backup env (unit default /etc/pgrust-backup/pgpass may apply)"
    fi

    if [ -n "$BE_BACKUP_PASSPHRASE_FILE" ]; then
        check_secret_file "backup_env.secret.backup_passphrase" "BACKUP_ENCRYPT_PASSPHRASE_FILE" "$BE_BACKUP_PASSPHRASE_FILE"
    else
        case "$BE_BACKUP_ENCRYPT" in
            none|kms-envelope)
                record "backup_env.secret.backup_passphrase" PASS "BACKUP_ENCRYPT_PASSPHRASE_FILE not configured (BACKUP_ENCRYPT=$BE_BACKUP_ENCRYPT)"
                ;;
            auto)
                if [ -n "$BE_BACKUP_KMS_WRAP" ]; then
                    record "backup_env.secret.backup_passphrase" PASS "BACKUP_ENCRYPT_PASSPHRASE_FILE not configured (auto with KMS wrap command)"
                else
                    record "backup_env.secret.backup_passphrase" FAIL "BACKUP_ENCRYPT=auto requires BACKUP_ENCRYPT_PASSPHRASE_FILE or BACKUP_KMS_WRAP_COMMAND"
                fi
                ;;
            openssl-aes-256-cbc)
                record "backup_env.secret.backup_passphrase" FAIL "BACKUP_ENCRYPT=openssl-aes-256-cbc requires BACKUP_ENCRYPT_PASSPHRASE_FILE"
                ;;
            '')
                record "backup_env.secret.backup_passphrase" WARN "BACKUP_ENCRYPT_PASSPHRASE_FILE not set (unit default BACKUP_ENCRYPT=openssl-aes-256-cbc requires it)"
                ;;
        esac
    fi

    if [ -n "$BE_PITR_PASSPHRASE_FILE" ]; then
        check_secret_file "backup_env.secret.pitr_passphrase" "PITR_ENCRYPTED_PASSPHRASE_FILE" "$BE_PITR_PASSPHRASE_FILE"
    else
        record "backup_env.secret.pitr_passphrase" WARN "PITR_ENCRYPTED_PASSPHRASE_FILE not set (required when pgrust-pitr-encrypted-verify.timer is enabled)"
    fi

    if [ -n "$BE_PITR_MAC_KEY_FILE" ]; then
        check_secret_file "backup_env.secret.pitr_mac_key" "PITR_ENCRYPTED_MAC_KEY_FILE" "$BE_PITR_MAC_KEY_FILE"
    else
        record "backup_env.secret.pitr_mac_key" PASS "PITR_ENCRYPTED_MAC_KEY_FILE not configured (optional; derived-MAC compatibility)"
    fi
    return 0
}

pgconf_values() {
    local file=$1 key=$2
    [ -f "$file" ] || return 0
    awk -v key="$key" '
        {
            line=$0
            sub(/^[[:space:]]+/, "", line)
            sub(/[[:space:]]+$/, "", line)
            if (line == "" || substr(line, 1, 1) == "#") next
            pos = index(line, "=")
            if (pos == 0) next
            k = substr(line, 1, pos - 1)
            sub(/^[[:space:]]+/, "", k)
            sub(/[[:space:]]+$/, "", k)
            if (k != key) next
            v = substr(line, pos + 1)
            sub(/^[[:space:]]+/, "", v)
            sub(/[[:space:]]+$/, "", v)
            sq = sprintf("%c", 39)
            dq = sprintf("%c", 34)
            if (length(v) >= 2 && substr(v, 1, 1) == sq && substr(v, length(v), 1) == sq) {
                v = substr(v, 2, length(v) - 2)
            } else if (length(v) >= 2 && substr(v, 1, 1) == dq && substr(v, length(v), 1) == dq) {
                v = substr(v, 2, length(v) - 2)
            }
            if (v != "") print v
        }
    ' "$file"
}

check_pgrust_format_marker() {
    local path="$1/PGRUST_FORMAT"
    local line key val size xlog_lc
    local seen_mv=0 seen_fv=0 seen_pg=0 seen_pgc=0 seen_cat=0 seen_xlog=0 seen_pgrc=0
    local mv="" fv="" pg="" pgc="" cat="" xlog="" pgrc=""
    local bad="" missing="" duplicate=""
    if [ ! -e "$path" ] && [ ! -L "$path" ]; then
        record "data_dir.pgrust_format" WARN "missing PGRUST_FORMAT marker (legacy PostgreSQL $EXPECTED_PG_COMPAT / pre-marker pgrust data directory accepted as baseline; pgrust v0.4 initdb writes it; preflight never writes)"
        return 0
    fi
    if [ -L "$path" ] || [ ! -f "$path" ] || [ ! -r "$path" ]; then
        record "data_dir.pgrust_format" FAIL "PGRUST_FORMAT is not a readable regular non-symlink file: $path"
        return 0
    fi
    size=$(wc -c < "$path" 2>/dev/null | tr -d ' ')
    case "$size" in
        ''|*[!0-9]*)
            record "data_dir.pgrust_format" FAIL "could not determine PGRUST_FORMAT size: $path"
            return 0
            ;;
        *)
            if [ "$size" -gt "$EXPECTED_PGRUST_FORMAT_MAX_BYTES" ]; then
                record "data_dir.pgrust_format" FAIL "PGRUST_FORMAT is too large ($size bytes; maximum $EXPECTED_PGRUST_FORMAT_MAX_BYTES)"
                return 0
            fi
            ;;
    esac
    while IFS= read -r line || [ -n "$line" ]; do
        line=${line%$'\r'}
        trim_var "$line"
        line=$TRIM
        case "$line" in
            ''|'#'*) continue ;;
        esac
        case "$line" in
            *=*) ;;
            *)
                bad="malformed marker line (expected key=value)"
                break
                ;;
        esac
        key=${line%%=*}
        val=${line#*=}
        trim_var "$key"
        key=$TRIM
        trim_var "$val"
        val=$TRIM
        if [ -z "$key" ] || [ -z "$val" ]; then
            bad="malformed marker line with empty key or value"
            break
        fi
        case "$key" in
            marker_version)
                if [ "$seen_mv" -eq 1 ]; then duplicate=$key; break; fi
                seen_mv=1; mv=$val ;;
            pgrust_format_version)
                if [ "$seen_fv" -eq 1 ]; then duplicate=$key; break; fi
                seen_fv=1; fv=$val ;;
            pg_compat_version)
                if [ "$seen_pg" -eq 1 ]; then duplicate=$key; break; fi
                seen_pg=1; pg=$val ;;
            pg_control_version)
                if [ "$seen_pgc" -eq 1 ]; then duplicate=$key; break; fi
                seen_pgc=1; pgc=$val ;;
            catalog_version_no)
                if [ "$seen_cat" -eq 1 ]; then duplicate=$key; break; fi
                seen_cat=1; cat=$val ;;
            xlog_page_magic)
                if [ "$seen_xlog" -eq 1 ]; then duplicate=$key; break; fi
                seen_xlog=1; xlog=$val ;;
            pgrc_format_version)
                if [ "$seen_pgrc" -eq 1 ]; then duplicate=$key; break; fi
                seen_pgrc=1; pgrc=$val ;;
            *)
                bad="unknown field '$key'"
                break
                ;;
        esac
    done < "$path"
    if [ -n "$duplicate" ]; then
        bad="duplicate field '$duplicate'"
    fi
    if [ -z "$bad" ]; then
        [ "$seen_mv" -eq 1 ] || missing="$missing marker_version"
        [ "$seen_fv" -eq 1 ] || missing="$missing pgrust_format_version"
        [ "$seen_pg" -eq 1 ] || missing="$missing pg_compat_version"
        [ "$seen_pgc" -eq 1 ] || missing="$missing pg_control_version"
        [ "$seen_cat" -eq 1 ] || missing="$missing catalog_version_no"
        [ "$seen_xlog" -eq 1 ] || missing="$missing xlog_page_magic"
        [ "$seen_pgrc" -eq 1 ] || missing="$missing pgrc_format_version"
        if [ -n "$missing" ]; then
            bad="missing required field(s):$missing"
        fi
    fi
    if [ -z "$bad" ] && [ "$mv" != "$EXPECTED_PGRUST_MARKER_VERSION" ]; then
        bad="unsupported marker_version=$mv (expected $EXPECTED_PGRUST_MARKER_VERSION)"
    fi
    if [ -z "$bad" ] && [ "$fv" != "$EXPECTED_PGRUST_FORMAT_VERSION" ]; then
        bad="unsupported pgrust_format_version=$fv (expected $EXPECTED_PGRUST_FORMAT_VERSION; dump/restore into a new cluster if newer)"
    fi
    if [ -z "$bad" ] && [ "$pg" != "$EXPECTED_PG_COMPAT" ]; then
        bad="pg_compat_version=$pg (expected $EXPECTED_PG_COMPAT)"
    fi
    if [ -z "$bad" ] && [ "$pgc" != "$EXPECTED_PG_CONTROL_VERSION" ]; then
        bad="pg_control_version=$pgc (expected $EXPECTED_PG_CONTROL_VERSION)"
    fi
    if [ -z "$bad" ] && [ "$cat" != "$EXPECTED_CATALOG_VERSION_NO" ]; then
        bad="catalog_version_no=$cat (expected $EXPECTED_CATALOG_VERSION_NO)"
    fi
    if [ -z "$bad" ]; then
        xlog_lc=$(printf '%s' "$xlog" | tr 'ABCDEF' 'abcdef')
        if [ "$xlog_lc" != "$EXPECTED_PGRUST_XLOG_PAGE_MAGIC" ]; then
            bad="xlog_page_magic=$xlog (expected $EXPECTED_PGRUST_XLOG_PAGE_MAGIC)"
        fi
    fi
    if [ -z "$bad" ] && [ "$pgrc" != "$EXPECTED_PGRUST_PGRC_FORMAT_VERSION" ]; then
        bad="pgrc_format_version=$pgrc (expected $EXPECTED_PGRUST_PGRC_FORMAT_VERSION)"
    fi
    if [ -n "$bad" ]; then
        record "data_dir.pgrust_format" FAIL "invalid PGRUST_FORMAT marker ($path): $bad"
        return 0
    fi
    record "data_dir.pgrust_format" PASS "PGRUST_FORMAT marker valid: marker_version=$mv pgrust_format_version=$fv pg_compat_version=$pg pg_control_version=$pgc catalog_version_no=$cat xlog_page_magic=$xlog pgrc_format_version=$pgrc"
}

check_data_dir() {
    local dir=$1 info mode rest uid gid issues="" line_val path
    if [ -L "$dir" ] || [ ! -d "$dir" ]; then
        record "data_dir.path" FAIL "data directory must be an existing non-symlink directory: $dir"
        return 0
    fi
    info=$(stat_mode_owner "$dir") || {
        record "data_dir.metadata" FAIL "could not stat data directory: $dir"
        return 0
    }
    mode=${info%% *}
    rest=${info#* }
    uid=${rest%%:*}
    gid=${rest#*:}
    if [ "$uid" = "0" ]; then
        issues="$issues owned by root (must run as service user '$EXPECTED_OWNER');"
    elif ! owner_matches "$uid" "$EXPECTED_OWNER"; then
        issues="$issues owner uid=$uid does not match expected owner '$EXPECTED_OWNER';"
    fi
    case "$mode" in
        700|0700) ;;
        *) issues="$issues mode=$mode must be 0700;" ;;
    esac
    if [ -n "$issues" ]; then
        record "data_dir.metadata" FAIL "data directory $dir:$issues (uid=$uid gid=$gid mode=$mode)"
    else
        record "data_dir.metadata" PASS "data directory $dir mode=$mode owner='$EXPECTED_OWNER' (not root)"
    fi

    path="$dir/PG_VERSION"
    if [ -L "$path" ] || [ ! -f "$path" ] || [ ! -r "$path" ]; then
        record "data_dir.pg_version" FAIL "PG_VERSION missing or not a readable regular non-symlink file: $path"
    else
        line_val=""
        IFS= read -r line_val < "$path" || true
        line_val=${line_val%$'\r'}
        trim_var "$line_val"
        line_val=$TRIM
        if [ "$line_val" = "$EXPECTED_PG_MAJOR" ]; then
            record "data_dir.pg_version" PASS "PG_VERSION=$line_val"
        else
            record "data_dir.pg_version" FAIL "PG_VERSION='$line_val' (expected '$EXPECTED_PG_MAJOR'; PG_VERSION is the major-version marker; PGRUST_FORMAT carries pg_compat_version '$EXPECTED_PG_COMPAT')"
        fi
    fi

    check_pgrust_format_marker "$dir"

    path="$dir/global/pg_control"
    if [ -L "$path" ] || [ ! -f "$path" ] || [ ! -s "$path" ]; then
        record "data_dir.control" FAIL "global/pg_control missing or empty/non-regular: $path"
    else
        record "data_dir.control" PASS "global/pg_control present (content not read)"
    fi

    if [ -d "$dir/base" ] && [ -d "$dir/pg_wal" ] && [ -d "$dir/global" ]; then
        record "data_dir.layout" PASS "base/, pg_wal/, and global/ present"
    else
        record "data_dir.layout" FAIL "missing expected PGDATA directories (base/, pg_wal/, global/)"
    fi

    if [ -e "$dir/standby.signal" ] || [ -L "$dir/standby.signal" ]; then
        record "data_dir.signal" FAIL "standby.signal present: standby/HA replica is outside the single-node support matrix"
    elif [ -e "$dir/recovery.signal" ] || [ -L "$dir/recovery.signal" ]; then
        record "data_dir.signal" WARN "recovery.signal present: ensure this is an intentional recovery/PITR target, not a running primary"
    else
        record "data_dir.signal" PASS "no standby.signal or recovery.signal"
    fi

    issues=""
    while IFS= read -r line_val; do
        if [ -n "$line_val" ]; then
            issues="$issues pgrust.ha_lease_file is configured ($line_val): HA lease gate is outside the single-node support matrix;"
        fi
    done <<EOF
$(pgconf_values "$dir/postgresql.conf" "pgrust.ha_lease_file")
$(pgconf_values "$dir/postgresql.auto.conf" "pgrust.ha_lease_file")
EOF
    if [ -n "$issues" ]; then
        record "data_dir.unsupported" FAIL "unsupported config in $dir:$issues"
    else
        record "data_dir.unsupported" PASS "no pgrust.ha_lease_file configured in postgresql.conf/postgresql.auto.conf"
    fi

    if [ -e "$dir/postmaster.pid" ] || [ -L "$dir/postmaster.pid" ]; then
        record "data_dir.running" WARN "postmaster.pid present (server may be running or stale); preflight inspected metadata read-only"
    else
        record "data_dir.running" PASS "no postmaster.pid"
    fi
    return 0
}

online_expected_version_num() {
    local major minor
    case "$EXPECTED_PG_COMPAT" in
        *.*) ;;
        *) return 1 ;;
    esac
    major=${EXPECTED_PG_COMPAT%%.*}
    minor=${EXPECTED_PG_COMPAT#*.}
    case "$major" in ''|*[!0-9]*) return 1 ;; esac
    case "$minor" in ''|*[!0-9]*) return 1 ;; esac
    printf '%s\n' $((major * 10000 + minor))
}

check_online_baseline() {
    local psql_bin="$PG_BIN_DIR/psql"
    local query output row srv_version srv_num srv_encoding data_checksums
    local in_recovery io_method stack_depth stack_norm ha_lease version_banner
    local non_utf8_dbs expected_num detail
    if [ ! -f "$psql_bin" ] || [ ! -x "$psql_bin" ]; then
        record "online.connection" FAIL "official PostgreSQL $EXPECTED_PG_MAJOR psql missing or not executable: $psql_bin"
        return 0
    fi
    query="SELECT current_setting('server_version'), current_setting('server_version_num'), current_setting('server_encoding'), current_setting('data_checksums'), pg_is_in_recovery(), current_setting('io_method'), current_setting('max_stack_depth'), coalesce(current_setting('pgrust.ha_lease_file', true), ''), version(), (SELECT count(*) FROM pg_database WHERE encoding <> 6)"
    if ! output=$(PGCONNECT_TIMEOUT="${PGCONNECT_TIMEOUT:-5}" "$psql_bin" -X -w -A -t -F '|' \
        -v ON_ERROR_STOP=1 -h "$ONLINE_HOST" -p "$ONLINE_PORT" -U "$ONLINE_USER" \
        -d "$ONLINE_DB" -c "$query" 2>&1); then
        first_line "$output"
        record "online.connection" FAIL "official psql could not query host=$ONLINE_HOST port=$ONLINE_PORT user=$ONLINE_USER db=$ONLINE_DB: $FIRST_LINE"
        return 0
    fi
    row=$(printf '%s\n' "$output" | sed -n '1p')
    IFS='|' read -r srv_version srv_num srv_encoding data_checksums in_recovery \
        io_method stack_depth ha_lease version_banner non_utf8_dbs <<EOF
$row
EOF
    if [ -z "$srv_version" ] || [ -z "$srv_num" ] || [ -z "$srv_encoding" ] || \
        [ -z "$data_checksums" ] || [ -z "$in_recovery" ] || [ -z "$io_method" ] || \
        [ -z "$stack_depth" ] || [ -z "$version_banner" ] || [ -z "$non_utf8_dbs" ]; then
        record "online.connection" FAIL "unexpected psql output for online baseline query (host=$ONLINE_HOST port=$ONLINE_PORT db=$ONLINE_DB)"
        return 0
    fi
    record "online.connection" PASS "official psql connected to host=$ONLINE_HOST port=$ONLINE_PORT user=$ONLINE_USER db=$ONLINE_DB (single read-only SELECT batch)"

    detail="ok"
    case "$version_banner" in
        *"PostgreSQL $EXPECTED_PG_COMPAT"*) ;;
        *) detail="missing 'PostgreSQL $EXPECTED_PG_COMPAT'" ;;
    esac
    case "$version_banner" in
        *"pgrust $EXPECTED_PGRUST_VERSION"*) ;;
        *) detail="missing 'pgrust $EXPECTED_PGRUST_VERSION'" ;;
    esac
    if [ "$detail" = "ok" ]; then
        record "online.version" PASS "$version_banner"
    else
        record "online.version" FAIL "unexpected version() banner ($detail): $version_banner"
    fi

    detail=""
    if [ "$srv_version" != "$EXPECTED_PG_COMPAT" ]; then
        detail="server_version='$srv_version' (expected '$EXPECTED_PG_COMPAT')"
    fi
    expected_num=""
    if expected_num=$(online_expected_version_num); then
        if [ "$srv_num" != "$expected_num" ]; then
            if [ -n "$detail" ]; then detail="$detail; "; fi
            detail="${detail}server_version_num='$srv_num' (expected '$expected_num')"
        fi
    fi
    if [ -z "$detail" ]; then
        record "online.server_version" PASS "server_version=$srv_version server_version_num=$srv_num"
    else
        record "online.server_version" FAIL "$detail"
    fi

    detail=""
    if [ "$srv_encoding" != "UTF8" ]; then
        detail="server_encoding='$srv_encoding' (expected UTF8)"
    fi
    case "$non_utf8_dbs" in
        0) ;;
        ''|*[!0-9]*)
            if [ -n "$detail" ]; then detail="$detail; "; fi
            detail="${detail}non-UTF8 database count='$non_utf8_dbs' is not numeric" ;;
        *)
            if [ -n "$detail" ]; then detail="$detail; "; fi
            detail="${detail}$non_utf8_dbs non-UTF8 database(s) present (expected 0)" ;;
    esac
    if [ -z "$detail" ]; then
        record "online.encoding" PASS "server_encoding=UTF8; 0 non-UTF8 databases"
    else
        record "online.encoding" FAIL "$detail (pgrust v0.4 accepts UTF8 only)"
    fi

    if [ "$data_checksums" = "on" ]; then
        record "online.checksums" PASS "data_checksums=on"
    else
        record "online.checksums" FAIL "data_checksums='$data_checksums' (expected on; --no-data-checksums is outside the single-node baseline)"
    fi

    case "$in_recovery" in
        f|false|off|0)
            record "online.recovery" PASS "pg_is_in_recovery=$in_recovery (primary, not in recovery)" ;;
        *)
            record "online.recovery" FAIL "pg_is_in_recovery=$in_recovery (expected f/false; standby/HA is outside the single-node baseline)" ;;
    esac

    if [ "$io_method" = "sync" ]; then
        record "online.io_method" PASS "io_method=sync"
    else
        record "online.io_method" FAIL "io_method='$io_method' (expected sync; worker is experimental/outside the single-node baseline)"
    fi

    stack_norm=$(printf '%s' "$stack_depth" | tr -d '[:space:]')
    case "$stack_norm" in
        60000|60000kB)
            record "online.max_stack_depth" PASS "max_stack_depth=$stack_depth" ;;
        *)
            record "online.max_stack_depth" FAIL "max_stack_depth='$stack_depth' (expected 60000 / 60000kB)" ;;
    esac

    if [ -z "$ha_lease" ]; then
        record "online.ha_lease" PASS "pgrust.ha_lease_file unset (HA lease gate disabled)"
    else
        record "online.ha_lease" FAIL "pgrust.ha_lease_file is enabled ('$ha_lease'): HA lease gate is outside the single-node baseline"
    fi
    return 0
}

# --- Argument parsing -------------------------------------------------------

while [ $# -gt 0 ]; do
    case "$1" in
        --pgrust-dir)
            need_value "$1" "$#"
            PGRUST_DIR=$2
            shift 2
            ;;
        --pgrust-dir=*)
            PGRUST_DIR=${1#*=}
            shift
            ;;
        --pgrust-bin)
            need_value "$1" "$#"
            PGRUST_BIN_DIR=$2
            PGRUST_BIN_EXPLICIT=1
            shift 2
            ;;
        --pgrust-bin=*)
            PGRUST_BIN_DIR=${1#*=}
            PGRUST_BIN_EXPLICIT=1
            shift
            ;;
        --share-dir)
            need_value "$1" "$#"
            SHARE_DIR=$2
            SHARE_DIR_EXPLICIT=1
            shift 2
            ;;
        --share-dir=*)
            SHARE_DIR=${1#*=}
            SHARE_DIR_EXPLICIT=1
            shift
            ;;
        --pg-bin)
            need_value "$1" "$#"
            PG_BIN_DIR=$2
            shift 2
            ;;
        --pg-bin=*)
            PG_BIN_DIR=${1#*=}
            shift
            ;;
        --deploy-dir)
            need_value "$1" "$#"
            DEPLOY_DIR=$2
            shift 2
            ;;
        --deploy-dir=*)
            DEPLOY_DIR=${1#*=}
            shift
            ;;
        --backup-env)
            need_value "$1" "$#"
            BACKUP_ENV=$2
            shift 2
            ;;
        --backup-env=*)
            BACKUP_ENV=${1#*=}
            shift
            ;;
        --data-dir)
            need_value "$1" "$#"
            DATA_DIR=$2
            shift 2
            ;;
        --data-dir=*)
            DATA_DIR=${1#*=}
            shift
            ;;
        --online)
            ONLINE=1
            shift
            ;;
        --online-host)
            need_value "$1" "$#"
            ONLINE_HOST=$2
            shift 2
            ;;
        --online-host=*)
            ONLINE_HOST=${1#*=}
            shift
            ;;
        --online-port)
            need_value "$1" "$#"
            ONLINE_PORT=$2
            shift 2
            ;;
        --online-port=*)
            ONLINE_PORT=${1#*=}
            shift
            ;;
        --online-user)
            need_value "$1" "$#"
            ONLINE_USER=$2
            shift 2
            ;;
        --online-user=*)
            ONLINE_USER=${1#*=}
            shift
            ;;
        --online-db)
            need_value "$1" "$#"
            ONLINE_DB=$2
            shift 2
            ;;
        --online-db=*)
            ONLINE_DB=${1#*=}
            shift
            ;;
        --expected-owner)
            need_value "$1" "$#"
            EXPECTED_OWNER=$2
            shift 2
            ;;
        --expected-owner=*)
            EXPECTED_OWNER=${1#*=}
            shift
            ;;
        --expected-version)
            need_value "$1" "$#"
            EXPECTED_PGRUST_VERSION=$2
            shift 2
            ;;
        --expected-version=*)
            EXPECTED_PGRUST_VERSION=${1#*=}
            shift
            ;;
        --expected-pg-major)
            need_value "$1" "$#"
            EXPECTED_PG_MAJOR=$2
            shift 2
            ;;
        --expected-pg-major=*)
            EXPECTED_PG_MAJOR=${1#*=}
            shift
            ;;
        --expected-pg-compat)
            need_value "$1" "$#"
            EXPECTED_PG_COMPAT=$2
            shift 2
            ;;
        --expected-pg-compat=*)
            EXPECTED_PG_COMPAT=${1#*=}
            shift
            ;;
        --json)
            JSON=1
            shift
            ;;
        --strict)
            STRICT=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            usage_error "unknown argument: $1"
            ;;
    esac
done

case "$EXPECTED_PG_MAJOR" in
    ''|*[!0-9]*) usage_error "--expected-pg-major must be numeric" ;;
esac
[ -n "$EXPECTED_PGRUST_VERSION" ] || usage_error "--expected-version must not be empty"
[ -n "$EXPECTED_PG_COMPAT" ] || usage_error "--expected-pg-compat must not be empty"
[ -n "$EXPECTED_OWNER" ] || usage_error "--expected-owner must not be empty"
[ -n "$PGRUST_DIR" ] || usage_error "--pgrust-dir must not be empty"
if [ "$PGRUST_BIN_EXPLICIT" -eq 0 ]; then
    PGRUST_BIN_DIR="$PGRUST_DIR/bin"
fi
if [ "$SHARE_DIR_EXPLICIT" -eq 0 ]; then
    SHARE_DIR="$PGRUST_BIN_DIR/share"
fi
[ -n "$PG_BIN_DIR" ] || usage_error "--pg-bin must not be empty"
[ -n "$DEPLOY_DIR" ] || usage_error "--deploy-dir must not be empty"
if [ "$ONLINE" -eq 1 ]; then
    [ -n "$ONLINE_HOST" ] || usage_error "--online-host must not be empty"
    [ -n "$ONLINE_PORT" ] || usage_error "--online-port must not be empty"
    case "$ONLINE_PORT" in
        ''|*[!0-9]*) usage_error "--online-port must be numeric" ;;
    esac
    [ -n "$ONLINE_USER" ] || usage_error "--online-user must not be empty"
    [ -n "$ONLINE_DB" ] || usage_error "--online-db must not be empty"
fi

# --- Checks -----------------------------------------------------------------

for tool in "${PGRUST_TOOLS[@]}"; do
    check_pgrust_tool "$tool"
done
check_share_dir

for tool in "${PG_REQUIRED_TOOLS[@]}"; do
    check_pg_tool "$tool" required
done
for tool in "${PG_OPTIONAL_TOOLS[@]}"; do
    check_pg_tool "$tool" optional
done

check_pgrust_unit
check_backup_units
check_example_file "deploy.pgrust_env_example" "$DEPLOY_DIR/systemd/pgrust.env.example" "${PGRUST_ENV_EXAMPLE_REQUIRED_LINES[@]}"
check_example_file "deploy.backup_env_example" "$DEPLOY_DIR/backup/pgrust-backup.env.example" "${BACKUP_ENV_EXAMPLE_REQUIRED_LINES[@]}"

if [ -n "$BACKUP_ENV" ]; then
    check_backup_env "$BACKUP_ENV"
else
    record "backup_env" WARN "not provided (use --backup-env FILE to verify installed env and secret-file metadata)"
fi

if [ -n "$DATA_DIR" ]; then
    check_data_dir "$DATA_DIR"
else
    record "data_dir" WARN "not provided (use --data-dir DIR for read-only PGDATA metadata checks)"
fi

if [ "$ONLINE" -eq 1 ]; then
    check_online_baseline
fi

# --- Summary ----------------------------------------------------------------

if [ "$SUMMARY_FAIL" -gt 0 ]; then
    OVERALL="FAIL"
elif [ "$SUMMARY_WARN" -gt 0 ]; then
    OVERALL="WARN"
else
    OVERALL="PASS"
fi
GENERATED_AT=$(date -u +%Y-%m-%dT%H:%M:%SZ)

if [ "$JSON" -eq 1 ]; then
    printf '{\n'
    printf '  "tool": "%s",\n' "$(json_escape "$SCRIPT_NAME")"
    printf '  "generated_at_utc": "%s",\n' "$(json_escape "$GENERATED_AT")"
    printf '  "summary": {"pass": %s, "warn": %s, "fail": %s, "result": "%s"},\n' \
        "$SUMMARY_PASS" "$SUMMARY_WARN" "$SUMMARY_FAIL" "$OVERALL"
    printf '  "metadata": {\n'
    printf '    "pgrust_dir": "%s",\n' "$(json_escape "$PGRUST_DIR")"
    printf '    "pgrust_bin_dir": "%s",\n' "$(json_escape "$PGRUST_BIN_DIR")"
    printf '    "share_dir": "%s",\n' "$(json_escape "$SHARE_DIR")"
    printf '    "pg_bin": "%s",\n' "$(json_escape "$PG_BIN_DIR")"
    printf '    "deploy_dir": "%s",\n' "$(json_escape "$DEPLOY_DIR")"
    printf '    "backup_env": "%s",\n' "$(json_escape "$BACKUP_ENV")"
    printf '    "data_dir": "%s",\n' "$(json_escape "$DATA_DIR")"
    printf '    "expected_pgrust_version": "%s",\n' "$(json_escape "$EXPECTED_PGRUST_VERSION")"
    printf '    "expected_pg_major": "%s",\n' "$(json_escape "$EXPECTED_PG_MAJOR")"
    printf '    "expected_pg_compat": "%s",\n' "$(json_escape "$EXPECTED_PG_COMPAT")"
    printf '    "expected_owner": "%s",\n' "$(json_escape "$EXPECTED_OWNER")"
    if [ "$ONLINE" -eq 1 ]; then
        printf '    "online": true,\n'
    else
        printf '    "online": false,\n'
    fi
    printf '    "online_host": "%s",\n' "$(json_escape "$ONLINE_HOST")"
    printf '    "online_port": "%s",\n' "$(json_escape "$ONLINE_PORT")"
    printf '    "online_user": "%s",\n' "$(json_escape "$ONLINE_USER")"
    printf '    "online_db": "%s",\n' "$(json_escape "$ONLINE_DB")"
    printf '    "postgres_version": "%s"\n' "$(json_escape "$POSTGRES_VERSION_LINE")"
    printf '  },\n'
    printf '  "checks": [\n'
    i=0
    while [ "$i" -lt "$CHECK_COUNT" ]; do
        comma=","
        if [ "$i" -eq $((CHECK_COUNT - 1)) ]; then
            comma=""
        fi
        printf '    {"id": "%s", "status": "%s", "detail": "%s"}%s\n' \
            "$(json_escape "${CHECK_IDS[$i]}")" \
            "$(json_escape "${CHECK_STATUSES[$i]}")" \
            "$(json_escape "${CHECK_DETAILS[$i]}")" \
            "$comma"
        i=$((i + 1))
    done
    printf '  ]\n'
    printf '}\n'
else
    printf '\n=== Single-node preflight summary ===\n'
    printf 'PASS: %s\n' "$SUMMARY_PASS"
    printf 'WARN: %s\n' "$SUMMARY_WARN"
    printf 'FAIL: %s\n' "$SUMMARY_FAIL"
    printf 'RESULT: %s\n' "$OVERALL"
fi

if [ "$SUMMARY_FAIL" -gt 0 ]; then
    exit 1
fi
if [ "$STRICT" -eq 1 ] && [ "$SUMMARY_WARN" -gt 0 ]; then
    exit 1
fi
exit 0
