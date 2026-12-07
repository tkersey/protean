#define _DARWIN_C_SOURCE
#ifndef __APPLE__
#define _GNU_SOURCE
#endif
#include "native_c.h"
#include <errno.h>
#include <limits.h>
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

/* Only tests set refused, to make the platform's full-sync primitive fail. */
int protean_native_sync(int fd, int refused) {
#ifdef __APPLE__
    int flushed = -1;
    if (refused) errno = ENOTSUP;
    else do { flushed = fcntl(fd, F_FULLFSYNC); } while (flushed < 0 && errno == EINTR);
    if (flushed == 0) return 0;
    if (errno != ENOTSUP && errno != EOPNOTSUPP && errno != EINVAL && errno != ENOTTY &&
        errno != ENOSYS && errno != EPERM && errno != EACCES) return -1;
    return fsync(fd) == 0 ? 1 : -2;
#else
    if (!refused) return fsync(fd);
    errno = EIO;
    return -1;
#endif
}

#ifdef __APPLE__
#include <stddef.h>

struct protean_unix_prefix {
    const sqlite3_io_methods *methods;
    sqlite3_vfs *vfs;
    void *inode;
    int fd;
};

struct protean_fallback {
    protean_fallback_sync_fn sync;
    void *device;
    int directory;
    int witness;
};

struct protean_checked_file {
    sqlite3_file base;
    sqlite3_file *inner;
    int fd;
    int sync_entry;
    struct protean_fallback fallback;
};

static sqlite3_vfs protean_checked_vfs;
static sqlite3_vfs *protean_unix_vfs;
static protean_native_full_sync_fn protean_checked_full;
static sqlite3_io_methods protean_checked_methods[4];
static sqlite3_io_methods protean_fallback_methods[4];

static int checked_close(sqlite3_file *file) {
    struct protean_checked_file *self = (struct protean_checked_file *)file;
    return self->inner->pMethods->xClose(self->inner);
}
static int checked_read(sqlite3_file *file, void *out, int amount, sqlite3_int64 offset) {
    struct protean_checked_file *self = (struct protean_checked_file *)file;
    return self->inner->pMethods->xRead(self->inner, out, amount, offset);
}
static int checked_write(sqlite3_file *file, const void *bytes, int amount, sqlite3_int64 offset) {
    struct protean_checked_file *self = (struct protean_checked_file *)file;
    return self->inner->pMethods->xWrite(self->inner, bytes, amount, offset);
}
static int checked_truncate(sqlite3_file *file, sqlite3_int64 size) {
    struct protean_checked_file *self = (struct protean_checked_file *)file;
    return self->inner->pMethods->xTruncate(self->inner, size);
}
static int checked_sync(sqlite3_file *file, int flags) {
    struct protean_checked_file *self = (struct protean_checked_file *)file;
    int rc = self->inner->pMethods->xSync(self->inner, (flags & ~0x0F) | SQLITE_SYNC_NORMAL);
    if (rc != SQLITE_OK) return rc;
    return protean_checked_full(self->fd) == 0 ? SQLITE_OK : SQLITE_IOERR_FSYNC;
}
static int fallback_sync(sqlite3_file *file, int flags) {
    (void)flags;
    struct protean_checked_file *self = (struct protean_checked_file *)file;
    if (self->sync_entry) {
        if (fsync(self->fallback.directory) != 0) return SQLITE_IOERR_DIR_FSYNC;
        self->sync_entry = 0;
    }
    int rc = self->fallback.sync(self->fd, self->fallback.witness, self->fallback.device);
    return rc == 0 ? SQLITE_OK : SQLITE_IOERR_FSYNC;
}
static int checked_size(sqlite3_file *file, sqlite3_int64 *size) {
    struct protean_checked_file *self = (struct protean_checked_file *)file;
    return self->inner->pMethods->xFileSize(self->inner, size);
}
static int checked_lock(sqlite3_file *file, int level) {
    struct protean_checked_file *self = (struct protean_checked_file *)file;
    return self->inner->pMethods->xLock(self->inner, level);
}
static int checked_unlock(sqlite3_file *file, int level) {
    struct protean_checked_file *self = (struct protean_checked_file *)file;
    return self->inner->pMethods->xUnlock(self->inner, level);
}
static int checked_reserved(sqlite3_file *file, int *out) {
    struct protean_checked_file *self = (struct protean_checked_file *)file;
    return self->inner->pMethods->xCheckReservedLock(self->inner, out);
}
static int checked_control(sqlite3_file *file, int op, void *arg) {
    struct protean_checked_file *self = (struct protean_checked_file *)file;
    return self->inner->pMethods->xFileControl(self->inner, op, arg);
}
static int checked_sector(sqlite3_file *file) {
    struct protean_checked_file *self = (struct protean_checked_file *)file;
    return self->inner->pMethods->xSectorSize(self->inner);
}
static int checked_device(sqlite3_file *file) {
    struct protean_checked_file *self = (struct protean_checked_file *)file;
    return self->inner->pMethods->xDeviceCharacteristics(self->inner);
}
static int checked_shm_map(sqlite3_file *file, int page, int size, int extend, void volatile **out) {
    struct protean_checked_file *self = (struct protean_checked_file *)file;
    return self->inner->pMethods->xShmMap(self->inner, page, size, extend, out);
}
static int checked_shm_lock(sqlite3_file *file, int offset, int count, int flags) {
    struct protean_checked_file *self = (struct protean_checked_file *)file;
    return self->inner->pMethods->xShmLock(self->inner, offset, count, flags);
}
static void checked_shm_barrier(sqlite3_file *file) {
    struct protean_checked_file *self = (struct protean_checked_file *)file;
    self->inner->pMethods->xShmBarrier(self->inner);
}
static int checked_shm_unmap(sqlite3_file *file, int remove) {
    struct protean_checked_file *self = (struct protean_checked_file *)file;
    return self->inner->pMethods->xShmUnmap(self->inner, remove);
}
static int checked_fetch(sqlite3_file *file, sqlite3_int64 offset, int amount, void **out) {
    struct protean_checked_file *self = (struct protean_checked_file *)file;
    return self->inner->pMethods->xFetch(self->inner, offset, amount, out);
}
static int checked_unfetch(sqlite3_file *file, sqlite3_int64 offset, void *page) {
    struct protean_checked_file *self = (struct protean_checked_file *)file;
    return self->inner->pMethods->xUnfetch(self->inner, offset, page);
}

