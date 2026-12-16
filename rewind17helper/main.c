// rewind17helper: the few things Rewind17 needs root for.
// Installed setuid root. Only fixed commands are accepted, every path must be inside
// Rewind17's work folder, and package names are checked; nothing goes through a shell.
//
//   rewind17helper reboot                          userspace reboot
//   rewind17helper repack  <pkg> <outdir>          rebuild an installed package as <outdir>/<pkg>.deb
//   rewind17helper install <workdir>               apt-get update + install the lines of <workdir>/install.txt
//   rewind17helper sources <srcdir>                copy *.sources / *.list into jbroot/etc/apt/sources.list.d
//   rewind17helper prefs   <srcdir> jbroot|real    copy *.plist into a Preferences folder (owner mobile)
//   rewind17helper reboot-in <seconds> <workdir>   userspace reboot after a wait; <workdir>/cancel stops it
//   rewind17helper cfprefsd                        restart cfprefsd so restored preferences are read
#include <ctype.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <ftw.h>
#include <limits.h>
#include <signal.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <sys/wait.h>
#include <mach-o/dyld.h>

extern char **environ;

#define WORK_PREFIX "/var/mobile/Documents/rewind17/.work/"
#define MOBILE_UID 501
#define MOBILE_GID 501

static char gRoot[1024] = "";   // jbroot, from our own path
static int gRootHide = 0;       // roothide: bootstrap tools see "/" as jbroot
static char *gEnv[8];

static void jb(char *out, size_t len, const char *path) { snprintf(out, len, "%s%s", gRoot, path); }

// A real-filesystem path as dpkg/apt from the bootstrap must be given it.
// On roothide those tools treat "/" as jbroot, and reach the real root through jbroot/rootfs.
static char *tool_path(const char *real) {
    char buf[PATH_MAX];
    snprintf(buf, sizeof(buf), "%s%s", gRootHide ? "/rootfs" : "", real);
    return strdup(buf);
}

// Is path (or the folder it would be created in) inside root, after resolving symlinks?
static int inside(const char *root, const char *path) {
    char parent[PATH_MAX], realParent[PATH_MAX], realRoot[PATH_MAX];
    snprintf(parent, sizeof(parent), "%s", path);
    char *s = strrchr(parent, '/');
    if (s) *s = 0;
    if (!realpath(root, realRoot) || !realpath(parent, realParent)) return 0;
    size_t n = strlen(realRoot);
    return strncmp(realParent, realRoot, n) == 0 && (realParent[n] == 0 || realParent[n] == '/');
}

static int run(const char *path, char *const argv[]) {
    if (access(path, X_OK) != 0) { fprintf(stderr, "missing %s\n", path); return -1; }
    pid_t pid;
    if (posix_spawn(&pid, path, NULL, NULL, argv, gEnv) != 0) return -1;
    int st = 0;
    while (waitpid(pid, &st, 0) < 0 && errno == EINTR) {}
    return WIFEXITED(st) ? WEXITSTATUS(st) : -1;
}

// Like run(), but kills the process after `seconds` (returns -2 then).
static int run_timeout(const char *path, char *const argv[], int seconds) {
    if (access(path, X_OK) != 0) { fprintf(stderr, "missing %s\n", path); return -1; }
    pid_t pid;
    if (posix_spawn(&pid, path, NULL, NULL, argv, gEnv) != 0) return -1;
    int st = 0;
    for (int waited = 0; ; waited++) {
        pid_t r = waitpid(pid, &st, WNOHANG);
        if (r == pid) return WIFEXITED(st) ? WEXITSTATUS(st) : -1;
        if (r < 0 && errno != EINTR) return -1;
        if (waited >= seconds * 4) {
            kill(pid, SIGTERM);
            sleep(2);
            kill(pid, SIGKILL);
            waitpid(pid, &st, 0);
            return -2;
        }
        usleep(250000);
    }
}

static int valid_pkg(const char *s) {
    if (!s[0] || strlen(s) > 200 || !isalnum((unsigned char)s[0])) return 0;
    for (const char *p = s; *p; p++)
        if (!(islower((unsigned char)*p) || isdigit((unsigned char)*p) || *p == '.' || *p == '+' || *p == '-')) return 0;
    return 1;
}

static int valid_file_name(const char *s) {
    if (!s[0] || s[0] == '.' || strlen(s) > 200) return 0;
    for (const char *p = s; *p; p++)
        if (!(isalnum((unsigned char)*p) || *p == '.' || *p == '_' || *p == '-' || *p == '+')) return 0;
    return 1;
}

// A folder inside the work area, no "..", no symlinks on the way.
static int valid_work_dir(const char *s) {
    if (strncmp(s, WORK_PREFIX, strlen(WORK_PREFIX)) != 0 || strstr(s, "..") || strlen(s) > 900) return 0;
    char real[PATH_MAX];
    if (!realpath(s, real)) return 0;
    const char *a = WORK_PREFIX, *b = "/private" WORK_PREFIX;
    return strncmp(real, a, strlen(a)) == 0 || strncmp(real, b, strlen(b)) == 0;
}

static int ends_with(const char *s, const char *suffix) {
    size_t a = strlen(s), b = strlen(suffix);
    return a >= b && strcmp(s + a - b, suffix) == 0;
}

static char gCopyErr[256] = "";   // why the last copy_file failed

static int copy_file(const char *from, const char *to, mode_t mode, uid_t uid, gid_t gid) {
    gCopyErr[0] = 0;
    int in = open(from, O_RDONLY | O_NOFOLLOW);
    if (in < 0) { snprintf(gCopyErr, sizeof(gCopyErr), "open source: %s", strerror(errno)); return -1; }
    char tmp[PATH_MAX];
    snprintf(tmp, sizeof(tmp), "%s.rw17tmp", to);
    unlink(tmp);
    int out = open(tmp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0600);
    if (out < 0) { snprintf(gCopyErr, sizeof(gCopyErr), "create: %s", strerror(errno)); close(in); return -1; }
    char buf[65536];
    ssize_t n;
    int rc = 0;
    while ((n = read(in, buf, sizeof(buf))) > 0)
        if (write(out, buf, (size_t)n) != n) { rc = -1; break; }
    if (n < 0) rc = -1;
    close(in);
    fchown(out, uid, gid);
    fchmod(out, mode);
    if (close(out) != 0) rc = -1;
    if (rc != 0 && !gCopyErr[0]) snprintf(gCopyErr, sizeof(gCopyErr), "write: %s", strerror(errno));
    if (rc == 0 && rename(tmp, to) != 0) { snprintf(gCopyErr, sizeof(gCopyErr), "replace: %s", strerror(errno)); rc = -1; }
    if (rc != 0) unlink(tmp);
    return rc;
}

