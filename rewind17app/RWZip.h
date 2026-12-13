// RWZip: small zip/unzip wrapper around miniz (MIT, see miniz/LICENSE).
#pragma once
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

// Zips every file under srcDir (recursively) into outZip, with paths relative to srcDir.
// .deb files are stored without recompression. Returns 0 on success, else fills err.
int rw_zip_dir(const char *srcDir, const char *outZip, char *err, size_t errLen);

// Extracts zipPath into destDir (created if missing). Entries with absolute paths
// or ".." are refused. Returns 0 on success, else fills err.
int rw_unzip(const char *zipPath, const char *destDir, char *err, size_t errLen);

// Reads one entry into a malloc'd buffer (caller frees). Returns NULL if missing.
void *rw_zip_read_entry(const char *zipPath, const char *name, size_t *outLen);

#ifdef __cplusplus
}
#endif