static int checked_same_file(int fd, const char *name) {
    struct stat held, named;
    if (fstat(fd, &held) != 0) return 0;
    if (name == NULL) return 1;
    if (stat(name, &named) != 0) return 0;
    return held.st_dev == named.st_dev && held.st_ino == named.st_ino;
}

static int checked_open(sqlite3_vfs *vfs, sqlite3_filename name, sqlite3_file *file, int flags,
                        int *out_flags) {
    (void)vfs;
    struct protean_checked_file *self = (struct protean_checked_file *)file;
    self->base.pMethods = NULL;
    self->inner = (sqlite3_file *)(self + 1);
    int rc = protean_unix_vfs->xOpen(protean_unix_vfs, name, self->inner, flags, out_flags);
    if (rc != SQLITE_OK) return rc;
    const struct protean_unix_prefix *prefix = (const struct protean_unix_prefix *)self->inner;
    int version = self->inner->pMethods->iVersion;
    if (version < 1 || version > 3 || prefix->methods != self->inner->pMethods ||
        !checked_same_file(prefix->fd, name)) {
        self->inner->pMethods->xClose(self->inner);
        return SQLITE_CANTOPEN;
    }
    self->fd = prefix->fd;
    self->base.pMethods = &protean_checked_methods[version];
    if (flags & (SQLITE_OPEN_MAIN_JOURNAL | SQLITE_OPEN_WAL)) {
        sqlite3_file *database = sqlite3_database_file_object(name);
        int db_version = database && database->pMethods ? database->pMethods->iVersion : 0;
        if (db_version >= 1 && db_version <= 3 &&
            database->pMethods == &protean_fallback_methods[db_version]) {
            self->fallback = ((struct protean_checked_file *)database)->fallback;
            self->sync_entry = (flags & SQLITE_OPEN_CREATE) != 0;
            self->base.pMethods = &protean_fallback_methods[version];
        }
    }
    return SQLITE_OK;
}