static int rm_cb(const char *p, const struct stat *sb, int flag, struct FTW *ftw) { return remove(p); }
static void rm_rf(const char *p) { nftw(p, rm_cb, 32, FTW_DEPTH | FTW_PHYS); }


// ---------- repack ----------
static int mkdirs(const char *path, mode_t mode) {
    char tmp[PATH_MAX];
    snprintf(tmp, sizeof(tmp), "%s", path);
    for (char *p = tmp + 1; *p; p++)
        if (*p == '/') { *p = 0; if (mkdir(tmp, mode) != 0 && errno != EEXIST) return -1; *p = '/'; }
    if (mkdir(tmp, mode) != 0 && errno != EEXIST) return -1;
    return 0;
}

static int cmd_repack(const char *pkg, const char *outdir) {
    if (!valid_pkg(pkg) || !valid_work_dir(outdir)) { fprintf(stderr, "bad arguments\n"); return 2; }
    char list[PATH_MAX], rel[PATH_MAX];
    snprintf(rel, sizeof(rel), "/var/lib/dpkg/info/%s.list", pkg);
    jb(list, sizeof(list), rel);
    FILE *f = fopen(list, "r");
    if (!f) {
        // multiarch name: <pkg>:<arch>.list
        char info[PATH_MAX], prefix[PATH_MAX];
        jb(info, sizeof(info), "/var/lib/dpkg/info");
        snprintf(prefix, sizeof(prefix), "%s:", pkg);
        DIR *d = opendir(info);
        struct dirent *e;
        while (d && !f && (e = readdir(d)))
            if (strncmp(e->d_name, prefix, strlen(prefix)) == 0 && ends_with(e->d_name, ".list")) {
                snprintf(list, sizeof(list), "%s/%s", info, e->d_name);
                f = fopen(list, "r");
            }
        if (d) closedir(d);
    }
    if (!f) { fprintf(stderr, "no file list for %s\n", pkg); return 3; }

    char stage[PATH_MAX], ctrl[PATH_MAX], debian[PATH_MAX], out[PATH_MAX];
    snprintf(stage, sizeof(stage), "%s/.stage-%s", outdir, pkg);
    snprintf(ctrl, sizeof(ctrl), "%s/.ctrl-%s", outdir, pkg);
    snprintf(debian, sizeof(debian), "%s/DEBIAN", stage);
    snprintf(out, sizeof(out), "%s/%s.deb", outdir, pkg);
    rm_rf(stage);
    if (mkdir(stage, 0755) != 0) { fclose(f); fprintf(stderr, "can't create stage\n"); return 4; }
    chmod(stage, 0755);

    char line[PATH_MAX];
    int missing = 0;
    while (fgets(line, sizeof(line), f)) {
        line[strcspn(line, "\r\n")] = 0;
        if (line[0] != '/' || !strcmp(line, "/.") || strstr(line, "/../")) continue;
        // roothide: dpkg wrote each file at jbroot + path (the kernel followed any links on the way).
        // rootless: paths are real already (/var/jb/...).
        char src[PATH_MAX], dst[PATH_MAX];
        if (gRootHide) jb(src, sizeof(src), line);
        else snprintf(src, sizeof(src), "%s", line);
        snprintf(dst, sizeof(dst), "%s%s", stage, line);
        struct stat st, target;
        if (lstat(src, &st) != 0) {
            if (missing < 8) fprintf(stderr, "missing %s (%s)\n", line, strerror(errno));
            missing++;
            continue;
        }
        // a symlink to a folder (e.g. MobileSubstrate/DynamicLibraries -> TweakInject on roothide)
        // is packed as a real folder, like in the original package
        int dirLink = S_ISLNK(st.st_mode) && stat(src, &target) == 0 && S_ISDIR(target.st_mode);
        // parent may not be listed (it belongs to another package): create it
        char parent[PATH_MAX];
        snprintf(parent, sizeof(parent), "%s", dst);
        char *slash = strrchr(parent, '/');
        if (slash) { *slash = 0; mkdirs(parent, 0755); }
        if (!inside(stage, dst)) {
            if (missing < 8) fprintf(stderr, "missing %s (would land outside the work folder)\n", line);
            missing++;
            continue;
        }
        if (S_ISDIR(st.st_mode) || dirLink) {
            mkdir(dst, 0755);
            chmod(dst, (dirLink ? target.st_mode : st.st_mode) & 07777);
            chown(dst, dirLink ? target.st_uid : st.st_uid, dirLink ? target.st_gid : st.st_gid);
            continue;
        }
        if (S_ISLNK(st.st_mode)) {
            char link[PATH_MAX];
            ssize_t n = readlink(src, link, sizeof(link) - 1);
            if (n < 0) { if (missing < 8) fprintf(stderr, "missing %s (readlink: %s)\n", line, strerror(errno)); missing++; continue; }
            link[n] = 0;
            unlink(dst);
            if (symlink(link, dst) == 0) lchown(dst, st.st_uid, st.st_gid);
        } else if (S_ISREG(st.st_mode)) {
            if (copy_file(src, dst, st.st_mode & 07777, st.st_uid, st.st_gid) != 0) {
                if (missing < 8) fprintf(stderr, "missing %s (copy: %s)\n", line, strerror(errno));
                missing++;
            }
        }
    }
    fclose(f);
    if (missing) printf("INCOMPLETE %d: %d listed file(s) couldn't be packed%s\n", missing, missing, missing > 8 ? " (first 8 shown)" : "");

    // control files prepared by the app
    mkdir(debian, 0755);
    chmod(debian, 0755);
    DIR *d = opendir(ctrl);
    if (!d) { rm_rf(stage); fprintf(stderr, "no control folder\n"); return 5; }
    struct dirent *e;
    while ((e = readdir(d))) {
        if (!valid_file_name(e->d_name)) continue;
        char from[PATH_MAX], to[PATH_MAX];
        snprintf(from, sizeof(from), "%s/%s", ctrl, e->d_name);
        snprintf(to, sizeof(to), "%s/%s", debian, e->d_name);
        int script = !strcmp(e->d_name, "preinst") || !strcmp(e->d_name, "postinst") ||
                     !strcmp(e->d_name, "prerm") || !strcmp(e->d_name, "postrm") || !strcmp(e->d_name, "extrainst_");
        copy_file(from, to, script ? 0755 : 0644, 0, 0);
    }
    closedir(d);

    char dpkgdeb[PATH_MAX];
    jb(dpkgdeb, sizeof(dpkgdeb), "/usr/bin/dpkg-deb");
    unlink(out);
    char *argv[] = { dpkgdeb, "-Zgzip", "-b", tool_path(stage), tool_path(out), NULL };
    int rc = run(dpkgdeb, argv);
    rm_rf(stage);
    rm_rf(ctrl);
    if (rc != 0) { fprintf(stderr, "dpkg-deb failed (%d)\n", rc); unlink(out); return 6; }
    chown(out, MOBILE_UID, MOBILE_GID);
    chmod(out, 0644);
    return 0;
}

