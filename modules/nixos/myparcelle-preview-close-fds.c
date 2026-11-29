#define _GNU_SOURCE
#include <stdio.h>
#include <unistd.h>

int main(int argc, char **argv) {
    if (argc < 2) return 2;
    /* The proxy, not the app, owns PID 1's listener. Stdio is /dev/null. */
    if (close_range(3, ~0U, 0) == 0)
        execv(argv[1], argv + 1);
    perror("preview launch");
    return 1;
}