static int checked_delete(sqlite3_vfs *vfs, const char *name, int sync) {
    (void)vfs;
    return protean_unix_vfs->xDelete(protean_unix_vfs, name, sync);
}
static int checked_access(sqlite3_vfs *vfs, const char *name, int flags, int *out) {
    (void)vfs;
    return protean_unix_vfs->xAccess(protean_unix_vfs, name, flags, out);
}
static int checked_full_path(sqlite3_vfs *vfs, const char *name, int size, char *out) {
    (void)vfs;
    return protean_unix_vfs->xFullPathname(protean_unix_vfs, name, size, out);
}
static int checked_random(sqlite3_vfs *vfs, int size, char *out) {
    (void)vfs;
    return protean_unix_vfs->xRandomness(protean_unix_vfs, size, out);
}
static int checked_sleep(sqlite3_vfs *vfs, int micros) {
    (void)vfs;
    return protean_unix_vfs->xSleep(protean_unix_vfs, micros);
}
static int checked_time(sqlite3_vfs *vfs, sqlite3_int64 *out) {
    (void)vfs;
    return protean_unix_vfs->xCurrentTimeInt64(protean_unix_vfs, out);
}
static int checked_last_error(sqlite3_vfs *vfs, int size, char *out) {
    (void)vfs;
    return protean_unix_vfs->xGetLastError(protean_unix_vfs, size, out);
}
static void *checked_dl_open(sqlite3_vfs *vfs, const char *name) {
    (void)vfs;
    return protean_unix_vfs->xDlOpen(protean_unix_vfs, name);
}
static void checked_dl_error(sqlite3_vfs *vfs, int size, char *out) {
    (void)vfs;
    protean_unix_vfs->xDlError(protean_unix_vfs, size, out);
}
static void (*checked_dl_sym(sqlite3_vfs *vfs, void *handle, const char *symbol))(void) {
    (void)vfs;
    return protean_unix_vfs->xDlSym(protean_unix_vfs, handle, symbol);
}
static void checked_dl_close(sqlite3_vfs *vfs, void *handle) {
    (void)vfs;
    protean_unix_vfs->xDlClose(protean_unix_vfs, handle);
}
static int checked_current(sqlite3_vfs *vfs, double *out) {
    (void)vfs;
    return protean_unix_vfs->xCurrentTime(protean_unix_vfs, out);
}

int protean_checked_vfs_register(protean_native_full_sync_fn full_sync) {
    if (sqlite3_vfs_find(PROTEAN_CHECKED_VFS) != NULL) return SQLITE_OK;
    protean_unix_vfs = sqlite3_vfs_find("unix");
    if (protean_unix_vfs == NULL || protean_unix_vfs->iVersion < 2) return SQLITE_ERROR;

    protean_checked_full = full_sync;
    for (int version = 1; version <= 3; ++version) {
        sqlite3_io_methods *methods = &protean_checked_methods[version];
        *methods = (sqlite3_io_methods){
            .iVersion = version,
            .xClose = checked_close, .xRead = checked_read, .xWrite = checked_write,
            .xTruncate = checked_truncate, .xSync = checked_sync, .xFileSize = checked_size,
            .xLock = checked_lock, .xUnlock = checked_unlock,
            .xCheckReservedLock = checked_reserved, .xFileControl = checked_control,
            .xSectorSize = checked_sector, .xDeviceCharacteristics = checked_device,
        };
        if (version >= 2) {
            methods->xShmMap = checked_shm_map;
            methods->xShmLock = checked_shm_lock;
            methods->xShmBarrier = checked_shm_barrier;
            methods->xShmUnmap = checked_shm_unmap;
        }
        if (version >= 3) {
            methods->xFetch = checked_fetch;
            methods->xUnfetch = checked_unfetch;
        }
        protean_fallback_methods[version] = *methods;
        protean_fallback_methods[version].xSync = fallback_sync;
    }
    protean_checked_vfs = (sqlite3_vfs){
        .iVersion = 2,
        .szOsFile = (int)sizeof(struct protean_checked_file) + protean_unix_vfs->szOsFile,
        .mxPathname = protean_unix_vfs->mxPathname,
        .zName = PROTEAN_CHECKED_VFS,
        .xOpen = checked_open, .xDelete = checked_delete, .xAccess = checked_access,
        .xFullPathname = checked_full_path, .xRandomness = checked_random,
        .xDlOpen = checked_dl_open, .xDlError = checked_dl_error, .xDlSym = checked_dl_sym,
        .xDlClose = checked_dl_close, .xSleep = checked_sleep, .xCurrentTime = checked_current,
        .xCurrentTimeInt64 = checked_time, .xGetLastError = checked_last_error,
    };
    return sqlite3_vfs_register(&protean_checked_vfs, 0);
}