// ---------- install ----------
// Runs a command with its output passed through line by line, remembering the first
// "Unable to parse package file <path>" (a damaged apt list) and the last "E:" line.
// apt's "The following packages have unmet dependencies:" lines, per package
#define MAX_UNMET 256
static char gUnmetName[MAX_UNMET][128];
static char gUnmetWhy[MAX_UNMET][256];
static int gUnmetCount = 0;
static char gRemoved[1024] = "";   // packages apt wanted to remove (it refuses: --no-remove)
static int gInRemoved = 0;

static void note_unmet(const char *line) {
    // "E: Unable to locate package com.foo.bar": no source offers it
    const char *loc = "E: Unable to locate package ";
    if (strncmp(line, loc, strlen(loc)) == 0 && gUnmetCount < MAX_UNMET) {
        const char *name = line + strlen(loc);
        if (valid_pkg(name)) {
            snprintf(gUnmetName[gUnmetCount], sizeof(gUnmetName[0]), "%s", name);
            snprintf(gUnmetWhy[gUnmetCount], sizeof(gUnmetWhy[0]), "none of your sources offers it");
            gUnmetCount++;
        }
        return;
    }
    // "E: Package 'com.foo.bar' has no installation candidate": only a virtual name, or no source has it
    const char *pk = "E: Package '";
    if (strncmp(line, pk, strlen(pk)) == 0 && strstr(line, "' has no installation candidate") && gUnmetCount < MAX_UNMET) {
        char name[128];
        const char *start = line + strlen(pk), *end = strchr(start, '\'');
        size_t n = end ? (size_t)(end - start) : 0;
        if (n > 0 && n < sizeof(name)) {
            memcpy(name, start, n);
            name[n] = 0;
            if (valid_pkg(name)) {
                snprintf(gUnmetName[gUnmetCount], sizeof(gUnmetName[0]), "%s", name);
                snprintf(gUnmetWhy[gUnmetCount], sizeof(gUnmetWhy[0]), "no installation candidate (nothing installable provides it)");
                gUnmetCount++;
            }
        }
        return;
    }
    // " com.foo.bar : Depends: x (>= 1) but it is not installable"
    if (line[0] != ' ' || line[1] == ' ' || gUnmetCount >= MAX_UNMET) return;
    const char *sep = strstr(line, " : ");
    if (!sep) return;
    size_t n = (size_t)(sep - (line + 1));
    if (n == 0 || n >= sizeof(gUnmetName[0])) return;
    char name[128];
    memcpy(name, line + 1, n);
    name[n] = 0;
    char *colon = strchr(name, ':');          // "pkg:arch"
    if (colon) *colon = 0;
    if (!valid_pkg(name)) return;
    for (int i = 0; i < gUnmetCount; i++) if (!strcmp(gUnmetName[i], name)) return;
    snprintf(gUnmetName[gUnmetCount], sizeof(gUnmetName[0]), "%s", name);
    snprintf(gUnmetWhy[gUnmetCount], sizeof(gUnmetWhy[0]), "%s", sep + 3);
    gUnmetCount++;
}

static const char *unmet_reason(const char *name) {
    for (int i = 0; i < gUnmetCount; i++) if (!strcmp(gUnmetName[i], name)) return gUnmetWhy[i];
    return NULL;
}

static int run_capture(const char *path, char *const argv[], char *badList, size_t badLen, char *lastErr, size_t errLen) {
    if (badList) badList[0] = 0;
    if (lastErr) lastErr[0] = 0;
    gUnmetCount = 0;
    gRemoved[0] = 0;
    gInRemoved = 0;
    if (access(path, X_OK) != 0) { fprintf(stderr, "missing %s\n", path); return -1; }
    int fds[2];
    if (pipe(fds) != 0) return -1;
    posix_spawn_file_actions_t fa;
    posix_spawn_file_actions_init(&fa);
    posix_spawn_file_actions_adddup2(&fa, fds[1], STDOUT_FILENO);
    posix_spawn_file_actions_adddup2(&fa, fds[1], STDERR_FILENO);
    posix_spawn_file_actions_addclose(&fa, fds[0]);
    posix_spawn_file_actions_addclose(&fa, fds[1]);
    pid_t pid;
    int err = posix_spawn(&pid, path, &fa, NULL, argv, gEnv);
    posix_spawn_file_actions_destroy(&fa);
    close(fds[1]);
    if (err != 0) { close(fds[0]); return -1; }
    FILE *in = fdopen(fds[0], "r");
    char line[4096];
    const char *marker = "Unable to parse package file ";
    while (in && fgets(line, sizeof(line), in)) {
        fputs(line, stdout);
        fflush(stdout);
        line[strcspn(line, "\r\n")] = 0;
        char *m = strstr(line, marker);
        if (m && badList && !badList[0]) {
            snprintf(badList, badLen, "%s", m + strlen(marker));
            char *paren = strstr(badList, " (");
            if (paren) *paren = 0;
        }
        if (lastErr && strncmp(line, "E: ", 3) == 0) snprintf(lastErr, errLen, "%s", line + 3);
        note_unmet(line);
        if (!strncmp(line, "The following packages will be REMOVED:", 39)) gInRemoved = 1;
        else if (gInRemoved && line[0] == ' ') {
            const char *names = line + strspn(line, " ");
            if (strlen(gRemoved) + strlen(names) + 3 < sizeof(gRemoved)) {
                if (gRemoved[0]) strcat(gRemoved, " ");
                strcat(gRemoved, names);
            }
        } else gInRemoved = 0;
    }
    if (in) fclose(in); else close(fds[0]);
    int st = 0;
    while (waitpid(pid, &st, 0) < 0 && errno == EINTR) {}
    return WIFEXITED(st) ? WEXITSTATUS(st) : -1;
}

