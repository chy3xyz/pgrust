/*
 * fsync_fault_shim.c - one-shot LD_PRELOAD fsync/fdatasync error injector.
 *
 * This is a fault-injection test helper for scripts/ops/fault_injection_drill.sh.
 * It does not model lost page cache contents, reordered writes, torn sectors,
 * or a power cut. It makes exactly one matching fsync(2)/fdatasync(2) call
 * return -1 with errno=EIO, without invoking the real sync syscall, to exercise
 * PostgreSQL/pgrust error-return and PANIC durability handling.
 *
 * Environment:
 *   FAULT_DRILL_FSYNC_TRIGGER     path to a one-shot trigger file (required to arm)
 *   FAULT_DRILL_FSYNC_PATH_MATCH  only inject when the descriptor path contains
 *                                 this substring (set to "pg_wal/" by the harness;
 *                                 empty/unset matches any path)
 *   FAULT_DRILL_FSYNC_LOG         path for an append-only injection record
 *
 * The trigger file is consumed atomically with unlink(2) by the first matching
 * call, so a single injection fires deterministically and later syncs (crash
 * recovery/restart) run normally.
 */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/syscall.h>
#include <sys/types.h>
#include <unistd.h>

typedef int (*fsync_fn)(int);

static fsync_fn real_fsync_ptr;
static fsync_fn real_fdatasync_ptr;

static int write_fault_record(int fd, const char *op, const char *target)
{
    const char *log_path = getenv("FAULT_DRILL_FSYNC_LOG");
    char msg[PATH_MAX + 160];
    int len, log_fd;
    long tid;

    if (log_path == NULL || log_path[0] == '\0') {
        return 0;
    }
    tid = syscall(SYS_gettid);
    len = snprintf(msg, sizeof(msg),
                   "injected %s EIO fd=%d path=%s pid=%ld tid=%ld\n",
                   op, fd, target, (long)getpid(), tid);
    if (len <= 0) {
        return 0;
    }
    if ((size_t)len >= sizeof(msg)) {
        len = (int)sizeof(msg) - 1;
    }
    log_fd = (int)syscall(SYS_openat, AT_FDCWD, log_path,
                          O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (log_fd < 0) {
        return 0;
    }
    (void)syscall(SYS_write, log_fd, msg, (size_t)len);
    (void)syscall(SYS_close, log_fd);
    return 1;
}

static int maybe_inject(int fd, const char *op)
{
    const char *trigger = getenv("FAULT_DRILL_FSYNC_TRIGGER");
    const char *match = getenv("FAULT_DRILL_FSYNC_PATH_MATCH");
    char fd_path[64];
    char target[PATH_MAX];
    long n;

    if (trigger == NULL || trigger[0] == '\0') {
        return 0;
    }
    if (syscall(SYS_faccessat, AT_FDCWD, trigger, F_OK, 0) != 0) {
        return 0;
    }
    n = snprintf(fd_path, sizeof(fd_path), "/proc/self/fd/%d", fd);
    if (n <= 0 || (size_t)n >= sizeof(fd_path)) {
        return 0;
    }
    n = syscall(SYS_readlinkat, AT_FDCWD, fd_path, target, sizeof(target) - 1);
    if (n <= 0 || (size_t)n >= sizeof(target) - 1) {
        return 0;
    }
    target[n] = '\0';
    if (match != NULL && match[0] != '\0' && strstr(target, match) == NULL) {
        return 0;
    }
    /* Only the process/thread that successfully removes the trigger injects. */
    if (syscall(SYS_unlinkat, AT_FDCWD, trigger, 0) != 0) {
        return 0;
    }
    (void)write_fault_record(fd, op, target);
    errno = EIO;
    return 1;
}

static fsync_fn resolve_sync(const char *name, fsync_fn *cache)
{
    fsync_fn fn = __atomic_load_n(cache, __ATOMIC_ACQUIRE);

    if (fn != NULL) {
        return fn;
    }
    fn = (fsync_fn)dlsym(RTLD_NEXT, name);
    if (fn == NULL) {
        return NULL;
    }
    __atomic_store_n(cache, fn, __ATOMIC_RELEASE);
    return fn;
}

int fsync(int fd)
{
    fsync_fn fn;

    if (maybe_inject(fd, "fsync")) {
        return -1;
    }
    fn = resolve_sync("fsync", &real_fsync_ptr);
    if (fn == NULL) {
        errno = ENOSYS;
        return -1;
    }
    return fn(fd);
}

int fdatasync(int fd)
{
    fsync_fn fn;

    if (maybe_inject(fd, "fdatasync")) {
        return -1;
    }
    fn = resolve_sync("fdatasync", &real_fdatasync_ptr);
    if (fn == NULL) {
        errno = ENOSYS;
        return -1;
    }
    return fn(fd);
}