int protean_checked_vfs_fallback(sqlite3 *db, int directory, int witness,
                                 protean_fallback_sync_fn sync, void *device) {
    sqlite3_file *file = NULL;
    int rc = sqlite3_file_control(db, "main", SQLITE_FCNTL_FILE_POINTER, &file);
    if (rc != SQLITE_OK) return rc;
    if (!file || !file->pMethods) return SQLITE_ERROR;
    int version = file->pMethods->iVersion;
    if (version < 1 || version > 3 || file->pMethods != &protean_checked_methods[version])
        return SQLITE_ERROR;
    struct protean_checked_file *self = (struct protean_checked_file *)file;
    self->fallback = (struct protean_fallback){ sync, device, directory, witness };
    self->sync_entry = 0;
    file->pMethods = &protean_fallback_methods[version];
    return SQLITE_OK;
}

int protean_native_full_sync(int fd) {
    int flushed;
    do { flushed = fcntl(fd, F_FULLFSYNC); } while (flushed < 0 && errno == EINTR);
    return flushed == 0 ? 0 : -1;
}
#endif

#include <errno.h>
#include <sys/time.h>
#include <sys/resource.h>
#include <pthread.h>
#include <sys/wait.h>
#ifdef __APPLE__
#include <mach-o/dyld.h>
#endif

__attribute__((weak, noinline)) int protean_replay_worker(void) { return 126; }

struct protean_replay_image { char *path; dev_t device; ino_t inode; };
static pthread_mutex_t protean_replay_binding = PTHREAD_MUTEX_INITIALIZER;
static struct protean_replay_image protean_replay_bound = { NULL, 0, 0 };

int protean_replay_bind(const char *path) {
    struct stat image;
    char *copy = strdup(path);
    if (copy == NULL || stat(copy, &image) != 0) {
        free(copy);
        return -1;
    }
    pthread_mutex_lock(&protean_replay_binding);
    free(protean_replay_bound.path);
    protean_replay_bound = (struct protean_replay_image){ copy, image.st_dev, image.st_ino };
    pthread_mutex_unlock(&protean_replay_binding);
    return 0;
}

int protean_replay_bind_running(void) {
#ifdef __APPLE__
    uint32_t size = 0;
    if (_NSGetExecutablePath(NULL, &size) != -1 || size == 0) return -1;
    char *named = malloc(size);
    if (named == NULL) return -1;
    if (_NSGetExecutablePath(named, &size) != 0) {
        free(named);
        return -1;
    }
    char *resolved = realpath(named, NULL);
    free(named);
    if (resolved == NULL) return -1;
    int bound = protean_replay_bind(resolved);
    free(resolved);
    return bound;
#else
    return protean_replay_bind("/proc/self/exe");
#endif
}

static int protean_replay_image_copy(struct protean_replay_image *image) {
    pthread_mutex_lock(&protean_replay_binding);
    *image = protean_replay_bound;
    image->path = image->path == NULL ? NULL : strdup(image->path);
    pthread_mutex_unlock(&protean_replay_binding);
    return image->path == NULL ? -1 : 0;
}

