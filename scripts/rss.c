/* Peak RSS (KB) of one run of a command, stdout and stderr dropped: `rss CMD ARGS...`.
 * Built by scripts/build-blood.sh as a static musl program, so that what the kernel counts
 * before the exec (this launcher's own memory) stays far below what is measured. */
#include <fcntl.h>
#include <stdio.h>
#include <sys/resource.h>
#include <sys/wait.h>
#include <unistd.h>
int main(int argc, char **argv) {
    if (argc < 2) return 2;
    pid_t p = fork();
    if (p == 0) {
        int n = open("/dev/null", O_WRONLY);
        dup2(n, 1); dup2(n, 2);
        execv(argv[1], argv + 1);
        _exit(127);
    }
    int st; struct rusage ru;
    if (wait4(p, &st, 0, &ru) < 0) return 1;
    printf("%ld\n", ru.ru_maxrss);
    return 0;
}