// Deletes a damaged apt list file named by apt (it is only a cache; apt downloads it again on the next refresh).
static int remove_bad_list(const char *named) {
    if (!named[0] || strstr(named, "..") || !strstr(named, "/var/lib/apt/lists/")) return -1;
    char real[PATH_MAX], lists[PATH_MAX];
    if (gRootHide && named[0] == '/' && strncmp(named, gRoot, strlen(gRoot)) != 0) jb(real, sizeof(real), named);
    else snprintf(real, sizeof(real), "%s", named);
    jb(lists, sizeof(lists), "/var/lib/apt/lists/");
    if (strncmp(real, lists, strlen(lists)) != 0 || strchr(real + strlen(lists), '/')) return -1;
    return unlink(real);
}

static void dpkg_configure_pending(void) {
    char dpkg[PATH_MAX];
    jb(dpkg, sizeof(dpkg), "/usr/bin/dpkg");
    char *cfg[] = { dpkg, "--configure", "-a", NULL };
    run(dpkg, cfg);
}

#define BAD_LEN PATH_MAX
#define ERR_LEN 1024
static char gBad[BAD_LEN], gLastErr[ERR_LEN];
static char *bad_list_buf(void) { return gBad; }
static char *last_err_buf(void) { return gLastErr; }

static void set_reason(char **reason, size_t k, const char *label, const char *why) {
    free(reason[k]);
    reason[k] = strdup(why);
    printf("NOT INSTALLED %s: %s\n", label, why);
}

// Why the last apt run failed for this package, in words.
static const char *failure_reason(const char *label) {
    static char buf[1300];
    const char *why = unmet_reason(label);
    if (why) return why;
    if (gRemoved[0]) { snprintf(buf, sizeof(buf), "skipped, it would replace installed package(s): %s", gRemoved); return buf; }
    return gLastErr[0] ? gLastErr : "apt-get failed";
}

// apt-get install of every active item; packages apt says it can't install are dropped (with the
// reason) and the rest is tried again together. Returns 0 when the remaining ones were installed.
static int install_rounds(const char *aptget, const char **opts, size_t no, const char *listsOpt, char **item, char **label,
                          size_t items, int *active, char **reason, int *badRetries, char **argv) {
    int rc = -1;
    for (int round = 0; round < 12; round++) {
        size_t n = 0, count = 0;
        argv[n++] = (char *)aptget;
        for (size_t i = 0; i < no; i++) argv[n++] = (char *)opts[i];
        if (listsOpt[0]) { argv[n++] = "-o"; argv[n++] = (char *)listsOpt; }
        argv[n++] = "install";
        for (size_t i = 0; i < items; i++) if (active[i]) { argv[n++] = item[i]; count++; }
        argv[n] = NULL;
        if (!count) return 0;
        printf("== Installing %zu package(s) ==\n", count); fflush(stdout);
        rc = run_capture(aptget, argv, gBad, BAD_LEN, gLastErr, ERR_LEN);
        if (rc == 0) return 0;
        if (gBad[0] && *badRetries < 3 && remove_bad_list(gBad) == 0) {
            (*badRetries)++;
            printf("Removed the damaged source list %s; trying again.\n", gBad);
            round--;
            continue;
        }
        size_t dropped = 0;
        for (size_t i = 0; i < items; i++) {
            const char *why = active[i] ? unmet_reason(label[i]) : NULL;
            if (why) { active[i] = 0; set_reason(reason, i, label[i], why); dropped++; }
        }
        if (!dropped) {
            if (gRemoved[0]) printf("Some package would replace installed package(s) (%s); finding which one.\n", gRemoved);
            return rc;
        }
        printf("Trying again without %zu package(s) that can't be installed here.\n", dropped);
    }
    return rc;
}


// ---------- respring guard ----------
// Some packages restart SpringBoard in their install scripts (sbreload, killall SpringBoard...).
// During a restore that would cut it short, so for the install the scripts find small stand-ins
// first in PATH: a respring request is noted and skipped, every other use goes to the real tool.
// The stand-ins live in a fresh root-only folder in jbroot/var/tmp and are removed afterwards.
static char gShimDir[PATH_MAX] = "";
static char gNotes[PATH_MAX] = "";

static int write_script(const char *dir, const char *name, const char *body) {
    char path[PATH_MAX], sh[PATH_MAX];
    snprintf(path, sizeof(path), "%s/%s", dir, name);
    jb(sh, sizeof(sh), "/bin/sh");
    int fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0700);
    if (fd < 0) return -1;
    char head[PATH_MAX * 2 + 512];
    snprintf(head, sizeof(head),
             "#!%s\n"
             "note() { echo \"${DPKG_MAINTSCRIPT_PACKAGE:-a package}: $*\" >> '%s' 2>/dev/null;"
             " echo \"(Rewind17: respring skipped until the restore has finished)\" >&2; }\n",
             sh, gNotes);
    int ok = write(fd, head, strlen(head)) > 0 && write(fd, body, strlen(body)) > 0;
    fchmod(fd, 0700);
    close(fd);
    return ok ? 0 : -1;
}

