#define _DARWIN_C_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/uio.h>
#include <unistd.h>

#define INTERPOSE(wrapper, symbol) \
    __attribute__((used, section("__DATA,__interpose"))) \
    static const struct { const void *new_function; const void *old_function; } \
    pair_##symbol = { (const void *)wrapper, (const void *)symbol }

static const char *const names[] = {
    "..", ".", "owner.lock", "creating.40", "identity.40", "state.sqlite",
    "state.sqlite-journal", "state.sqlite-wal", "seal", "seal.next", "identity"
};
static int trace_fd = -1;
static int fail_file = -1, failed = 0, armed = 0, refuse = 0;
static int order_target = -1, wrote_seal, wrote_ready, degraded_probe, removed_marker;
static char root[PATH_MAX], parent[PATH_MAX];
static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;

__attribute__((constructor)) static void start(void) {
    const char *trace = getenv("PROTEAN_POWER_TRACE"), *path = getenv("PROTEAN_POWER_PATH");
    if (!trace || !path) return;
    const char *phase = getenv("PROTEAN_CRASH_PHASE");
    const char *ordering = getenv("PROTEAN_POWER_ORDERING");
    if (ordering && !strcmp(ordering, "entry")) order_target = 1;
    if (ordering && !strcmp(ordering, "ready")) order_target = 2;
    if (ordering && !strcmp(ordering, "wal")) order_target = 7;
    if (phase && !strcmp(phase, "storage-warm-seal")) fail_file = 8;
    if (phase && !strcmp(phase, "storage-warm-ready")) fail_file = 2;
    if (phase && !strcmp(phase, "storage-warm-identity")) fail_file = 4;
    if (phase && !strcmp(phase, "storage-warm-checkpoint")) fail_file = 5;
    if (phase && !strcmp(phase, "storage-warm-truncate")) fail_file = 7;
    if (phase && !strcmp(phase, "storage-warm-refused")) fail_file = 7, refuse = 1;
    if (path[0] != '/' || strlcpy(root, path, sizeof root) >= sizeof root) _exit(180);
    strlcpy(parent, root, sizeof parent);
    *strrchr(parent, '/') = 0;
    trace_fd = open(trace, O_CREAT | O_WRONLY | O_TRUNC, 0600);
    if (trace_fd < 0) _exit(181);
}

static int index_path(const char *path) {
    if (!strcmp(path, parent)) return 0;
    if (!strcmp(path, root)) return 1;
    size_t len = strlen(root);
    if (strncmp(path, root, len) || path[len] != '/') return -1;
    for (size_t i = 2; i < sizeof names / sizeof names[0]; ++i)
        if (!strcmp(path + len + 1, names[i])) return (int)i;
    return -1;
}

static int index_fd(int fd) {
    char path[PATH_MAX];
    return trace_fd >= 0 && fcntl(fd, F_GETPATH, path) == 0 ? index_path(path) : -1;
}

static int index_at(int dir, const char *name) {
    if (trace_fd < 0) return -1;
    if (name[0] == '/') return index_path(name);
    char base[PATH_MAX], path[PATH_MAX];
    if (dir == AT_FDCWD) {
        if (!getcwd(base, sizeof base)) return -1;
    } else if (fcntl(dir, F_GETPATH, base) < 0) return -1;
    if (snprintf(path, sizeof path, "%s/%s", base, name) >= (int)sizeof path) return -1;
    return index_path(path);
}

static void append(const void *bytes, size_t size) {
    const char *p = bytes;
    while (size) {
        ssize_t n = write(trace_fd, p, size);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) _exit(182);
        p += n;
        size -= (size_t)n;
    }
}

static void event(char op, int file, int64_t offset, const void *bytes, size_t size) {
    if (trace_fd < 0 || file < 0) return;
    if (size > UINT32_MAX) _exit(183);
    int saved = errno;
    struct __attribute__((packed)) { uint8_t op, file; int64_t offset; uint32_t length; }
        header = { (uint8_t)op, (uint8_t)file, offset, (uint32_t)size };
    pthread_mutex_lock(&lock);
    append(&header, sizeof header);
    append(bytes, size);
    pthread_mutex_unlock(&lock);
    errno = saved;
}

static ssize_t trace_pwrite(int fd, const void *bytes, size_t size, off_t offset) {
    ssize_t n = pwrite(fd, bytes, size, offset);
    if (n > 0) {
        int file = index_fd(fd);
        event('w', file, offset, bytes, (size_t)n);
        if (file == 8 && n == 112 && !memcmp(bytes, "AGNHD002", 8)) wrote_seal = 1;
        if (file == 2 && n == 8 && !memcmp(bytes, "AGNREADY", 8)) wrote_ready = 1;
        if (fail_file == 2 && file == 2 && n == 8 && !memcmp(bytes, "AGNREADY", 8))
            armed = 1;
        if (file == fail_file && (file == 4 || file == 5)) armed = 1;
    }
    return n;
}
INTERPOSE(trace_pwrite, pwrite);

static void record_write(int fd, const void *bytes, size_t size) {
    if (fd == STDOUT_FILENO) {
        event('o', 0, 0, bytes, size);
        return;
    }
    int file = index_fd(fd);
    if (file >= 0) event('w', file, lseek(fd, 0, SEEK_CUR) - (off_t)size, bytes, size);
}
static ssize_t trace_write(int fd, const void *bytes, size_t size) {
    ssize_t n = write(fd, bytes, size);
    if (n > 0) record_write(fd, bytes, (size_t)n);
    return n;
}
INTERPOSE(trace_write, write);

