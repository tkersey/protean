#define _DARWIN_C_SOURCE
#ifndef __APPLE__
#define _GNU_SOURCE
#endif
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

#include <errno.h>
#include <sys/time.h>
#include <sys/resource.h>
#include <pthread.h>
#include <sys/wait.h>
#ifdef __APPLE__
#include <mach-o/dyld.h>
#endif

__attribute__((weak, noinline)) int protean_replay_worker(void) { return 126; }

__attribute__((constructor)) static void protean_replay_entry(void) {
    const char *mode = getenv("PROTEAN_CERTIFICATION_WORKER");
    if (mode == NULL || strcmp(mode, "replay-v1") != 0) return;
    struct rlimit limit;
    if (getrlimit(RLIMIT_CPU, &limit) != 0 ||
        limit.rlim_cur == RLIM_INFINITY || limit.rlim_cur != limit.rlim_max) _exit(126);
    _exit(protean_replay_worker());
}

int protean_replay_launch(uint64_t seconds, uint64_t watchdog, struct protean_replay_child *child) {
    struct rlimit inherited;
    if (getrlimit(RLIMIT_CPU, &inherited) != 0) return -1;
    child->restricted = seconds > inherited.rlim_cur;
    if (child->restricted) seconds = inherited.rlim_cur;
    const char *path = "/proc/self/exe";
#ifdef __APPLE__
    uint32_t size = 0;
    if (_NSGetExecutablePath(NULL, &size) != -1 || size == 0) return -1;
    char *allocated = malloc(size);
    if (!allocated) return -1;
    if (_NSGetExecutablePath(allocated, &size) != 0) { free(allocated); return -1; }
    path = allocated;
#endif
    int fds[2], status = -1;
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, fds) == -1) goto done;
    if (fcntl(fds[0], F_SETFD, FD_CLOEXEC) == -1 ||
        fcntl(fds[1], F_SETFD, FD_CLOEXEC) == -1) goto fail;
#ifdef __APPLE__
    int yes = 1;
    if (setsockopt(fds[0], SOL_SOCKET, SO_NOSIGPIPE, &yes, sizeof(yes)) ||
        setsockopt(fds[1], SOL_SOCKET, SO_NOSIGPIPE, &yes, sizeof(yes))) goto fail;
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
        sigset_t mask;
        struct rlimit limit = { .rlim_cur = seconds, .rlim_max = seconds };
        char *args[] = { (char *)path, NULL };
        char *env[] = { "PROTEAN_CERTIFICATION_WORKER=replay-v1", NULL };
        if (setrlimit(RLIMIT_CPU, &limit) != 0) _exit(126);
        close(fds[0]);
        sigemptyset(&action.sa_mask);
        sigemptyset(&mask);
        sigaddset(&mask, SIGXCPU);
        sigaddset(&mask, SIGPROF);
        sigaddset(&mask, SIGALRM);
        if (sigaction(SIGXCPU, &action, NULL) || sigaction(SIGPROF, &action, NULL) ||
            sigaction(SIGALRM, &action, NULL) ||
            sigprocmask(SIG_UNBLOCK, &mask, NULL)) _exit(126);
        struct itimerval cpu = { .it_value = { .tv_sec = (time_t)seconds, .tv_usec = 0 } };
        struct itimerval wall = { .it_value = { .tv_sec = (time_t)watchdog, .tv_usec = 0 } };
        if (seconds == 0 || watchdog < seconds || setitimer(ITIMER_REAL, &wall, NULL) != 0 ||
            setitimer(ITIMER_PROF, &cpu, NULL) != 0) _exit(126);
        if (dup2(fds[1], STDIN_FILENO) == -1 ||
            fcntl(STDIN_FILENO, F_SETFD, 0) == -1) _exit(126);
        if (fds[1] != STDIN_FILENO) close(fds[1]);
        execve(path, args, env);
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
#ifdef __APPLE__
    free(allocated);
#endif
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
    if (WIFSIGNALED(status) && (WTERMSIG(status) == SIGPROF ||
        WTERMSIG(status) == SIGXCPU || WTERMSIG(status) == SIGKILL))
        return 1;
    if (WIFSIGNALED(status) && WTERMSIG(status) == SIGALRM) return 3;
    return 2;
}