static void guard_start(void) {
    char dir[PATH_MAX], tmp[PATH_MAX], sh[PATH_MAX];
    jb(tmp, sizeof(tmp), "/var/tmp");
    jb(sh, sizeof(sh), "/bin/sh");
    if (access(sh, X_OK) != 0) return;
    mkdirs(tmp, 01777);
    snprintf(dir, sizeof(dir), "%s/rewind17-guard-XXXXXX", tmp);
    if (!mkdtemp(dir)) return;
    chmod(dir, 0700);
    snprintf(gNotes, sizeof(gNotes), "%s/requests.txt", dir);

    char killall[PATH_MAX], launchctl[PATH_MAX], uicache[PATH_MAX], body[PATH_MAX * 2];
    jb(killall, sizeof(killall), "/usr/bin/killall");
    jb(launchctl, sizeof(launchctl), "/usr/bin/launchctl");
    if (access(launchctl, X_OK) != 0) jb(launchctl, sizeof(launchctl), "/bin/launchctl");
    jb(uicache, sizeof(uicache), "/usr/bin/uicache");
    int bad = 0;
    bad |= write_script(dir, "sbreload", "note sbreload \"$@\"\nexit 0\n");
    bad |= write_script(dir, "ldrestart", "note ldrestart \"$@\"\nexit 0\n");
    snprintf(body, sizeof(body),
             "[ \"$1\" = --rewind17-selftest ] && exit 42\n"
             "case \"$*\" in *SpringBoard*|*backboardd*) note killall \"$@\"; exit 0;; esac\n"
             "exec '%s' \"$@\"\n", killall);
    bad |= write_script(dir, "killall", body);
    snprintf(body, sizeof(body),
             "case \"$*\" in *reboot*|*SpringBoard*|*backboardd*) note launchctl \"$@\"; exit 0;; esac\n"
             "exec '%s' \"$@\"\n", launchctl);
    bad |= write_script(dir, "launchctl", body);
    snprintf(body, sizeof(body),
             "dropped=\n"
             "for a do shift; case \"$a\" in -r|--respring) dropped=1; continue;; esac; set -- \"$@\" \"$a\"; done\n"
             "[ -n \"$dropped\" ] && note uicache --respring\n"
             "exec '%s' \"$@\"\n", uicache);
    bad |= write_script(dir, "uicache", body);

    // only use them if they really run here: tried the way install scripts call them, through the
    // jailbreak's shell with the stand-ins first in PATH
    static char guarded[16384];
    char *before = gEnv[0];
    snprintf(guarded, sizeof(guarded), "PATH=%s:%s", dir, before + 5);
    gEnv[0] = guarded;
    char *argv[] = { "sh", "-c", "killall --rewind17-selftest", NULL };
    int rc = bad ? -9 : run(sh, argv);
    if (rc != 42) {
        gEnv[0] = before;
        printf("(Respring guard not available here: test gave %d%s; install scripts may restart SpringBoard.)\n",
               rc, bad ? ", couldn't write the stand-ins" : "");
        rm_rf(dir);
        gNotes[0] = 0;
        return;
    }
    snprintf(gShimDir, sizeof(gShimDir), "%s", dir);
    printf("Respring guard on: install scripts can't restart SpringBoard during the restore.\n");
}

// After the install: say which packages asked for a respring, then remove the stand-ins.
static void guard_end(char **label, size_t items) {
    if (gShimDir[0]) {
        FILE *f = fopen(gNotes, "r");
        char line[1024];
        int n = 0;
        if (f) {
            while (fgets(line, sizeof(line), f)) {
                if (!n++) printf("Respring requests skipped during the restore:\n");
                printf("  %s", line);
            }
            fclose(f);
        }
        rm_rf(gShimDir);
        gShimDir[0] = 0;
    }
    // packages whose install script restarts SpringBoard by a full path (not caught above)
    char found[4096] = "";
    const char *exts[] = { ".postinst", ".extrainst_", ":iphoneos-arm64e.postinst", ":iphoneos-arm64.postinst" };
    for (size_t k = 0; k < items; k++) {
        if (!label[k]) continue;
        for (size_t e = 0; e < sizeof(exts) / sizeof(*exts); e++) {
            char path[PATH_MAX];
            snprintf(path, sizeof(path), "%s/var/lib/dpkg/info/%s%s", gRoot, label[k], exts[e]);
            FILE *f = fopen(path, "r");
            if (!f) continue;
            char buf[65536];
            size_t n = fread(buf, 1, sizeof(buf) - 1, f);
            fclose(f);
            buf[n] = 0;
            if ((strstr(buf, "/sbreload") || strstr(buf, "/killall") || strstr(buf, "/ldrestart")) &&
                (strstr(buf, "SpringBoard") || strstr(buf, "backboardd") || strstr(buf, "sbreload") || strstr(buf, "ldrestart"))) {
                if (strlen(found) + strlen(label[k]) + 3 < sizeof(found)) { if (found[0]) strcat(found, ", "); strcat(found, label[k]); }
                break;
            }
        }
    }
    if (found[0]) printf("These packages' install scripts can restart SpringBoard on their own: %s\n", found);
}