__attribute__((constructor)) static void protean_replay_entry(void) {
    const char *mode = getenv("PROTEAN_CERTIFICATION_WORKER");
    if (mode == NULL || strcmp(mode, "replay-v1") != 0) {
        (void)protean_replay_bind_running();
        return;
    }
    struct rlimit limit;
    struct itimerval cpu;
    if (getrlimit(RLIMIT_CPU, &limit) != 0 ||
        limit.rlim_cur == RLIM_INFINITY || limit.rlim_cur != limit.rlim_max ||
        getitimer(ITIMER_PROF, &cpu) != 0 ||
        (cpu.it_value.tv_sec == 0 && cpu.it_value.tv_usec == 0)) _exit(126);
    _exit(protean_replay_worker());
}

#ifdef __APPLE__
static pthread_mutex_t protean_spawn_lock = PTHREAD_MUTEX_INITIALIZER;
#endif

void protean_native_spawn_begin(void) {
#ifdef __APPLE__
    pthread_mutex_lock(&protean_spawn_lock);
#endif
}

void protean_native_spawn_end(void) {
#ifdef __APPLE__
    pthread_mutex_unlock(&protean_spawn_lock);
#endif
}

int protean_native_pipe(int *fds) {
#ifdef __APPLE__
    protean_native_spawn_begin();
    int status = pipe(fds);
    if (status == 0 && (fcntl(fds[0], F_SETFD, FD_CLOEXEC) == -1 ||
                        fcntl(fds[1], F_SETFD, FD_CLOEXEC) == -1)) {
        close(fds[0]);
        close(fds[1]);
        status = -1;
    }
    protean_native_spawn_end();
    return status;
#else
    return pipe2(fds, O_CLOEXEC);
#endif
}

FILE *protean_native_spool(void) {
    const char *directory = getenv("TMPDIR");
    if (directory == NULL || directory[0] == 0) directory = "/tmp";
    char path[PATH_MAX];
    int length = snprintf(path, sizeof(path), "%s/protean-spool-XXXXXX", directory);
    if (length < 0 || (size_t)length >= sizeof(path)) return NULL;
    int fd = mkostemp(path, O_CLOEXEC);
    if (fd == -1) return NULL;
    unlink(path);
    FILE *stream = fdopen(fd, "w+");
    if (stream == NULL) close(fd);
    return stream;
}

static int protean_replay_default_handlers(const struct sigaction *action) {
    for (int number = 1; number < NSIG; number++) {
        struct sigaction current;
        if (number == SIGKILL || number == SIGSTOP || sigaction(number, NULL, &current) != 0)
            continue;
        if (!(current.sa_flags & SA_SIGINFO) &&
            (current.sa_handler == SIG_DFL || current.sa_handler == SIG_IGN)) continue;
        if (sigaction(number, action, NULL) != 0) return -1;
    }
    return 0;
}

int protean_replay_launch(uint64_t cpu_us, uint64_t watchdog, struct protean_replay_child *child) {
    if (cpu_us == 0) return -1;
    uint64_t seconds = 1 + (cpu_us - 1) / 1000000;
    struct rlimit inherited;
    if (getrlimit(RLIMIT_CPU, &inherited) != 0) return -1;
    child->restricted = seconds > inherited.rlim_cur;
    if (child->restricted) {
        seconds = inherited.rlim_cur;
        cpu_us = seconds * 1000000;
    }
    struct protean_replay_image image;
    if (protean_replay_image_copy(&image) != 0) return -1;
    int fds[2], status = -1;
    protean_native_spawn_begin();
#ifdef __APPLE__
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, fds) == -1) goto done;
    if (fcntl(fds[0], F_SETFD, FD_CLOEXEC) == -1 ||
        fcntl(fds[1], F_SETFD, FD_CLOEXEC) == -1) goto fail;
    int yes = 1;
    if (setsockopt(fds[0], SOL_SOCKET, SO_NOSIGPIPE, &yes, sizeof(yes)) ||
        setsockopt(fds[1], SOL_SOCKET, SO_NOSIGPIPE, &yes, sizeof(yes))) goto fail;
#else
    if (socketpair(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0, fds) == -1) goto done;
#endif
    sigset_t blocked, previous;
    sigfillset(&blocked);
    if (pthread_sigmask(SIG_SETMASK, &blocked, &previous) != 0) goto fail;
#ifdef __APPLE__
    pid_t pid = vfork();