static ssize_t trace_writev(int fd, const struct iovec *iov, int count) {
    ssize_t n = writev(fd, iov, count);
    if (fd == STDOUT_FILENO && n > 0) {
        size_t left = (size_t)n;
        for (int i = 0; i < count && left; ++i) {
            size_t part = left < iov[i].iov_len ? left : iov[i].iov_len;
            event('o', 0, 0, iov[i].iov_base, part);
            left -= part;
        }
    }
    return n;
}
INTERPOSE(trace_writev, writev);

static int trace_truncate(int fd, off_t size) {
    int rc = ftruncate(fd, size);
    if (!rc) {
        int file = index_fd(fd);
        event('t', file, size, NULL, 0);
        if (file == 7 && fail_file == file && size == 0) armed = 1;
    }
    return rc;
}
INTERPOSE(trace_truncate, ftruncate);

static int fail_sync(int file) {
    return fail_file >= 0 && file == fail_file && !failed &&
           (file == 8 || refuse ? getenv("PROTEAN_POWER_ARM") != NULL : armed);
}

static int writeback_error(int file) {
    failed = 1;
    event('e', file, 0, NULL, 0);
    errno = EIO;
    return -1;
}

static int trace_sync(int fd) {
    int file = index_fd(fd);
    event('s', file, 0, NULL, 0);
    if (!refuse && fail_sync(file)) return writeback_error(file);
    int rc = fsync(fd);
    if (!rc) event('S', file, 0, NULL, 0);
    return rc;
}
INTERPOSE(trace_sync, fsync);

__attribute__((used)) int protean_trace_full(int fd) {
    int file = index_fd(fd);
    event('f', file, 0, NULL, 0);
    int probe = order_target == 7 && !degraded_probe && file == 2 && !wrote_ready;
    int ordered = order_target == file && ((file == 1 && wrote_seal && !wrote_ready) ||
                  (file == 2 && wrote_ready && !removed_marker) || (file == 7 && removed_marker));
    if (probe || ordered) {
        if (probe) degraded_probe = 1;
        event('R', file, 0, NULL, 0);
        errno = ENOTSUP;
        return -1;
    }
    if (fail_sync(file)) {
        if (refuse) {
            failed = 1;
            errno = ENOTSUP;
            return -1;
        }
        if (file == 8 || file == 4 || file == 7) return writeback_error(file);
        errno = ENOTSUP;
        return -1;
    }
    int rc = fcntl(fd, F_FULLFSYNC);
    if (!rc) event('F', file, 0, NULL, 0);
    return rc;
}
extern int protean_trace_fcntl(int fd, int command, ...);
__asm__(".text\n.p2align 2\n_protean_trace_fcntl:\n"
        "cmp w1, #51\nb.ne 1f\nb _protean_trace_full\n1: b _fcntl\n");
INTERPOSE(protean_trace_fcntl, fcntl);

static int trace_open(const char *name, int flags, ...) {
    if (!(flags & O_CREAT)) return open(name, flags);
    va_list ap;
    va_start(ap, flags);
    int mode = va_arg(ap, int);
    va_end(ap);
    struct stat st;
    int absent = lstat(name, &st) < 0 && errno == ENOENT;
    int fd = open(name, flags, mode);
    if (fd >= 0 && absent) event('c', index_fd(fd), 0, NULL, 0);
    return fd;
}
INTERPOSE(trace_open, open);

static int trace_openat(int dir, const char *name, int flags, ...) {
    if (!(flags & O_CREAT)) return openat(dir, name, flags);
    va_list ap;
    va_start(ap, flags);
    int mode = va_arg(ap, int);
    va_end(ap);
    struct stat st;
    int absent = fstatat(dir, name, &st, AT_SYMLINK_NOFOLLOW) < 0 && errno == ENOENT;
    int fd = openat(dir, name, flags, mode);
    if (fd >= 0 && absent) event('c', index_fd(fd), 0, NULL, 0);
    return fd;
}
INTERPOSE(trace_openat, openat);

static int trace_unlink(const char *name) {
    int file = index_at(AT_FDCWD, name);
    int rc = unlink(name);
    if (!rc) event('u', file, 0, NULL, 0);
    return rc;
}
INTERPOSE(trace_unlink, unlink);

static int trace_unlinkat(int dir, const char *name, int flags) {
    int file = index_at(dir, name);
    int rc = unlinkat(dir, name, flags);
    if (!rc && file == 3) removed_marker = 1;
    if (!rc) event('u', file, 0, NULL, 0);
    return rc;
}
INTERPOSE(trace_unlinkat, unlinkat);

static int trace_renameat(int from, const char *old, int to, const char *name) {
    int file = index_at(from, old), target = index_at(to, name);
    int rc = renameat(from, old, to, name);
    if (!rc && target >= 0) event('r', file, target, NULL, 0);
    return rc;
}
INTERPOSE(trace_renameat, renameat);

static int trace_mkdirat(int dir, const char *name, mode_t mode) {
    int file = index_at(dir, name);
    int rc = mkdirat(dir, name, mode);
    if (!rc) event('c', file, 0, NULL, 0);
    return rc;
}
INTERPOSE(trace_mkdirat, mkdirat);
