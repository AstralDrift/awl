/* awl's C shim: only what Blood (0.0.19) cannot express.
 *
 *  - calls whose arguments are structs holding pointers (execve's argv/envp, writev's iovec,
 *    seccomp's sock_fprog) or that musl has no wrapper for (statx, getdents64, renameat2,
 *    close_range, pidfd_*, open_tree, move_mount): the syscall numbers come from the libc
 *    headers, so x86_64 and aarch64 need no table in Blood;
 *  - errno, the process's real argv and environment as bytes, raw memory at an mmap address;
 *  - the panic contract: a Blood trap prints one line "awl: panic: ..." and exits 134
 *    (tests/check.sh), with no backtrace and no crash-signal handlers, as the Zig build had.
 *
 * Everything here is async-signal-safe or runs before main; nothing allocates.
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <stdarg.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/prctl.h>
#include <sys/syscall.h>
#include <sys/uio.h>
#include <unistd.h>

extern char **environ;

/* ---- errno ------------------------------------------------------------------------------ */

int awl_errno(void) { return errno; }
void awl_errno_set(int e) { errno = e; }

/* The errno of the last failed awl.sys.check (Zig: sys.last_errno). */
static int awl_last;
int awl_last_errno(void) { return awl_last; }
void awl_last_errno_set(int e) { awl_last = e; }

/* ---- argv and the environment ------------------------------------------------------------- */

/* The kernel lays the initial stack out as argc, argv[0..argc), NULL, envp[0..), NULL. musl gives
 * constructors no arguments, so argv is found by walking back from the first environ: the word
 * that equals the count of words walked is argc (no pointer is that small). Taken once, before
 * anything can call setenv. */
static char **awl_argv;
static int awl_argc_v;
static char **awl_envp;

__attribute__((constructor)) static void awl_init(void) {
    char **e = environ;
    awl_envp = e;
    if (!e || e[-1] != NULL) return;
    for (long n = 0; n < 1 << 20; n++) {
        if ((uintptr_t)e[-2 - n] == (uintptr_t)n) {
            awl_argc_v = (int)n;
            awl_argv = e - 1 - n;
            return;
        }
    }
}

int awl_argc(void) { return awl_argc_v; }
/* Length of argument i (-1: none). */
long awl_arg_len(int i) { return i >= 0 && i < awl_argc_v ? (long)strlen(awl_argv[i]) : -1; }
/* Copy argument i into buf (cut at len); returns the bytes copied. */
long awl_arg(int i, unsigned char *buf, size_t len) {
    if (i < 0 || i >= awl_argc_v) return -1;
    size_t n = strlen(awl_argv[i]);
    if (n > len) n = len;
    memcpy(buf, awl_argv[i], n);
    return (long)n;
}
/* Blank argument i in place (main.zig takeArg: a prompt must not show in ps). */
void awl_arg_blank(int i) {
    if (i >= 0 && i < awl_argc_v) memset(awl_argv[i], 0, strlen(awl_argv[i]));
}
int awl_env_count(void) {
    int n = 0;
    if (awl_envp) while (awl_envp[n]) n++;
    return n;
}
long awl_env_len(int i) { return (long)strlen(awl_envp[i]); }
long awl_env(int i, unsigned char *buf, size_t len) {
    size_t n = strlen(awl_envp[i]);
    if (n > len) n = len;
    memcpy(buf, awl_envp[i], n);
    return (long)n;
}

/* ---- exec ------------------------------------------------------------------------------- */

/* argv and envp arrive as blobs of NUL-terminated strings (Blood cannot build a char*[]).
 * `path` is NUL-terminated by the caller. The pointer arrays live on this stack. */
static size_t awl_count(const char *b, size_t n) {
    size_t k = 0;
    for (size_t i = 0; i < n; i++) if (b[i] == 0) k++;
    return k;
}
static void awl_split(const char *b, size_t n, char **out) {
    size_t k = 0, at = 0;
    for (size_t i = 0; i < n; i++) if (b[i] == 0) { out[k++] = (char *)b + at; at = i + 1; }
    out[k] = NULL;
}
int awl_execve(const char *path, const char *argv, size_t argv_len, const char *envp, size_t envp_len) {
    size_t na = awl_count(argv, argv_len), ne = awl_count(envp, envp_len);
    char *av[na + 1], *ev[ne + 1];
    awl_split(argv, argv_len, av);
    awl_split(envp, envp_len, ev);
    return execve(path, av, ev);
}
/* The same with the environment this process was started with (Zig: sys.envp.ptr). */
int awl_execve_env(const char *path, const char *argv, size_t argv_len) {
    size_t na = awl_count(argv, argv_len);
    char *av[na + 1];
    awl_split(argv, argv_len, av);
    return execve(path, av, awl_envp);
}

/* ---- files -------------------------------------------------------------------------------- */