static int cmd_install(const char *workdir) {
    if (!valid_work_dir(workdir)) { fprintf(stderr, "bad arguments\n"); return 2; }
    char listPath[PATH_MAX];
    snprintf(listPath, sizeof(listPath), "%s/install.txt", workdir);
    FILE *f = fopen(listPath, "r");
    if (!f) { fprintf(stderr, "no install list\n"); return 3; }

    // items in the order the app wrote them (dependencies first)
    size_t cap = 2048, items = 0, fromSources = 0, wl = strlen(workdir);
    char **item = calloc(cap, sizeof(char *));     // as given to apt
    char **label = calloc(cap, sizeof(char *));    // package id, for messages
    char line[PATH_MAX];
    while (fgets(line, sizeof(line), f) && items < cap) {
        line[strcspn(line, "\r\n")] = 0;
        if (!line[0]) continue;
        if (line[0] == '/') {
            if (strncmp(line, workdir, wl) != 0 || line[wl] != '/' || strstr(line, "..") || !ends_with(line, ".deb")) {
                fprintf(stderr, "skipping %s (not in the backup)\n", line); continue;
            }
            item[items] = tool_path(line);
            const char *base = strrchr(line, '/') + 1;
            label[items] = strndup(base, strlen(base) - 4);
        } else {
            if (!valid_pkg(line)) { fprintf(stderr, "skipping bad name %s\n", line); continue; }
            item[items] = strdup(line);
            label[items] = strdup(line);
            fromSources++;
        }
        items++;
    }
    fclose(f);
    if (!items) { printf("Nothing to install.\n"); return 0; }

    char aptget[PATH_MAX];
    jb(aptget, sizeof(aptget), "/usr/bin/apt-get");

    // Everything offline: apt reads only the backup's debs and what is installed, not the cached
    // source lists, so a damaged or huge list from some repo can't get in the way.
    char listsOpt[PATH_MAX + 32] = "";
    if (!fromSources) {
        char lists[PATH_MAX], partial[PATH_MAX];
        snprintf(lists, sizeof(lists), "%s/.aptlists", workdir);
        snprintf(partial, sizeof(partial), "%s/partial", lists);
        mkdirs(partial, 0755);
        char *t = tool_path(lists);
        snprintf(listsOpt, sizeof(listsOpt), "Dir::State::Lists=%s", t);
        free(t);
        printf("Everything comes from the backup's .deb files, so your source lists aren't used or refreshed.\n");
    } else {
        printf("== Refreshing sources (%zu package(s) come from them; up to 5 minutes) ==\n", fromSources); fflush(stdout);
        char *upd[] = { aptget, "-qq",
            "-o", "Acquire::AllowInsecureRepositories=true",
            "-o", "Acquire::Languages=none",
            "-o", "Acquire::http::Timeout=20",
            "-o", "Acquire::https::Timeout=20",
            "-o", "Acquire::Retries=1",
            "update", NULL };
        int u = run_timeout(aptget, upd, 300);
        if (u == -2) printf("Refreshing took too long and was stopped; using the source lists you already had.\n");
        else if (u != 0) printf("Some sources couldn't be refreshed (code %d); continuing.\n", u);
        else printf("Sources refreshed.\n");
    }

    const char *opts[] = { "-y",
        "-o", "Acquire::AllowInsecureRepositories=true",
        "-o", "APT::Get::AllowUnauthenticated=true",
        "-o", "Acquire::Languages=none",
        "-o", "Acquire::http::Timeout=20",
        "-o", "Acquire::https::Timeout=20",
        "-o", "Acquire::Retries=1",
        "-o", "Dpkg::Options::=--force-confdef",
        "-o", "Dpkg::Options::=--force-confold",
        "--no-remove",                 // a restore must never remove what is installed
        "--allow-downgrades" };
    size_t no = sizeof(opts) / sizeof(opts[0]);
    char **argv = calloc(no + items + 8, sizeof(char *));

    int *active = calloc(items, sizeof(int));     // still to be installed
    char **reason = calloc(items, sizeof(char *)); // why it wasn't installed (NULL = installed / pending)
    for (size_t i = 0; i < items; i++) active[i] = 1;
    int badRetries = 0;

    // 1. everything in one apt run; apt orders them by their dependencies. When apt names packages
    //    it can't install, those are dropped and the rest goes in together again.
    guard_start();
    int rc = install_rounds(aptget, opts, no, listsOpt, item, label, items, active, reason, &badRetries, argv);
    if (rc == 0) for (size_t i = 0; i < items; i++) active[i] = 0;

    // 2. one at a time, in dependency order, for anything else that went wrong
    if (rc != 0) {
        printf("== The combined install failed (code %d); installing the rest one at a time ==\n", rc); fflush(stdout);
        dpkg_configure_pending();
        for (size_t k = 0; k < items; k++) {
            if (!active[k]) continue;
            size_t n = 0;
            argv[n++] = aptget;
            for (size_t i = 0; i < no; i++) argv[n++] = (char *)opts[i];
            if (listsOpt[0]) { argv[n++] = "-o"; argv[n++] = (char *)listsOpt; }
            argv[n++] = "install";
            argv[n++] = item[k];
            argv[n] = NULL;
            printf("-- %s\n", label[k]); fflush(stdout);
            int r = run_capture(aptget, argv, bad_list_buf(), BAD_LEN, last_err_buf(), ERR_LEN);
            if (r != 0 && bad_list_buf()[0] && remove_bad_list(bad_list_buf()) == 0)
                r = run_capture(aptget, argv, bad_list_buf(), BAD_LEN, last_err_buf(), ERR_LEN);
            active[k] = 0;
            if (r != 0) {
                set_reason(reason, k, label[k], failure_reason(label[k]));
                dpkg_configure_pending();
            }
        }

        // 3. packages that failed only because they need each other (e.g. a tweak and its add-on)
        //    get one more try together
        size_t retry = 0;
        for (size_t k = 0; k < items; k++)
            if (reason[k] && strstr(reason[k], "Depends:") && !strstr(reason[k], "firmware")) { active[k] = 1; retry++; }
        if (retry > 1) {
            printf("== Trying %zu package(s) that need each other together ==\n", retry); fflush(stdout);
            int r = install_rounds(aptget, opts, no, listsOpt, item, label, items, active, reason, &badRetries, argv);
            for (size_t k = 0; k < items; k++) if (active[k]) {
                if (r == 0) { printf("INSTALLED %s (together with the others)\n", label[k]); free(reason[k]); reason[k] = NULL; }
                active[k] = 0;
            }
        } else {
            for (size_t k = 0; k < items; k++) active[k] = 0;
        }
    }

    size_t failed = 0;
    char *failedList = calloc(items, 256);
    for (size_t k = 0; k < items; k++) if (reason[k]) {
        failed++;
        if (strlen(failedList) + strlen(label[k]) + 3 < items * 256) { if (failedList[0]) strcat(failedList, ", "); strcat(failedList, label[k]); }
    }
    guard_end(label, items);
    printf("== Installed %zu of %zu package(s) ==\n", items - failed, items);
    if (failed) printf("Not installed (%zu): %s\n", failed, failedList);
    return failed ? 7 : 0;
}

