/*
 * walgen_fault_shim.c - deterministic one-shot LD_PRELOAD fault injector for
 * pgrust WALGEN publish file operations.
 *
 * This helper is for scripts/replication/walgen_fault_repair_drill.sh (and
 * its offline self-test scripts/ops/test_walgen_fault_shim.sh). It intercepts
 * selected libc file operations on WALGEN.tmp / WALGEN / table directories and
 * makes exactly one matching call fail with a configured errno (default EIO;
 * ENOSPC and EACCES are also exercised) without invoking the real operation.
 *
 * Environment:
 *   WALGEN_FAULT_TRIGGER     path to a one-shot trigger file (required before
 *                            any injection is armed)
 *   WALGEN_FAULT_OP          one of:
 *                              fsync_tmp     fsync/fdatasync of .../WALGEN.tmp
 *                              fsync_target  fsync/fdatasync of .../WALGEN
 *                              fsync_dir     fsync/fdatasync of a directory
 *                                            (fstat S_ISDIR)
 *                              rename        rename(.../WALGEN.tmp, .../WALGEN)
 *                              open_tmp      open/openat(.../WALGEN.tmp)
 *                              open_target   open/openat(.../WALGEN)
 *                              write_tmp     write(2) to .../WALGEN.tmp; write
 *                                            half the buffer (when >1 byte)
 *                                            via the real syscall first, then
 *                                            return -1 errno to model a torn/
 *                                            partial tmp write cleanup path
 *   WALGEN_FAULT_ERRNO       EIO (default), ENOSPC, EACCES, or a positive
 *                            numeric errno
 *   WALGEN_FAULT_PATH_MATCH  optional path substring; when set the operation's
 *                            target path (source path for rename) must contain
 *                            it
 *   WALGEN_FAULT_DIR_MATCH   for fsync_dir, optional directory path substring
 *   WALGEN_FAULT_LOG         optional append-only injection log path
 *
 * The trigger is consumed atomically with unlinkat(2) by the first matching
 * call, so a single injection fires once and later syncs/renames/retries in
 * the same or restarted server pass through. This models error returns only:
 * it does not simulate lost page cache, torn writes, reordering, ENOSPC space
 * exhaustion, or a power cut.
 */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/types.h>
#include <unistd.h>

typedef int (*fsync_fn)(int);
typedef int (*open_fn)(const char *, int, ...);
typedef int (*openat_fn)(int, const char *, int, ...);
typedef int (*rename_fn)(const char *, const char *);
typedef int (*renameat_fn)(int, const char *, int, const char *);
typedef int (*renameat2_fn)(int, const char *, int, const char *, unsigned int);
typedef ssize_t (*write_fn)(int, const void *, size_t);

static fsync_fn real_fsync_ptr;
static fsync_fn real_fdatasync_ptr;
static open_fn real_open_ptr;
static open_fn real_open64_ptr;
static openat_fn real_openat_ptr;
static openat_fn real_openat64_ptr;
static rename_fn real_rename_ptr;
static renameat_fn real_renameat_ptr;
static renameat2_fn real_renameat2_ptr;
static write_fn real_write_ptr;

static int configured_errno(void)
{
    const char *v = getenv("WALGEN_FAULT_ERRNO");
    char *end = NULL;
    long n;

    if (v == NULL || v[0] == '\0') {
        return EIO;
    }
    if (strcmp(v, "EIO") == 0) {
        return EIO;
    }
    if (strcmp(v, "ENOSPC") == 0) {
        return ENOSPC;
    }
    if (strcmp(v, "EACCES") == 0) {
        return EACCES;
    }
    if (strcmp(v, "EPERM") == 0) {
        return EPERM;
    }
    if (strcmp(v, "EROFS") == 0) {
        return EROFS;
    }
    if (strcmp(v, "EDQUOT") == 0) {
        return EDQUOT;
    }
    errno = 0;
    n = strtol(v, &end, 10);
    if (errno == 0 && end != v && *end == '\0' && n > 0 && n < 4096) {
        return (int)n;
    }
    return EIO;
}

