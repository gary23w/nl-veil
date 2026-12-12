/* The signed app bundle stays read-only. Use the same state and lock as install.sh. */
#include <errno.h>
#include <limits.h>
#include <mach-o/dyld.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

static void die(const char *what) {
    perror(what);
    exit(1);
}

static void path(char *buf, const char *base, const char *next) {
    if (snprintf(buf, PATH_MAX, "%s/%s", base, next) >= PATH_MAX) {
        errno = ENAMETOOLONG;
        die("Agent Garrett path");
    }
}

int main(int argc, char **argv) {
    char real[PATH_MAX], exe[PATH_MAX], state[PATH_MAX], dir[PATH_MAX];
    uint32_t size = sizeof(real);
    if (_NSGetExecutablePath(real, &size) || !strrchr(real, '/')) return 1;
    *strrchr(real, '/') = 0;
    path(exe, real, "garrett");
    const char *home = getenv("HOME");
    if (!home || *home != '/') return 1;
    path(dir, home, ".local");
    if (mkdir(dir, 0700) && errno != EEXIST) die(dir);
    path(state, dir, "share");
    if (mkdir(state, 0700) && errno != EEXIST) die(state);
    path(dir, state, "garrett");
    if (mkdir(dir, 0700) && errno != EEXIST) die(dir);
    path(state, dir, "data");
    const char *custom = getenv("NEURON_LOOPS_DATA");
    if ((!custom || !*custom) && setenv("NEURON_LOOPS_DATA", state, 1)) die("setenv");
    if (argc == 1 && chdir(dir)) die(dir);
    argv[0] = exe;
    execv(exe, argv);
    die(exe);
}