#else
    pid_t pid = _Fork();
#endif
    if (pid != 0) pthread_sigmask(SIG_SETMASK, &previous, NULL);
    if (pid == -1) goto fail;
    if (pid == 0) {
        struct sigaction action = { .sa_handler = SIG_DFL };
        sigset_t mask = previous;
        struct rlimit limit = { .rlim_cur = seconds, .rlim_max = seconds };
        char *args[] = { image.path, NULL };
        char *env[] = { "PROTEAN_CERTIFICATION_WORKER=replay-v1", NULL };
        if (setrlimit(RLIMIT_CPU, &limit) != 0) _exit(126);
        close(fds[0]);
        sigemptyset(&action.sa_mask);
        if (protean_replay_default_handlers(&action) != 0) _exit(126);
        sigdelset(&mask, SIGXCPU);
        sigdelset(&mask, SIGPROF);
        sigdelset(&mask, SIGALRM);
        if (sigaction(SIGXCPU, &action, NULL) || sigaction(SIGPROF, &action, NULL) ||
            sigaction(SIGALRM, &action, NULL) ||
            sigprocmask(SIG_SETMASK, &mask, NULL)) _exit(126);
        struct itimerval cpu = { .it_value = {
            .tv_sec = (time_t)(cpu_us / 1000000),
            .tv_usec = (suseconds_t)(cpu_us % 1000000),
        } };
        struct itimerval wall = { .it_value = { .tv_sec = (time_t)watchdog, .tv_usec = 0 } };
        if (seconds == 0 || watchdog < seconds || setitimer(ITIMER_REAL, &wall, NULL) != 0 ||
            setitimer(ITIMER_PROF, &cpu, NULL) != 0) _exit(126);
        if (dup2(fds[1], STDIN_FILENO) == -1 ||
            fcntl(STDIN_FILENO, F_SETFD, 0) == -1) _exit(126);
        if (fds[1] != STDIN_FILENO) close(fds[1]);
        int discard = open("/dev/null", O_WRONLY);
        if (discard == -1 || (discard != STDOUT_FILENO && dup2(discard, STDOUT_FILENO) == -1))
            _exit(126);
        if (discard != STDOUT_FILENO) close(discard);
        struct stat current;
        if (stat(image.path, &current) != 0 ||
            current.st_dev != image.device || current.st_ino != image.inode)
            _exit(PROTEAN_REPLAY_FOREIGN_EXIT);
        execve(image.path, args, env);
        _exit(126);
    }
    close(fds[1]);
    child->channel = fds[0];
    child->pid = pid;
    status = 0;
    goto done;
fail:
    close(fds[0]);
    close(fds[1]);
done:
    protean_native_spawn_end();
    free(image.path);
    return status;
}

ssize_t protean_replay_send(int fd, const void *bytes, size_t size) {
#ifdef MSG_NOSIGNAL
    return send(fd, bytes, size, MSG_NOSIGNAL);
#else
    return send(fd, bytes, size, 0);
#endif
}

int protean_replay_wait(int pid, uint64_t *nanoseconds) {
    struct rusage usage;
    int status;
    while (wait4(pid, &status, 0, &usage) < 0) if (errno != EINTR) return -1;
    uint64_t seconds = (uint64_t)usage.ru_utime.tv_sec + (uint64_t)usage.ru_stime.tv_sec;
    uint64_t micros = (uint64_t)usage.ru_utime.tv_usec + (uint64_t)usage.ru_stime.tv_usec;
    *nanoseconds = seconds * 1000000000 + micros * 1000;
    if (WIFEXITED(status) && WEXITSTATUS(status) == 0) return 0;
    if (WIFEXITED(status) && WEXITSTATUS(status) == PROTEAN_REPLAY_FOREIGN_EXIT)
        return PROTEAN_REPLAY_FOREIGN;
    if (WIFSIGNALED(status) && (WTERMSIG(status) == SIGPROF ||
        WTERMSIG(status) == SIGXCPU || WTERMSIG(status) == SIGKILL))
        return 1;
    if (WIFSIGNALED(status) && WTERMSIG(status) == SIGALRM) return 3;
    return 2;
}