// ---------- sources / prefs ----------
// A path as the bootstrap's tools must be given it: inside jbroot without the jbroot prefix
// (roothide), anything else through /rootfs.
static char *tool_dest(const char *real) {
    size_t n = strlen(gRoot);
    if (gRootHide && n && strncmp(real, gRoot, n) == 0) return strdup(real + n);
    return tool_path(real);
}

// Fallback when writing directly is refused: let the jailbreak's own cp/chown/chmod do it.
static int copy_with_tools(const char *from, const char *to, mode_t mode, uid_t uid, gid_t gid) {
    char cp[PATH_MAX], chownp[PATH_MAX], chmodp[PATH_MAX], owner[32], modes[16];
    jb(cp, sizeof(cp), "/bin/cp");
    if (access(cp, X_OK) != 0) jb(cp, sizeof(cp), "/usr/bin/cp");
    jb(chownp, sizeof(chownp), "/usr/sbin/chown");
    if (access(chownp, X_OK) != 0) jb(chownp, sizeof(chownp), "/usr/bin/chown");
    jb(chmodp, sizeof(chmodp), "/bin/chmod");
    if (access(chmodp, X_OK) != 0) jb(chmodp, sizeof(chmodp), "/usr/bin/chmod");
    char *src = tool_path(from), *dst = tool_dest(to);
    char *a1[] = { cp, "-f", src, dst, NULL };
    int rc = run(cp, a1);
    if (rc == 0) {
        snprintf(owner, sizeof(owner), "%d:%d", (int)uid, (int)gid);
        snprintf(modes, sizeof(modes), "%o", (unsigned)mode);
        char *a2[] = { chownp, owner, dst, NULL };
        char *a3[] = { chmodp, modes, dst, NULL };
        run(chownp, a2);
        run(chmodp, a3);
    }
    free(src); free(dst);
    return rc;
}

static int copy_matching(const char *srcdir, const char *dstdir, const char *ext1, const char *ext2,
                         mode_t mode, uid_t uid, gid_t gid, int skipApple) {
    DIR *d = opendir(srcdir);
    if (!d) { fprintf(stderr, "can't open %s\n", srcdir); return 3; }
    mkdirs(dstdir, 0755);
    struct dirent *e;
    int copied = 0, failed = 0;
    while ((e = readdir(d))) {
        if (!valid_file_name(e->d_name)) continue;
        if (!(ends_with(e->d_name, ext1) || (ext2 && ends_with(e->d_name, ext2)))) continue;
        if (skipApple && strncmp(e->d_name, "com.apple.", 10) == 0) continue;
        char from[PATH_MAX], to[PATH_MAX];
        snprintf(from, sizeof(from), "%s/%s", srcdir, e->d_name);
        snprintf(to, sizeof(to), "%s/%s", dstdir, e->d_name);
        struct stat st;
        if (lstat(from, &st) != 0 || !S_ISREG(st.st_mode)) continue;
        if (copy_file(from, to, mode, uid, gid) == 0) { printf("restored %s\n", e->d_name); copied++; continue; }
        char why[256];
        snprintf(why, sizeof(why), "%s", gCopyErr);
        if (copy_with_tools(from, to, mode, uid, gid) == 0) { printf("restored %s\n", e->d_name); copied++; }
        else { fprintf(stderr, "failed %s (%s; cp also failed)\n", e->d_name, why); failed++; }
    }
    closedir(d);
    printf("%d file(s) copied\n", copied);
    return failed ? 8 : 0;
}

static int cmd_sources(const char *srcdir) {
    if (!valid_work_dir(srcdir)) { fprintf(stderr, "bad arguments\n"); return 2; }
    char dst[PATH_MAX];
    jb(dst, sizeof(dst), "/etc/apt/sources.list.d");
    return copy_matching(srcdir, dst, ".sources", ".list", 0644, 0, 0, 0);
}

static int cmd_prefs(const char *srcdir, const char *where) {
    if (!valid_work_dir(srcdir)) { fprintf(stderr, "bad arguments\n"); return 2; }
    char dst[PATH_MAX];
    if (!strcmp(where, "jbroot")) jb(dst, sizeof(dst), "/var/mobile/Library/Preferences");
    else if (!strcmp(where, "real")) snprintf(dst, sizeof(dst), "/var/mobile/Library/Preferences");
    else { fprintf(stderr, "bad target\n"); return 2; }
    return copy_matching(srcdir, dst, ".plist", NULL, 0600, MOBILE_UID, MOBILE_GID, 1);
}

static int cmd_cfprefsd(void) {
    int mib[3] = { CTL_KERN, KERN_PROC, KERN_PROC_ALL };
    size_t len = 0;
    if (sysctl(mib, 3, NULL, &len, NULL, 0) != 0) return 3;
    len += 4096;
    struct kinfo_proc *procs = malloc(len);
    if (!procs || sysctl(mib, 3, procs, &len, NULL, 0) != 0) { free(procs); return 3; }
    int killed = 0;
    for (size_t i = 0; i < len / sizeof(struct kinfo_proc); i++)
        if (!strcmp(procs[i].kp_proc.p_comm, "cfprefsd") && kill(procs[i].kp_proc.p_pid, SIGKILL) == 0) killed++;
    free(procs);
    printf("restarted %d cfprefsd process(es)\n", killed);
    return 0;
}

// ---------- reboot ----------
static int cmd_reboot(void) {
    char path[PATH_MAX];
    jb(path, sizeof(path), "/usr/bin/launchctl");
    char *a1[] = { path, "reboot", "userspace", NULL };
    if (run(path, a1) == 0) return 0;
    jb(path, sizeof(path), "/basebin/jbctl");
    char *a2[] = { path, "reboot_userspace", NULL };
    if (run(path, a2) == 0) return 0;
    char *a3[] = { "/bin/launchctl", "reboot", "userspace", NULL };
    if (run("/bin/launchctl", a3) == 0) return 0;
    return 5;
}

