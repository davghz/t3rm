#include "T3LaunchProtocol.h"

#include <TargetConditionals.h>
#include <errno.h>
#include <fcntl.h>
#include <locale.h>
#include <pwd.h>
#include <signal.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/stat.h>
#include <unistd.h>

static void fail(enum t3_launch_stage stage) {
    t3_failure error = {stage, errno};
    while (write(T3_LAUNCH_STATUS_FD, &error, sizeof(error)) < 0 && errno == EINTR) {}
    _exit(126);
}

static void environment(const char *name, const char *value) {
    if (setenv(name, value, 1) < 0) fail(T3_ENVIRONMENT);
}

static int usable_home(const char *path) {
    struct stat info;
    return path && path[0] == '/' && stat(path, &info) == 0 &&
           S_ISDIR(info.st_mode) && access(path, X_OK) == 0;
}

static int locale_available(const char *name, int categories) {
    if (!name || !*name) return 0;
    locale_t locale = newlocale(categories, name, NULL);
    if (!locale) return 0;
    freelocale(locale);
    return 1;
}

static int keep_valid_locale(const char *variable, int categories) {
    const char *name = getenv(variable);
    if (locale_available(name, categories)) return 1;
    unsetenv(variable);
    return 0;
}

static void configure_locale(const char *requested) {
    if (locale_available(requested, LC_ALL_MASK)) {
        unsetenv("LC_ALL");
        unsetenv("LC_CTYPE");
        environment("LANG", requested);
        return;
    }
    int valid_lang = keep_valid_locale("LANG", LC_ALL_MASK);
    // Some iOS installs provide UTF-8 only for character classification.
    // Exporting a category-only locale as LANG breaks setlocale(LC_ALL, "").
    if (locale_available(requested, LC_CTYPE_MASK)) {
        unsetenv("LC_ALL");
        environment("LC_CTYPE", requested);
        return;
    }
    int valid_all = keep_valid_locale("LC_ALL", LC_ALL_MASK);
    int valid_ctype = keep_valid_locale("LC_CTYPE", LC_CTYPE_MASK);
    if (valid_all || valid_ctype || (!*requested && valid_lang)) return;
    const char *candidates[] = {"UTF-8", "C.UTF-8", "en_US.UTF-8", "C", NULL};
    for (size_t i = 0; candidates[i]; i++) {
        if (locale_available(candidates[i], LC_CTYPE_MASK)) {
            environment("LC_CTYPE", candidates[i]);
            return;
        }
    }
}

int t3_run_launcher(int argc, char **argv) {
    int codex = argc == 6 && strcmp(argv[5], "codex") == 0;
    if ((argc != 5 && !codex) || fcntl(T3_LAUNCH_STATUS_FD, F_SETFD, FD_CLOEXEC) < 0) return 126;
    if (setsid() < 0 || ioctl(STDIN_FILENO, TIOCSCTTY, 0) < 0 ||
        tcsetpgrp(STDIN_FILENO, getpgrp()) < 0) fail(T3_TERMINAL);

    const char *shell = argv[1];
    const char *directory = argv[2];
    const struct passwd *user = getpwuid(getuid());
    if (user) {
        environment("USER", user->pw_name);
        environment("LOGNAME", user->pw_name);
    }
    const char *homes[] = {argv[4], user ? user->pw_dir : NULL, getenv("HOME")};
    const char *home = "/";
    for (size_t i = 0; i < sizeof(homes) / sizeof(homes[0]); i++) {
        if (usable_home(homes[i])) { home = homes[i]; break; }
    }
    environment("HOME", home);
    environment("TERM", "xterm-256color");
    environment("COLORTERM", "truecolor");
    environment("TERM_PROGRAM", "t3rm");
    environment("LC_TERMINAL", "t3rm");
    environment("SHELL", shell);
    configure_locale(argv[3]);
#if TARGET_OS_IPHONE && !TARGET_OS_SIMULATOR
    environment("PATH", "/var/jb/usr/local/bin:/var/jb/usr/bin:/var/jb/bin:/var/jb/usr/sbin:/var/jb/sbin:/usr/bin:/bin:/usr/sbin:/sbin");
#endif
    if (!*directory) directory = getenv("HOME");
    if (chdir(directory) < 0) fail(T3_DIRECTORY);
    // getcwd() can return the physical path behind the bootstrap's symlink.
    if (*directory == '/') environment("PWD", directory);
    else unsetenv("PWD");
    const char *name = strrchr(shell, '/');
    if (name && strcmp(name + 1, "zsh") == 0 && !getenv("PROMPT_EOL_MARK"))
        environment("PROMPT_EOL_MARK", "");
    if (codex) {
        execlp("codex", "codex", (char *)NULL);
        fail(T3_EXEC);
    }
    execl(shell, name ? name + 1 : shell, "-l", "-i", (char *)NULL);
    fail(T3_EXEC);
    return 126;
}
