#define _DARWIN_C_SOURCE
#include "native_c.h"
#include <errno.h>
#include <string.h>

int protean_native_fd_path(int fd, char *out, size_t capacity) {
#ifdef __APPLE__
    if (capacity < 1024 || fcntl(fd, F_GETPATH, out) != 0) return -1;
    return (int)strlen(out);
#else
    char path[64];
    if (snprintf(path, sizeof(path), "/proc/self/fd/%d", fd) < 0) return -1;
    ssize_t length = readlink(path, out, capacity);
    if (length < 0 || (size_t)length >= capacity) return -1;
    return (int)length;
#endif
}

int protean_native_fstat(int fd, struct protean_native_stat *out) {
    struct stat value;
    if (fstat(fd, &value) != 0) return -1;
    out->st_dev = (uint64_t)value.st_dev;
    out->st_ino = (uint64_t)value.st_ino;
    out->st_uid = (uint64_t)value.st_uid;
    out->st_nlink = (uint64_t)value.st_nlink;
    out->st_mode = (uint32_t)value.st_mode;
    out->st_size = (int64_t)value.st_size;
    return 0;
}

/* Stdio and signal ownership are process-wide; no worker calls these helpers. */
static struct sigaction prior_pipe, prior_interrupt, prior_terminate;
static int signals_active;

int protean_native_signals_begin(protean_native_signal_handler handler) {
    if (signals_active) return -1;
    struct sigaction action = {0};
    sigemptyset(&action.sa_mask);
    action.sa_flags = SA_RESTART;
    action.sa_handler = SIG_IGN;
    if (sigaction(SIGPIPE, &action, &prior_pipe) != 0) return -1;
    action.sa_handler = handler;
    if (sigaction(SIGINT, &action, &prior_interrupt) != 0) {
        sigaction(SIGPIPE, &prior_pipe, 0);
        return -1;
    }
    if (sigaction(SIGTERM, &action, &prior_terminate) != 0) {
        sigaction(SIGINT, &prior_interrupt, 0);
        sigaction(SIGPIPE, &prior_pipe, 0);
        return -1;
    }
    signals_active = 1;
    return 0;
}

void protean_native_signals_end(void) {
    if (!signals_active) return;
    sigaction(SIGTERM, &prior_terminate, 0);
    sigaction(SIGINT, &prior_interrupt, 0);
    sigaction(SIGPIPE, &prior_pipe, 0);
    signals_active = 0;
}

int protean_native_sync(int fd) {
#ifdef __APPLE__
    int flushed;
    do { flushed = fcntl(fd, F_FULLFSYNC); } while (flushed < 0 && errno == EINTR);
    if (flushed == 0) return 0;
    if (errno != ENOTSUP && errno != EOPNOTSUPP && errno != EINVAL && errno != ENOTTY &&
        errno != ENOSYS && errno != EPERM && errno != EACCES) return -1;
    return fsync(fd) == 0 ? 1 : -2;
#else
    return fsync(fd);
#endif
}
