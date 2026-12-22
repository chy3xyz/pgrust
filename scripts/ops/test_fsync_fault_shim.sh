#!/usr/bin/env bash
# shellcheck disable=SC2329
# test_fsync_fault_shim.sh - offline self-test for fsync_fault_shim.c.
#
# Compiles the LD_PRELOAD fsync/fdatasync fault-injection shim in a disposable
# temp directory and exercises it with a tiny C caller:
#   - armed trigger on a matching path returns -1/EIO for fdatasync and logs it
#   - the one-shot trigger is consumed once; the next fdatasync succeeds
#   - non-matching path does not consume the trigger or fail
#   - fsync interception also returns EIO and consumes its own trigger
# Requires a C compiler (cc or gcc). Prints PASS/SKIP; exit 0 on PASS/SKIP,
# 1 on failure.
set -euo pipefail
umask 077

here=$(cd "$(dirname "$0")" && pwd -P)
shim_src="$here/fsync_fault_shim.c"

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
    printf 'SKIP: no C compiler available to build fsync shim\n'
    exit 0
fi
if [ ! -r /proc/self/fd ] || [ ! -L /proc/self/fd/0 ]; then
    printf 'SKIP: /proc/self/fd is unavailable; shim path matching unsupported\n'
    exit 0
fi

tmp=$(mktemp -d "${TMPDIR:-/tmp}/fsync-shim-test.XXXXXX")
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
log="$tmp/inject.log"
trigger="$tmp/trigger"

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
    const char *path;
    const char *op;
    int fd, rc, saved;

    if (argc != 3) {
        fprintf(stderr, "usage: caller OP PATH\n");
        return 2;
    }
    op = argv[1];
    path = argv[2];
    fd = open(path, O_RDWR | O_CREAT, 0600);
    if (fd < 0) {
        perror("open");
        return 2;
    }
    if (write(fd, "x", 1) != 1) {
        perror("write");
        close(fd);
        return 2;
    }
    errno = 0;
    if (strcmp(op, "fdatasync") == 0) {
        rc = fdatasync(fd);
    } else {
        rc = fsync(fd);
    }
    saved = errno;
    close(fd);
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

data_file="$tmp/wal-data"
other_file="$tmp/other-data"
: >"$data_file"
: >"$other_file"

export LD_PRELOAD="$shim"
export FAULT_DRILL_FSYNC_TRIGGER="$trigger"
export FAULT_DRILL_FSYNC_LOG="$log"

# 1. Non-matching path must not fail or consume the armed trigger.
export FAULT_DRILL_FSYNC_PATH_MATCH="/pg_wal/"
: >"$trigger"
out=$("$caller" fdatasync "$other_file") || {
    printf 'FAIL: non-matching path failed: %s\n' "$out" >&2
    exit 1
}
[ "$out" = "OK" ] || { printf 'FAIL: non-matching path output: %s\n' "$out" >&2; exit 1; }
[ -f "$trigger" ] || { printf 'FAIL: non-matching path consumed trigger\n' >&2; exit 1; }
[ ! -s "$log" ] || { printf 'FAIL: non-matching path wrote injection log\n' >&2; exit 1; }

# Create a path containing the match substring (simulates .../pg_wal/segment).
mkdir -p "$tmp/pg_wal"
match_file="$tmp/pg_wal/segment"

# 2. Armed trigger on matching path: fdatasync returns EIO, consumes trigger.
set +e
out=$("$caller" fdatasync "$match_file" 2>"$tmp/err1")
rc=$?
set -e
[ "$rc" -eq 1 ] || { printf 'FAIL: fdatasync injection rc=%s out=%s\n' "$rc" "$out" >&2; exit 1; }
[ "$out" = "ERR:5" ] || { printf 'FAIL: fdatasync injection output: %s (expected ERR:5 EIO)\n' "$out" >&2; exit 1; }
[ ! -e "$trigger" ] || { printf 'FAIL: trigger not consumed by fdatasync\n' >&2; exit 1; }
grep -q 'injected fdatasync EIO' "$log" || { printf 'FAIL: injection log missing fdatasync record:\n' >&2; cat "$log" >&2; exit 1; }

# 3. Trigger consumed: next fdatasync goes through and succeeds.
out=$("$caller" fdatasync "$match_file")
[ "$out" = "OK" ] || { printf 'FAIL: post-trigger fdatasync failed: %s\n' "$out" >&2; exit 1; }

# 4. fsync injection also works and is one-shot.
: >"$trigger"
set +e
out=$("$caller" fsync "$match_file")
rc=$?
set -e
[ "$rc" -eq 1 ] || { printf 'FAIL: fsync injection rc=%s out=%s\n' "$rc" "$out" >&2; exit 1; }
[ "$out" = "ERR:5" ] || { printf 'FAIL: fsync injection output: %s (expected ERR:5 EIO)\n' "$out" >&2; exit 1; }
[ ! -e "$trigger" ] || { printf 'FAIL: trigger not consumed by fsync\n' >&2; exit 1; }
grep -q 'injected fsync EIO' "$log" || { printf 'FAIL: injection log missing fsync record:\n' >&2; cat "$log" >&2; exit 1; }

out=$("$caller" fsync "$match_file")
[ "$out" = "OK" ] || { printf 'FAIL: post-trigger fsync failed: %s\n' "$out" >&2; exit 1; }

printf 'PASS: fsync_fault_shim one-shot EIO injection (fdatasync/fsync, path filter, trigger consume)\n'
