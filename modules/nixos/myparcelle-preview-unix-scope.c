#define _GNU_SOURCE
#include <fcntl.h>
#include <linux/landlock.h>
#include <stdio.h>
#include <string.h>
#include <sys/prctl.h>
#include <sys/syscall.h>
#include <unistd.h>

int main(int argc, char **argv) {
    if (argc < 3) return 2;
    /* The chroot controls pathname reachability; Landlock covers peers in
       the host's abstract socket namespace and confines pathname creation. */
    const struct landlock_ruleset_attr limits = {
        .handled_access_fs = LANDLOCK_ACCESS_FS_MAKE_SOCK,
        .scoped = LANDLOCK_SCOPE_ABSTRACT_UNIX_SOCKET | LANDLOCK_SCOPE_SIGNAL,
    };
    int rules = syscall(SYS_landlock_create_ruleset, &limits, sizeof(limits), 0);
    if (rules < 0) goto fail;
    if (strcmp(argv[1], "runtime") == 0) {
        int dir = open("/socket", O_PATH | O_DIRECTORY | O_CLOEXEC);
        if (dir < 0) goto fail;
        const struct landlock_path_beneath_attr own = {
            .allowed_access = LANDLOCK_ACCESS_FS_MAKE_SOCK,
            .parent_fd = dir,
        };
        if (syscall(SYS_landlock_add_rule, rules, LANDLOCK_RULE_PATH_BENEATH, &own, 0) < 0)
            goto fail;
        close(dir);
    } else if (strcmp(argv[1], "build") != 0) {
        return 2;
    }
    if (prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) < 0 ||
        syscall(SYS_landlock_restrict_self, rules, 0) < 0)
        goto fail;
    close(rules);
    /* The app accepts on its own socket; only the separate proxy inherits
       PID 1's listening descriptor. Stdio is /dev/null, not a host socket. */
    if (close_range(3, ~0U, 0) < 0) goto fail;
    execv(argv[2], argv + 2);
    perror("preview launcher");
    return 1;
fail:
    perror("preview Unix peer isolation");
    return 1;
}
