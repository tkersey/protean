/* Build-time translation only; never read by the deployed executable. */
#include <sqlite3.h>
#include <sys/types.h>
#include <sys/stat.h>
#include <sys/socket.h>
#include <sys/file.h>
#include <fcntl.h>
#include <unistd.h>
#include <stdlib.h>
#include <stdio.h>
#include <poll.h>
#include <signal.h>
#include <stdint.h>

/* Keep libc's target-specific stat layout on the C side. */
struct protean_native_stat {
    uint64_t st_dev;
    uint64_t st_ino;
    uint64_t st_uid;
    uint64_t st_nlink;
    uint32_t st_mode;
    int64_t st_size;
};
int protean_native_fstat(int fd, struct protean_native_stat *out);
int protean_native_fd_path(int fd, char *out, size_t capacity);
typedef void (*protean_native_signal_handler)(int);
int protean_native_signals_begin(protean_native_signal_handler handler);
void protean_native_signals_end(void);
int protean_native_sync(int fd, int refused);
#define PROTEAN_CHECKED_VFS "protean-checked"
#ifdef __APPLE__
int protean_checked_vfs_register(void);
typedef int (*protean_sync_fn)(int fd, int witness, void *device);
int protean_checked_vfs_bind(sqlite3 *db, int directory, int witness,
                             protean_sync_fn, void *device);
int protean_native_full_sync(int fd, int refused);
#endif
void protean_native_spawn_begin(void);
void protean_native_spawn_end(void);
int protean_native_pipe(int *fds);
FILE *protean_native_spool(void);
struct protean_replay_child { int pid; int channel; int admission; };
#define PROTEAN_REPLAY_FOREIGN_EXIT 125
#define PROTEAN_REPLAY_OPERATIONAL 2
#define PROTEAN_REPLAY_FOREIGN 4
#define PROTEAN_REPLAY_KILLED 5
#ifdef __APPLE__
int protean_replay_initial_image(int pid, uint64_t device, uint64_t inode);
#endif
int protean_replay_bind(const char *path);
int protean_replay_bind_running(void);
int protean_replay_launch(uint64_t cpu_us, uint64_t watchdog, struct protean_replay_child *child);
ssize_t protean_replay_send(int fd, const void *bytes, size_t size);
int protean_replay_wait(struct protean_replay_child child, uint64_t *nanoseconds);
int protean_replay_abort(struct protean_replay_child child, uint64_t *nanoseconds);
