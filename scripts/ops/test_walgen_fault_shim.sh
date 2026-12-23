#!/usr/bin/env bash
# shellcheck disable=SC2329
# test_walgen_fault_shim.sh - offline self-test for walgen_fault_shim.c.
#
# Compiles the LD_PRELOAD WALGEN publish fault-injection shim in a disposable
# temp directory and exercises one-shot fsync/fdatasync/open/rename/write/directory
# fsync injection with EIO/ENOSPC/EACCES, path matching, trigger consumption
# and pass-through after the trigger is consumed. Requires a C compiler.
# Prints PASS/SKIP; exit 0 on PASS/SKIP, 1 on failure.
set -euo pipefail
umask 077

here=$(cd "$(dirname "$0")" && pwd -P)
shim_src="$here/walgen_fault_shim.c"

if [ ! -f "$shim_src" ]; then
    printf 'FAIL: shim source missing: %s\n' "$shim_src" >&2
    exit 1
fi

cc_bin=""
for candidate in "${CC:-}" cc gcc clang; do
    if [ -n "$candidate" ] && command -v "$candidate" >/dev/null 2>&1; then
        cc_bin=$candidate
        break
    fi
done
if [ -z "$cc_bin" ]; then
    printf 'SKIP: no C compiler available to build walgen fault shim\n'
    exit 0
fi
if [ ! -r /proc/self/fd ] || [ ! -L /proc/self/fd/0 ]; then
    printf 'SKIP: /proc/self/fd is unavailable; shim path matching unsupported\n'
    exit 0
fi