static int trigger_armed(void)
{
    const char *trigger = getenv("WALGEN_FAULT_TRIGGER");

    if (trigger == NULL || trigger[0] == '\0') {
        return 0;
    }
    return syscall(SYS_faccessat, AT_FDCWD, trigger, F_OK, 0) == 0;
}

static void write_fault_record(const char *op, const char *target, int err)
{
    const char *log_path = getenv("WALGEN_FAULT_LOG");
    char msg[PATH_MAX + 192];
    int len, log_fd;
    long tid;

    if (log_path == NULL || log_path[0] == '\0') {
        return;
    }
    tid = syscall(SYS_gettid);
    len = snprintf(msg, sizeof(msg),
                   "injected %s errno=%d path=%s pid=%ld tid=%ld\n",
                   op, err, target, (long)getpid(), tid);
    if (len <= 0) {
        return;
    }
    if ((size_t)len >= sizeof(msg)) {
        len = (int)sizeof(msg) - 1;
    }
    log_fd = (int)syscall(SYS_openat, AT_FDCWD, log_path,
                          O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (log_fd < 0) {
        return;
    }
    (void)syscall(SYS_write, log_fd, msg, (size_t)len);
    (void)syscall(SYS_close, log_fd);
}

/* Consume the trigger and inject only when `op` names the configured operation. */
static int inject_once(const char *op, const char *target)
{
    const char *configured = getenv("WALGEN_FAULT_OP");
    const char *trigger = getenv("WALGEN_FAULT_TRIGGER");
    const char *match;
    int err;

    if (configured == NULL || strcmp(configured, op) != 0) {
        return 0;
    }
    if (!trigger_armed()) {
        return 0;
    }
    match = getenv("WALGEN_FAULT_PATH_MATCH");
    if (match != NULL && match[0] != '\0' && strstr(target, match) == NULL) {
        return 0;
    }
    /* Only the process/thread that successfully removes the trigger injects. */
    if (syscall(SYS_unlinkat, AT_FDCWD, trigger, 0) != 0) {
        return 0;
    }
    err = configured_errno();
    write_fault_record(op, target, err);
    errno = err;
    return 1;
}

static int basename_is(const char *path, const char *name)
{
    size_t pl = strlen(path);
    size_t nl = strlen(name);

    if (pl == nl) {
        return memcmp(path, name, nl) == 0;
    }
    if (pl > nl && path[pl - nl - 1] == '/' &&
        memcmp(path + pl - nl, name, nl) == 0) {
        return 1;
    }
    return 0;
}

static int fd_path(int fd, char *out, size_t out_size)
{
    char proc_path[64];
    ssize_t n;

    if (out_size == 0) {
        return 0;
    }
    snprintf(proc_path, sizeof(proc_path), "/proc/self/fd/%d", fd);
    n = syscall(SYS_readlinkat, AT_FDCWD, proc_path, out, out_size - 1);
    if (n <= 0 || (size_t)n >= out_size - 1) {
        return 0;
    }
    out[n] = '\0';
    return 1;
}

static int maybe_fsync_fd(int fd)
{
    const char *configured = getenv("WALGEN_FAULT_OP");
    const char *dir_match;
    char target[PATH_MAX];
    struct stat st;

    if (configured == NULL) {
        return 0;
    }
    if (strcmp(configured, "fsync_tmp") != 0 &&
        strcmp(configured, "fsync_target") != 0 &&
        strcmp(configured, "fsync_dir") != 0) {
        return 0;
    }
    if (!trigger_armed() || !fd_path(fd, target, sizeof(target))) {
        return 0;
    }
    if (strcmp(configured, "fsync_tmp") == 0) {
        if (!basename_is(target, "WALGEN.tmp")) {
            return 0;
        }
        return inject_once("fsync_tmp", target);
    }
    if (strcmp(configured, "fsync_target") == 0) {
        if (!basename_is(target, "WALGEN")) {
            return 0;
        }
        return inject_once("fsync_target", target);
    }
    if (fstat(fd, &st) != 0 || !S_ISDIR(st.st_mode)) {
        return 0;
    }
    dir_match = getenv("WALGEN_FAULT_DIR_MATCH");
    if (dir_match != NULL && dir_match[0] != '\0' &&
        strstr(target, dir_match) == NULL) {
        return 0;
    }
    return inject_once("fsync_dir", target);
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

    if (maybe_fsync_fd(fd)) {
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

    if (maybe_fsync_fd(fd)) {
        return -1;
    }
    fn = resolve_sync("fdatasync", &real_fdatasync_ptr);
    if (fn == NULL) {
        errno = ENOSYS;
        return -1;
    }
    return fn(fd);
}

static int maybe_open_path(const char *path)
{
    const char *configured = getenv("WALGEN_FAULT_OP");

    if (configured == NULL || path == NULL) {
        return 0;
    }
    if (strcmp(configured, "open_tmp") == 0) {
        if (!basename_is(path, "WALGEN.tmp")) {
            return 0;
        }
        return inject_once("open_tmp", path);
    }
    if (strcmp(configured, "open_target") == 0) {
        if (!basename_is(path, "WALGEN")) {
            return 0;
        }
        return inject_once("open_target", path);
    }
    return 0;
}

static int maybe_write_fd(int fd, const void *buf, size_t count)
{
    const char *configured = getenv("WALGEN_FAULT_OP");
    char target[PATH_MAX];
    size_t partial;

    if (configured == NULL || strcmp(configured, "write_tmp") != 0) {
        return 0;
    }
    if (!trigger_armed() || !fd_path(fd, target, sizeof(target))) {
        return 0;
    }
    if (!basename_is(target, "WALGEN.tmp")) {
        return 0;
    }
    if (!inject_once("write_tmp", target)) {
        return 0;
    }
    partial = count > 1 ? count / 2 : 0;
    if (partial > 0 && buf != NULL) {
        /* Bypass libc so the partial torn write is not re-intercepted. */
        (void)syscall(SYS_write, fd, buf, partial);
    }
    return 1;
}

static int maybe_rename_paths(const char *from, const char *to)
{
    const char *configured = getenv("WALGEN_FAULT_OP");

    if (configured == NULL || from == NULL || to == NULL) {
        return 0;
    }
    if (strcmp(configured, "rename") != 0) {
        return 0;
    }
    if (!basename_is(from, "WALGEN.tmp") || !basename_is(to, "WALGEN")) {
        return 0;
    }
    return inject_once("rename", from);
}

static open_fn resolve_open(const char *name, open_fn *cache)
{
    open_fn fn = __atomic_load_n(cache, __ATOMIC_ACQUIRE);

    if (fn != NULL) {
        return fn;
    }
    fn = (open_fn)dlsym(RTLD_NEXT, name);
    if (fn == NULL) {
        return NULL;
    }
    __atomic_store_n(cache, fn, __ATOMIC_RELEASE);
    return fn;
}

static openat_fn resolve_openat(const char *name, openat_fn *cache)
{
    openat_fn fn = __atomic_load_n(cache, __ATOMIC_ACQUIRE);

    if (fn != NULL) {
        return fn;
    }
    fn = (openat_fn)dlsym(RTLD_NEXT, name);
    if (fn == NULL) {
        return NULL;
    }
    __atomic_store_n(cache, fn, __ATOMIC_RELEASE);
    return fn;
}

int open(const char *pathname, int flags, ...)
{
    mode_t mode = 0;
    open_fn fn;

    if (flags & (O_CREAT | O_TMPFILE)) {
        va_list ap;
        va_start(ap, flags);
        mode = (mode_t)va_arg(ap, int);
        va_end(ap);
    }
    if (maybe_open_path(pathname)) {
        return -1;
    }
    fn = resolve_open("open", &real_open_ptr);
    if (fn == NULL) {
        errno = ENOSYS;
        return -1;
    }
    return fn(pathname, flags, mode);
}

int open64(const char *pathname, int flags, ...)
{
    mode_t mode = 0;
    open_fn fn;

    if (flags & (O_CREAT | O_TMPFILE)) {
        va_list ap;
        va_start(ap, flags);
        mode = (mode_t)va_arg(ap, int);
        va_end(ap);
    }
    if (maybe_open_path(pathname)) {
        return -1;
    }
    fn = resolve_open("open64", &real_open64_ptr);
    if (fn == NULL) {
        errno = ENOSYS;
        return -1;
    }
    return fn(pathname, flags, mode);
}

int openat(int dirfd, const char *pathname, int flags, ...)
{
    mode_t mode = 0;
    openat_fn fn;

    if (flags & (O_CREAT | O_TMPFILE)) {
        va_list ap;
        va_start(ap, flags);
        mode = (mode_t)va_arg(ap, int);
        va_end(ap);
    }
    if (maybe_open_path(pathname)) {
        return -1;
    }
    fn = resolve_openat("openat", &real_openat_ptr);
    if (fn == NULL) {
        errno = ENOSYS;
        return -1;
    }
    return fn(dirfd, pathname, flags, mode);
}

int openat64(int dirfd, const char *pathname, int flags, ...)
{
    mode_t mode = 0;
    openat_fn fn;

    if (flags & (O_CREAT | O_TMPFILE)) {
        va_list ap;
        va_start(ap, flags);
        mode = (mode_t)va_arg(ap, int);
        va_end(ap);
    }
    if (maybe_open_path(pathname)) {
        return -1;
    }
    fn = resolve_openat("openat64", &real_openat64_ptr);
    if (fn == NULL) {
        errno = ENOSYS;
        return -1;
    }
    return fn(dirfd, pathname, flags, mode);
}

static rename_fn resolve_rename(const char *name, rename_fn *cache)
{
    rename_fn fn = __atomic_load_n(cache, __ATOMIC_ACQUIRE);

    if (fn != NULL) {
        return fn;
    }
    fn = (rename_fn)dlsym(RTLD_NEXT, name);
    if (fn == NULL) {
        return NULL;
    }
    __atomic_store_n(cache, fn, __ATOMIC_RELEASE);
    return fn;
}

static renameat_fn resolve_renameat(const char *name, renameat_fn *cache)
{
    renameat_fn fn = __atomic_load_n(cache, __ATOMIC_ACQUIRE);

    if (fn != NULL) {
        return fn;
    }
    fn = (renameat_fn)dlsym(RTLD_NEXT, name);
    if (fn == NULL) {
        return NULL;
    }
    __atomic_store_n(cache, fn, __ATOMIC_RELEASE);
    return fn;
}

ssize_t write(int fd, const void *buf, size_t count)
{
    write_fn fn;

    if (maybe_write_fd(fd, buf, count)) {
        return -1;
    }
    fn = (write_fn)__atomic_load_n(&real_write_ptr, __ATOMIC_ACQUIRE);
    if (fn == NULL) {
        fn = (write_fn)dlsym(RTLD_NEXT, "write");
        if (fn == NULL) {
            errno = ENOSYS;
            return -1;
        }
        __atomic_store_n(&real_write_ptr, fn, __ATOMIC_RELEASE);
    }
    return fn(fd, buf, count);
}

int rename(const char *oldpath, const char *newpath)
{
    rename_fn fn;

    if (maybe_rename_paths(oldpath, newpath)) {
        return -1;
    }
    fn = resolve_rename("rename", &real_rename_ptr);
    if (fn == NULL) {
        errno = ENOSYS;
        return -1;
    }
    return fn(oldpath, newpath);
}

int renameat(int olddirfd, const char *oldpath, int newdirfd, const char *newpath)
{
    renameat_fn fn;

    if (maybe_rename_paths(oldpath, newpath)) {
        return -1;
    }
    fn = resolve_renameat("renameat", &real_renameat_ptr);
    if (fn == NULL) {
        errno = ENOSYS;
        return -1;
    }
    return fn(olddirfd, oldpath, newdirfd, newpath);
}

int renameat2(int olddirfd, const char *oldpath, int newdirfd,
              const char *newpath, unsigned int flags)
{
    renameat2_fn fn = __atomic_load_n(&real_renameat2_ptr, __ATOMIC_ACQUIRE);

    if (maybe_rename_paths(oldpath, newpath)) {
        return -1;
    }
    if (fn == NULL) {
        fn = (renameat2_fn)dlsym(RTLD_NEXT, "renameat2");
        if (fn == NULL) {
            errno = ENOSYS;
            return -1;
        }
        __atomic_store_n(&real_renameat2_ptr, fn, __ATOMIC_RELEASE);
    }
    return fn(olddirfd, oldpath, newdirfd, newpath, flags);
}