/* awl.os O_* constants have x86_64's values; four bits differ on aarch64. */
static int awl_oflags(int f) {
    int o = f & ~(0x4000 | 0x8000 | 0x10000 | 0x20000);
    if (f & 0x4000) o |= O_DIRECT;
    if (f & 0x8000) o |= O_LARGEFILE;
    if (f & 0x10000) o |= O_DIRECTORY;
    if (f & 0x20000) o |= O_NOFOLLOW;
    return o;
}
int awl_openat(int dirfd, const char *path, int flags, unsigned mode) {
    return openat(dirfd, path, awl_oflags(flags), mode);
}
int awl_statx(int dirfd, const char *path, int flags, unsigned mask, void *stx) {
    return (int)syscall(SYS_statx, dirfd, path, flags, mask, stx);
}
long awl_getdents64(int fd, void *buf, size_t len) { return syscall(SYS_getdents64, fd, buf, len); }
int awl_renameat2(int od, const char *o, int nd, const char *n, unsigned flags) {
    return (int)syscall(SYS_renameat2, od, o, nd, n, flags);
}
int awl_close_range(unsigned first, unsigned last, unsigned flags) {
    return (int)syscall(SYS_close_range, first, last, flags);
}
long awl_writev2(int fd, const void *a, size_t alen, const void *b, size_t blen) {
    struct iovec v[2] = { { (void *)a, alen }, { (void *)b, blen } };
    return writev(fd, v, 2);
}
#ifndef SYS_open_tree
#define SYS_open_tree 428
#endif
#ifndef SYS_move_mount
#define SYS_move_mount 429
#endif
int awl_open_tree(int dirfd, const char *path, unsigned flags) {
    return (int)syscall(SYS_open_tree, dirfd, path, flags);
}
int awl_move_mount(int from_fd, const char *from, int to_fd, const char *to, unsigned flags) {
    return (int)syscall(SYS_move_mount, from_fd, from, to_fd, to, flags);
}

/* ---- processes ---------------------------------------------------------------------------- */

#ifndef SYS_pidfd_open
#define SYS_pidfd_open 434
#endif
#ifndef SYS_pidfd_send_signal
#define SYS_pidfd_send_signal 424
#endif
int awl_pidfd_open(int pid, unsigned flags) { return (int)syscall(SYS_pidfd_open, pid, flags); }
int awl_pidfd_send_signal(int pidfd, int sig) { return (int)syscall(SYS_pidfd_send_signal, pidfd, sig, NULL, 0); }
/* seccomp(SECCOMP_SET_MODE_FILTER, 0, &prog): f is n sock_filter records of 8 bytes. */
int awl_seccomp(const void *f, size_t n) {
    struct { unsigned short len; const void *filter; } prog = { (unsigned short)n, f };
    return (int)syscall(SYS_seccomp, 1, 0, &prog);
}
/* A sock_fprog needs the filter's address: write {len, pad, ptr} (16 bytes) for it into `out`.
 * The filter must stay where it is while the fprog is used (a memfd for bwrap --seccomp takes the
 * filter bytes themselves, not this). */
int awl_is_x86_64(void) {
#if defined(__x86_64__)
    return 1;
#else
    return 0;
#endif
}
long awl_page_size(void) { return sysconf(_SC_PAGESIZE); }

/* ---- raw memory at an address (mmap regions: MAP_SHARED state, a mapped file) --------------- */

void awl_mem_read(uint64_t addr, void *dst, size_t len) { memcpy(dst, (const void *)addr, len); }
void awl_mem_write(uint64_t addr, const void *src, size_t len) { memcpy((void *)addr, src, len); }

/* ---- the panic contract ------------------------------------------------------------------- */

/* The Blood runtime, on a trap: dprintf(2, "blood trap: KIND in FN at FILE:LINE\n"), then the
 * registered exit cleanup (std.os.ExitCleanup: the terminal put back), then a backtrace with
 * write(2), then _exit(101). The three functions below turn that into awl's: one line
 * "awl: panic: KIND in FN at FILE:LINE", exit 134, no backtrace.
 *
 * getenv: the runtime asks for BLOOD_BACKTRACE once, in a constructor; "0" also keeps it from
 * installing SIGSEGV/SIGBUS/... handlers (Zig build: enable_segfault_handler = false). */
char *getenv(const char *name) {
    if (!strcmp(name, "BLOOD_BACKTRACE")) return (char *)"0";
    size_t n = strlen(name);
    if (!environ || !n) return NULL;
    for (char **e = environ; *e; e++)
        if (!strncmp(*e, name, n) && (*e)[n] == '=') return *e + n + 1;
    return NULL;
}

static volatile int awl_trapped;

int dprintf(int fd, const char *fmt, ...) {
    char b[1024];
    va_list ap;
    va_start(ap, fmt);
    int skip = 0;
    if (fd == 2 && !strncmp(fmt, "blood trap: ", 12)) {
        awl_trapped = 1;
        skip = 12;
        memcpy(b, "awl: panic: ", 12);
    } else if (fd == 2 && awl_trapped) {
        va_end(ap);
        return 0; /* the hint lines after a trap's first line */
    }
    int n = vsnprintf(b + skip, sizeof b - (size_t)skip, fmt + skip, ap);
    va_end(ap);
    if (n < 0) return n;
    size_t len = (size_t)n + (size_t)skip;
    if (len > sizeof b - 1) len = sizeof b - 1;
    size_t at = 0;
    while (at < len) {
        ssize_t w = write(fd, b + at, len - at);
        if (w < 0) { if (errno == EINTR) continue; break; }
        at += (size_t)w;
    }
    return (int)len;
}

_Noreturn void _exit(int code) {
    if (code == 101 && awl_trapped) code = 134;
    for (;;) syscall(SYS_exit_group, code);
}
