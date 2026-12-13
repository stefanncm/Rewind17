// RWZip: small zip/unzip wrapper around miniz (MIT, see miniz/LICENSE).
#include "RWZip.h"
#include "miniz/miniz.h"
#include <dirent.h>
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>

static void seterr(char *err, size_t len, const char *fmt, const char *a, const char *b) {
    if (err && len) snprintf(err, len, fmt, a ? a : "", b ? b : "");
}

static int ends_with(const char *s, const char *suffix) {
    size_t a = strlen(s), b = strlen(suffix);
    return a >= b && strcmp(s + a - b, suffix) == 0;
}

static int add_dir(mz_zip_archive *zip, const char *root, const char *rel, char *err, size_t errLen) {
    char path[4096];
    snprintf(path, sizeof(path), "%s%s%s", root, rel[0] ? "/" : "", rel);
    DIR *d = opendir(path);
    if (!d) { seterr(err, errLen, "Can't open folder %s%s", path, NULL); return -1; }
    struct dirent *e;
    int rc = 0;
    while ((e = readdir(d)) && rc == 0) {
        if (!strcmp(e->d_name, ".") || !strcmp(e->d_name, "..")) continue;
        char childRel[4096], childPath[4096];
        snprintf(childRel, sizeof(childRel), "%s%s%s", rel, rel[0] ? "/" : "", e->d_name);
        snprintf(childPath, sizeof(childPath), "%s/%s", root, childRel);
        struct stat st;
        if (lstat(childPath, &st) != 0) continue;
        if (S_ISDIR(st.st_mode)) {
            rc = add_dir(zip, root, childRel, err, errLen);
        } else if (S_ISREG(st.st_mode)) {
            mz_uint level = ends_with(e->d_name, ".deb") ? MZ_NO_COMPRESSION : MZ_DEFAULT_LEVEL;
            if (!mz_zip_writer_add_file(zip, childRel, childPath, NULL, 0, level)) {
                seterr(err, errLen, "Can't add %s to the zip (%s)", childRel, mz_zip_get_error_string(mz_zip_get_last_error(zip)));
                rc = -1;
            }
        }
    }
    closedir(d);
    return rc;
}

int rw_zip_dir(const char *srcDir, const char *outZip, char *err, size_t errLen) {
    mz_zip_archive zip;
    memset(&zip, 0, sizeof(zip));
    if (!mz_zip_writer_init_file_v2(&zip, outZip, 0, MZ_ZIP_FLAG_WRITE_ZIP64)) {
        seterr(err, errLen, "Can't create %s%s", outZip, NULL);
        return -1;
    }
    int rc = add_dir(&zip, srcDir, "", err, errLen);
    if (rc == 0 && !mz_zip_writer_finalize_archive(&zip)) {
        seterr(err, errLen, "Can't finish the zip (%s)%s", mz_zip_get_error_string(mz_zip_get_last_error(&zip)), NULL);
        rc = -1;
    }
    mz_zip_writer_end(&zip);
    if (rc != 0) remove(outZip);
    return rc;
}

static int mkdirs(const char *path) {
    char tmp[4096];
    snprintf(tmp, sizeof(tmp), "%s", path);
    for (char *p = tmp + 1; *p; p++) {
        if (*p == '/') { *p = 0; if (mkdir(tmp, 0755) != 0 && errno != EEXIST) return -1; *p = '/'; }
    }
    if (mkdir(tmp, 0755) != 0 && errno != EEXIST) return -1;
    return 0;
}

static int safe_name(const char *n) {
    if (!n[0] || n[0] == '/' || n[0] == '\\') return 0;
    if (strstr(n, "\\")) return 0;
    const char *p = n;
    while (*p) {
        const char *slash = strchr(p, '/');
        size_t len = slash ? (size_t)(slash - p) : strlen(p);
        if (len == 2 && p[0] == '.' && p[1] == '.') return 0;
        if (!slash) break;
        p = slash + 1;
    }
    return 1;
}

int rw_unzip(const char *zipPath, const char *destDir, char *err, size_t errLen) {
    mz_zip_archive zip;
    memset(&zip, 0, sizeof(zip));
    if (!mz_zip_reader_init_file(&zip, zipPath, 0)) {
        seterr(err, errLen, "%s is not a valid zip file%s", zipPath, NULL);
        return -1;
    }
    if (mkdirs(destDir) != 0) { mz_zip_reader_end(&zip); seterr(err, errLen, "Can't create %s%s", destDir, NULL); return -1; }
    int rc = 0;
    mz_uint n = mz_zip_reader_get_num_files(&zip);
    for (mz_uint i = 0; i < n && rc == 0; i++) {
        mz_zip_archive_file_stat st;
        if (!mz_zip_reader_file_stat(&zip, i, &st)) continue;
        if (!safe_name(st.m_filename)) { seterr(err, errLen, "Unsafe path in zip: %s%s", st.m_filename, NULL); rc = -1; break; }
        if (strncmp(st.m_filename, "__MACOSX/", 9) == 0) continue;
        char out[4096];
        snprintf(out, sizeof(out), "%s/%s", destDir, st.m_filename);
        if (st.m_is_directory) { mkdirs(out); continue; }
        char parent[4096];
        snprintf(parent, sizeof(parent), "%s", out);
        char *slash = strrchr(parent, '/');
        if (slash) { *slash = 0; mkdirs(parent); }
        if (!mz_zip_reader_extract_to_file(&zip, i, out, 0)) {
            seterr(err, errLen, "Can't extract %s (%s)", st.m_filename, mz_zip_get_error_string(mz_zip_get_last_error(&zip)));
            rc = -1;
        }
    }
    mz_zip_reader_end(&zip);
    return rc;
}

void *rw_zip_read_entry(const char *zipPath, const char *name, size_t *outLen) {
    mz_zip_archive zip;
    memset(&zip, 0, sizeof(zip));
    if (!mz_zip_reader_init_file(&zip, zipPath, 0)) return NULL;
    size_t len = 0;
    void *p = mz_zip_reader_extract_file_to_heap(&zip, name, &len, 0);
    mz_zip_reader_end(&zip);
    if (p && outLen) *outLen = len;
    return p;
}