// Userspace reboot after `seconds`, unless the app drops "cancel" into <workdir> first ("now" skips
// the wait). Runs on its own, so a respring that closes the app in the meantime doesn't stop it.
static int cmd_reboot_in(const char *secs, const char *workdir) {
    int seconds = atoi(secs);
    if (seconds < 0 || seconds > 60 || !valid_work_dir(workdir)) { fprintf(stderr, "bad arguments\n"); return 2; }
    char cancel[PATH_MAX], now[PATH_MAX];
    snprintf(cancel, sizeof(cancel), "%s/cancel", workdir);
    snprintf(now, sizeof(now), "%s/now", workdir);
    for (int t = 0; t < seconds * 4; t++) {
        if (access(cancel, F_OK) == 0) { printf("cancelled\n"); rm_rf(workdir); return 0; }
        if (access(now, F_OK) == 0) break;
        usleep(250000);
    }
    if (access(cancel, F_OK) == 0) { printf("cancelled\n"); rm_rf(workdir); return 0; }
    rm_rf(workdir);
    sync();
    return cmd_reboot();
}

// Copies everything this process prints to a log file too, through a small child process.
// If the app reading our output goes away, the copy into the file goes on.
static pid_t gTeePid = 0;
static int start_log_copy(const char *logPath) {
    const char *prefix = "/var/mobile/Documents/rewind17/Logs/";
    if (strncmp(logPath, prefix, strlen(prefix)) != 0 || strstr(logPath, "..") || !ends_with(logPath, ".log") ||
        strchr(logPath + strlen(prefix), '/')) return -1;
    mkdirs("/var/mobile/Documents/rewind17/Logs", 0755);
    chown("/var/mobile/Documents/rewind17/Logs", MOBILE_UID, MOBILE_GID);
    int logfd = open(logPath, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW, 0644);
    if (logfd < 0) return -1;
    fchown(logfd, MOBILE_UID, MOBILE_GID);
    int fds[2];
    if (pipe(fds) != 0) { close(logfd); return -1; }
    fflush(stdout); fflush(stderr);
    pid_t pid = fork();
    if (pid < 0) { close(logfd); close(fds[0]); close(fds[1]); return -1; }
    if (pid == 0) {
        close(fds[1]);
        char buf[8192];
        ssize_t n;
        int toApp = 1;
        while ((n = read(fds[0], buf, sizeof(buf))) > 0) {
            if (write(logfd, buf, (size_t)n) < 0) {}
            if (toApp && write(STDOUT_FILENO, buf, (size_t)n) < 0) toApp = 0;   // app gone: keep logging
        }
        _exit(0);
    }
    close(fds[0]);
    close(logfd);
    dup2(fds[1], STDOUT_FILENO);
    dup2(fds[1], STDERR_FILENO);
    close(fds[1]);
    gTeePid = pid;
    return 0;
}

static void end_log_copy(void) {
    if (!gTeePid) return;
    fflush(stdout); fflush(stderr);
    close(STDOUT_FILENO); close(STDERR_FILENO);
    int st;
    waitpid(gTeePid, &st, 0);
    gTeePid = 0;
}

int main(int argc, char *argv[]) {
    if (argc < 2) return 2;
    setgid(0);
    setuid(0);
    if (getuid() != 0) { fprintf(stderr, "not root (is the helper setuid? reinstall Rewind17)\n"); return 3; }
    setvbuf(stdout, NULL, _IOLBF, 0);
    // keep going when the app that started us is closed (e.g. a tweak restarts SpringBoard)
    signal(SIGPIPE, SIG_IGN);
    signal(SIGHUP, SIG_IGN);
    signal(SIGTERM, SIG_IGN);

    char self[1024];
    uint32_t len = sizeof(self);
    if (_NSGetExecutablePath(self, &len) != 0) return 4;
    char *cut = strstr(self, "/usr/libexec/rewind17helper");
    if (cut) { size_t n = (size_t)(cut - self); memcpy(gRoot, self, n); gRoot[n] = 0; }
    gRootHide = strstr(gRoot, "/.jbroot-") != NULL;

    static char pathEnv[8192];
    snprintf(pathEnv, sizeof(pathEnv),
             "PATH=%s/usr/local/sbin:%s/usr/local/bin:%s/usr/sbin:%s/usr/bin:%s/sbin:%s/bin:/usr/sbin:/usr/bin:/sbin:/bin",
             gRoot, gRoot, gRoot, gRoot, gRoot, gRoot);
    gEnv[0] = pathEnv;
    gEnv[1] = "DEBIAN_FRONTEND=noninteractive";
    gEnv[2] = "HOME=/var/root";
    gEnv[3] = "LANG=C";
    gEnv[4] = NULL;

    const char *cmd = argv[1];
    if (!strcmp(cmd, "reboot") || !strcmp(cmd, "userspace")) return cmd_reboot();
    if (!strcmp(cmd, "repack") && argc == 4) return cmd_repack(argv[2], argv[3]);
    if (!strcmp(cmd, "install") && (argc == 3 || argc == 4)) {
        if (argc == 4 && start_log_copy(argv[3]) != 0) fprintf(stderr, "can't write the log file\n");
        // mark the work folder as in use, so the app doesn't clean it up while we run
        char mark[PATH_MAX];
        snprintf(mark, sizeof(mark), "%s/.running", argv[2]);
        int ok = valid_work_dir(argv[2]);
        if (ok) { int fd = open(mark, O_WRONLY | O_CREAT | O_TRUNC, 0644); if (fd >= 0) { fchown(fd, MOBILE_UID, MOBILE_GID); close(fd); } }
        int rc = cmd_install(argv[2]);
        printf("== Install step finished (code %d) ==\n", rc);
        if (ok) unlink(mark);
        end_log_copy();
        return rc;
    }
    if (!strcmp(cmd, "reboot-in") && argc == 4) return cmd_reboot_in(argv[2], argv[3]);
    if (!strcmp(cmd, "sources") && argc == 3) return cmd_sources(argv[2]);
    if (!strcmp(cmd, "prefs") && argc == 4) return cmd_prefs(argv[2], argv[3]);
    if (!strcmp(cmd, "cfprefsd") && argc == 2) return cmd_cfprefsd();
    fprintf(stderr, "unknown command\n");
    return 2;
}