tmp=$(mktemp -d "${TMPDIR:-/tmp}/walgen-fault-shim-test.XXXXXX")
cleanup() {
    local status=$?
    trap - EXIT INT TERM
    rm -rf -- "$tmp"
    exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

shim="$tmp/shim.so"
caller_c="$tmp/caller.c"
caller="$tmp/caller"
trigger="$tmp/trigger"
log="$tmp/inject.log"

if ! "$cc_bin" -shared -fPIC -O2 -Wall -Wextra -o "$shim" "$shim_src" -ldl >"$tmp/build.log" 2>&1; then
    printf 'FAIL: shim build failed:\n' >&2
    cat "$tmp/build.log" >&2
    exit 1
fi

cat >"$caller_c" <<'EOF'
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

int main(int argc, char **argv)
{
    const char *op;
    int fd, rc, saved;
    ssize_t n;

    if (argc < 3) {
        fprintf(stderr, "usage: caller OP PATH [TO]\n");
        return 2;
    }
    op = argv[1];
    errno = 0;
    if (strcmp(op, "fsync") == 0 || strcmp(op, "fdatasync") == 0) {
        fd = open(argv[2], O_RDWR | O_CREAT, 0600);
        if (fd < 0) {
            printf("SETUP_ERR:%d\n", errno);
            return 2;
        }
        rc = strcmp(op, "fsync") == 0 ? fsync(fd) : fdatasync(fd);
        saved = errno;
        close(fd);
    } else if (strcmp(op, "open") == 0) {
        fd = open(argv[2], O_RDWR | O_CREAT | O_TRUNC, 0600);
        saved = errno;
        if (fd >= 0) {
            n = write(fd, "x", 1);
            (void)n;
            close(fd);
            rc = 0;
        } else {
            rc = -1;
        }
    } else if (strcmp(op, "write") == 0) {
        fd = open(argv[2], O_WRONLY | O_CREAT | O_TRUNC, 0600);
        if (fd < 0) {
            printf("SETUP_ERR:%d\n", errno);
            return 2;
        }
        n = write(fd, "abcdef", 6);
        saved = errno;
        close(fd);
        rc = n == 6 ? 0 : -1;
    } else if (strcmp(op, "rename") == 0) {
        if (argc < 4) {
            return 2;
        }
        rc = rename(argv[2], argv[3]);
        saved = errno;
    } else if (strcmp(op, "fsyncdir") == 0) {
        fd = open(argv[2], O_RDONLY);
        if (fd < 0) {
            printf("SETUP_ERR:%d\n", errno);
            return 2;
        }
        rc = fsync(fd);
        saved = errno;
        close(fd);
    } else {
        return 2;
    }
    if (rc == 0) {
        printf("OK\n");
        return 0;
    }
    printf("ERR:%d\n", saved);
    return 1;
}
EOF

if ! "$cc_bin" -O2 -Wall -Wextra -o "$caller" "$caller_c" >"$tmp/caller-build.log" 2>&1; then
    printf 'FAIL: caller build failed:\n' >&2
    cat "$tmp/caller-build.log" >&2
    exit 1
fi

export LD_PRELOAD="$shim"
export WALGEN_FAULT_TRIGGER="$trigger"
export WALGEN_FAULT_LOG="$log"

table="$tmp/base/5/pgrc_16393"
mkdir -p "$table" "$tmp/other"
: > "$table/WALGEN.tmp"
printf 'old' > "$table/WALGEN"
printf 'other' > "$tmp/other/data"

reset_env() {
    unset WALGEN_FAULT_OP WALGEN_FAULT_ERRNO WALGEN_FAULT_PATH_MATCH WALGEN_FAULT_DIR_MATCH
    : > "$trigger"
    : > "$log"
}

expect_err() {
    local expected=$1 rc out
    shift
    set +e
    out=$("$caller" "$@" 2>"$tmp/caller.err")
    rc=$?
    set -e
    if [ "$rc" -ne 1 ]; then
        printf 'FAIL: %s rc=%s (expected 1) out=%s err=%s\n' "$*" "$rc" "$out" "$(cat "$tmp/caller.err")" >&2
        exit 1
    fi
    if [ "$out" != "ERR:$expected" ]; then
        printf 'FAIL: %s out=%s (expected ERR:%s)\n' "$*" "$out" "$expected" >&2
        exit 1
    fi
}

expect_ok() {
    local out
    out=$("$caller" "$@" 2>"$tmp/caller.err")
    if [ "$out" != "OK" ]; then
        printf 'FAIL: %s out=%s (expected OK) err=%s\n' "$*" "$out" "$(cat "$tmp/caller.err")" >&2
        exit 1
    fi
}

# 1. fsync WALGEN.tmp with EIO: nonmatching WALGEN does not consume trigger.
reset_env
export WALGEN_FAULT_OP=fsync_tmp WALGEN_FAULT_ERRNO=EIO
expect_ok fsync "$table/WALGEN"
[ -f "$trigger" ] || { printf 'FAIL: nonmatching fsync consumed trigger\n' >&2; exit 1; }
[ ! -s "$log" ] || { printf 'FAIL: nonmatching fsync logged injection\n' >&2; exit 1; }
expect_err 5 fsync "$table/WALGEN.tmp"
[ ! -e "$trigger" ] || { printf 'FAIL: fsync_tmp did not consume trigger\n' >&2; exit 1; }
grep -q 'injected fsync_tmp errno=5 path=.*/WALGEN.tmp' "$log" || {
    printf 'FAIL: fsync_tmp log missing:\n' >&2; cat "$log" >&2; exit 1;
}
# Trigger consumed: next fsync passes through.
expect_ok fdatasync "$table/WALGEN.tmp"

# 2. fdatasync WALGEN.tmp with ENOSPC and path filter.
reset_env
export WALGEN_FAULT_OP=fsync_tmp WALGEN_FAULT_ERRNO=ENOSPC WALGEN_FAULT_PATH_MATCH="$table"
expect_ok fsync "$tmp/other/data"
[ -f "$trigger" ] || { printf 'FAIL: path-filter mismatch consumed trigger\n' >&2; exit 1; }
expect_err 28 fdatasync "$table/WALGEN.tmp"
expect_ok fsync "$table/WALGEN.tmp"

# 3. fsync WALGEN target EIO.
reset_env
export WALGEN_FAULT_OP=fsync_target WALGEN_FAULT_ERRNO=EIO
expect_ok fsync "$table/WALGEN.tmp"
expect_err 5 fsync "$table/WALGEN"
expect_ok fsync "$table/WALGEN"

# 4. rename WALGEN.tmp -> WALGEN with EACCES: source stays, target unchanged.
reset_env
export WALGEN_FAULT_OP=rename WALGEN_FAULT_ERRNO=EACCES
printf 'new' > "$table/WALGEN.tmp"
expect_ok rename "$tmp/other/data" "$tmp/other/data2"
mv "$tmp/other/data2" "$tmp/other/data"
[ -f "$trigger" ] || { printf 'FAIL: unrelated rename consumed trigger\n' >&2; exit 1; }
expect_err 13 rename "$table/WALGEN.tmp" "$table/WALGEN"
[ -f "$table/WALGEN.tmp" ] || { printf 'FAIL: failed rename removed source\n' >&2; exit 1; }
[ "$(cat "$table/WALGEN")" = "old" ] || { printf 'FAIL: failed rename changed target\n' >&2; exit 1; }
expect_ok rename "$table/WALGEN.tmp" "$table/WALGEN"
[ "$(cat "$table/WALGEN")" = "new" ] || { printf 'FAIL: post-trigger rename did not happen\n' >&2; exit 1; }
printf 'old' > "$table/WALGEN"

# 5. open WALGEN.tmp with ENOSPC does not create the file.
reset_env
export WALGEN_FAULT_OP=open_tmp WALGEN_FAULT_ERRNO=ENOSPC
rm -f "$table/WALGEN.tmp"
expect_ok open "$tmp/other/newfile"
rm -f "$tmp/other/newfile"
[ -f "$trigger" ] || { printf 'FAIL: unrelated open consumed trigger\n' >&2; exit 1; }
expect_err 28 open "$table/WALGEN.tmp"
[ ! -e "$table/WALGEN.tmp" ] || { printf 'FAIL: failed open created WALGEN.tmp\n' >&2; exit 1; }
expect_ok open "$table/WALGEN.tmp"
[ -f "$table/WALGEN.tmp" ] || { printf 'FAIL: post-trigger open did not create file\n' >&2; exit 1; }

# 6. directory fsync EIO with DIR_MATCH path filter.
reset_env
export WALGEN_FAULT_OP=fsync_dir WALGEN_FAULT_ERRNO=EIO WALGEN_FAULT_DIR_MATCH="$table"
expect_ok fsyncdir "$tmp/other"
[ -f "$trigger" ] || { printf 'FAIL: nonmatching dir fsync consumed trigger\n' >&2; exit 1; }
expect_err 5 fsyncdir "$table"
[ ! -e "$trigger" ] || { printf 'FAIL: dir fsync did not consume trigger\n' >&2; exit 1; }
grep -q 'injected fsync_dir errno=5 path=.*pgrc_16393' "$log" || {
    printf 'FAIL: fsync_dir log missing:\n' >&2; cat "$log" >&2; exit 1;
}
expect_ok fsyncdir "$table"

# 7. write WALGEN.tmp partial + EIO: partial bytes land then error; retry writes full.
reset_env
export WALGEN_FAULT_OP=write_tmp WALGEN_FAULT_ERRNO=EIO
expect_ok write "$tmp/other/data"
[ "$(cat "$tmp/other/data")" = "abcdef" ] || { printf 'FAIL: unrelated write altered content\n' >&2; exit 1; }
[ -f "$trigger" ] || { printf 'FAIL: unrelated write consumed trigger\n' >&2; exit 1; }
printf 'old' > "$table/WALGEN"
expect_err 5 write "$table/WALGEN.tmp"
[ "$(cat "$table/WALGEN.tmp")" = "abc" ] || { printf 'FAIL: write_tmp did not leave partial tmp bytes\n' >&2; exit 1; }
[ "$(cat "$table/WALGEN")" = "old" ] || { printf 'FAIL: failed write changed target WALGEN\n' >&2; exit 1; }
grep -q 'injected write_tmp errno=5 path=.*/WALGEN.tmp' "$log" || {
    printf 'FAIL: write_tmp log missing:\n' >&2; cat "$log" >&2; exit 1;
}
expect_ok write "$table/WALGEN.tmp"
[ "$(cat "$table/WALGEN.tmp")" = "abcdef" ] || { printf 'FAIL: post-trigger write did not complete\n' >&2; exit 1; }
rm -f "$table/WALGEN.tmp"

printf 'PASS: walgen_fault_shim one-shot WALGEN fsync/rename/open/dir-fsync/write injection (EIO/ENOSPC/EACCES, filters, trigger consume)\n'
