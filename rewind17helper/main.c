// rewind17helper: the few things Rewind17 needs root for.
// Installed setuid root. Only fixed commands are accepted, every path must be inside
// Rewind17's work folder, and package names are checked; nothing goes through a shell.
//
//   rewind17helper reboot                          userspace reboot
//   rewind17helper repack  <pkg> <outdir>          rebuild an installed package as <outdir>/<pkg>.deb
//   rewind17helper install <workdir>               apt-get update + install the lines of <workdir>/install.txt
//   rewind17helper sources <srcdir>                copy *.sources / *.list into jbroot/etc/apt/sources.list.d
//   rewind17helper prefs   <srcdir> jbroot|real    copy *.plist into a Preferences folder (owner mobile)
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

#define WORK_PREFIX "/var/mobile/Documents/Rewind17/.work/"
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

static int copy_file(const char *from, const char *to, mode_t mode, uid_t uid, gid_t gid) {
    int in = open(from, O_RDONLY | O_NOFOLLOW);
    if (in < 0) return -1;
    char tmp[PATH_MAX];
    snprintf(tmp, sizeof(tmp), "%s.rw17tmp", to);
    unlink(tmp);
    int out = open(tmp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0600);
    if (out < 0) { close(in); return -1; }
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
    if (rc == 0 && rename(tmp, to) != 0) rc = -1;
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

// Resolves a jbroot-relative path the way a roothide tool sees it: symlinks in its folders are
// followed, and absolute link targets point inside jbroot. With followLast the last part is
// followed too. Writes the full jbroot path to out. Returns 0 on success.
static int jb_resolve(const char *rel, int followLast, char *out, size_t len) {
    char cur[PATH_MAX] = "", rest[PATH_MAX];
    snprintf(rest, sizeof(rest), "%s", rel);
    char *p = rest;
    int hops = 0;
    while (*p) {
        while (*p == '/') p++;
        if (!*p) break;
        char *slash = strchr(p, '/');
        size_t n = slash ? (size_t)(slash - p) : strlen(p);
        if (n > NAME_MAX) return -1;
        char comp[NAME_MAX + 1];
        memcpy(comp, p, n);
        comp[n] = 0;
        p += n;
        int last = strspn(p, "/") == strlen(p);
        if (!strcmp(comp, ".")) continue;
        if (!strcmp(comp, "..")) { char *s = strrchr(cur, '/'); if (s) *s = 0; continue; }
        char next[PATH_MAX], full[PATH_MAX];
        snprintf(next, sizeof(next), "%s/%s", cur, comp);
        jb(full, sizeof(full), next);
        struct stat st;
        if ((!last || followLast) && lstat(full, &st) == 0 && S_ISLNK(st.st_mode)) {
            if (++hops > 32) return -1;
            char target[PATH_MAX], again[PATH_MAX];
            ssize_t k = readlink(full, target, sizeof(target) - 1);
            if (k < 0) return -1;
            target[k] = 0;
            const char *t = target;
            // links into the jailbreak root written with the real jbroot path
            if (gRoot[0] && strncmp(t, gRoot, strlen(gRoot)) == 0) t += strlen(gRoot);
            if (t[0] == '/') snprintf(again, sizeof(again), "%s%s", t, p);
            else snprintf(again, sizeof(again), "%s/%s%s", cur, t, p);
            snprintf(rest, sizeof(rest), "%s", again);
            p = rest;
            cur[0] = 0;
            continue;
        }
        snprintf(cur, sizeof(cur), "%s", next);
    }
    jb(out, len, cur[0] ? cur : "/");
    return 0;
}

static int cmd_repack(const char *pkg, const char *outdir) {
    if (!valid_pkg(pkg) || !valid_work_dir(outdir)) { fprintf(stderr, "bad arguments\n"); return 2; }
    char list[PATH_MAX], rel[PATH_MAX];
    snprintf(rel, sizeof(rel), "/var/lib/dpkg/info/%s.list", pkg);
    jb(list, sizeof(list), rel);
    FILE *f = fopen(list, "r");
    if (!f) {
        snprintf(rel, sizeof(rel), "/var/lib/dpkg/info/%s:iphoneos-arm64e.list", pkg);
        jb(list, sizeof(list), rel);
        f = fopen(list, "r");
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
        char src[PATH_MAX], dst[PATH_MAX], followed[PATH_MAX];
        if (jb_resolve(line, 0, src, sizeof(src)) != 0) { missing++; continue; }
        snprintf(dst, sizeof(dst), "%s%s", stage, line);
        struct stat st, target;
        if (lstat(src, &st) != 0) { fprintf(stderr, "not found: %s\n", line); missing++; continue; }
        // a symlink to a folder (e.g. MobileSubstrate/DynamicLibraries -> TweakInject on roothide)
        // is packed as a real folder, like in the original package
        int dirLink = S_ISLNK(st.st_mode) && jb_resolve(line, 1, followed, sizeof(followed)) == 0 &&
                      stat(followed, &target) == 0 && S_ISDIR(target.st_mode);
        // parent may not be listed (it belongs to another package): create it
        char parent[PATH_MAX];
        snprintf(parent, sizeof(parent), "%s", dst);
        char *slash = strrchr(parent, '/');
        if (slash) { *slash = 0; mkdirs(parent, 0755); }
        if (!inside(stage, dst)) { fprintf(stderr, "skipped %s (outside the work folder)\n", line); continue; }
        if (S_ISDIR(st.st_mode) || dirLink) {
            mkdir(dst, 0755);
            chmod(dst, (dirLink ? target.st_mode : st.st_mode) & 07777);
            chown(dst, dirLink ? target.st_uid : st.st_uid, dirLink ? target.st_gid : st.st_gid);
            continue;
        }
        if (S_ISLNK(st.st_mode)) {
            char link[PATH_MAX];
            ssize_t n = readlink(src, link, sizeof(link) - 1);
            if (n < 0) { missing++; continue; }
            link[n] = 0;
            unlink(dst);
            if (symlink(link, dst) == 0) lchown(dst, st.st_uid, st.st_gid);
        } else if (S_ISREG(st.st_mode)) {
            if (copy_file(src, dst, st.st_mode & 07777, st.st_uid, st.st_gid) != 0) {
                fprintf(stderr, "couldn't copy %s: %s\n", line, strerror(errno));
                missing++;
            }
        }
    }
    fclose(f);
    if (missing) printf("%s: %d listed file(s) couldn't be read and were left out\n", pkg, missing);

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
static int cmd_install(const char *workdir) {
    if (!valid_work_dir(workdir)) { fprintf(stderr, "bad arguments\n"); return 2; }
    char listPath[PATH_MAX];
    snprintf(listPath, sizeof(listPath), "%s/install.txt", workdir);
    FILE *f = fopen(listPath, "r");
    if (!f) { fprintf(stderr, "no install list\n"); return 3; }

    char aptget[PATH_MAX];
    jb(aptget, sizeof(aptget), "/usr/bin/apt-get");
    char *base[] = { aptget, "-y",
        "-o", "Acquire::AllowInsecureRepositories=true",
        "-o", "APT::Get::AllowUnauthenticated=true",
        "-o", "Dpkg::Options::=--force-confdef",
        "-o", "Dpkg::Options::=--force-confold",
        "--allow-downgrades", "install" };
    size_t nb = sizeof(base) / sizeof(base[0]), cap = nb + 1024, n = 0;
    char **argv = calloc(cap + 1, sizeof(char *));
    for (; n < nb; n++) argv[n] = base[n];

    char line[PATH_MAX];
    size_t wl = strlen(workdir), items = 0;
    while (fgets(line, sizeof(line), f) && n < cap) {
        line[strcspn(line, "\r\n")] = 0;
        if (!line[0]) continue;
        if (line[0] == '/') {
            if (strncmp(line, workdir, wl) != 0 || line[wl] != '/' || strstr(line, "..") || !ends_with(line, ".deb")) {
                fprintf(stderr, "skipping %s (not in the backup)\n", line); continue;
            }
        } else if (!valid_pkg(line)) { fprintf(stderr, "skipping bad name %s\n", line); continue; }
        argv[n++] = line[0] == '/' ? tool_path(line) : strdup(line);
        items++;
    }
    fclose(f);
    argv[n] = NULL;
    if (!items) { printf("Nothing to install.\n"); return 0; }

    printf("== apt-get update ==\n"); fflush(stdout);
    char *upd[] = { aptget, "-o", "Acquire::AllowInsecureRepositories=true", "update", NULL };
    int u = run(aptget, upd);
    if (u != 0) printf("apt-get update finished with code %d (continuing; offline debs still install)\n", u);

    printf("== apt-get install (%zu items) ==\n", items); fflush(stdout);
    int rc = run(aptget, argv);
    if (rc != 0) {
        printf("apt-get install failed with code %d; trying dpkg --configure -a\n", rc); fflush(stdout);
        char dpkg[PATH_MAX];
        jb(dpkg, sizeof(dpkg), "/usr/bin/dpkg");
        char *cfg[] = { dpkg, "--configure", "-a", NULL };
        run(dpkg, cfg);
    }
    return rc == 0 ? 0 : 7;
}

// ---------- sources / prefs ----------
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
        if (copy_file(from, to, mode, uid, gid) == 0) { printf("restored %s\n", e->d_name); copied++; }
        else { fprintf(stderr, "failed %s: %s\n", e->d_name, strerror(errno)); failed++; }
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

int main(int argc, char *argv[]) {
    if (argc < 2) return 2;
    setgid(0);
    setuid(0);
    if (getuid() != 0) { fprintf(stderr, "not root (is the helper setuid? reinstall Rewind17)\n"); return 3; }
    setvbuf(stdout, NULL, _IOLBF, 0);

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
    if (!strcmp(cmd, "install") && argc == 3) return cmd_install(argv[2]);
    if (!strcmp(cmd, "sources") && argc == 3) return cmd_sources(argv[2]);
    if (!strcmp(cmd, "prefs") && argc == 4) return cmd_prefs(argv[2], argv[3]);
    if (!strcmp(cmd, "cfprefsd") && argc == 2) return cmd_cfprefsd();
    fprintf(stderr, "unknown command\n");
    return 2;
}
