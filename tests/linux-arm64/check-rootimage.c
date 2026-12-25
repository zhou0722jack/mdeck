// SPDX-License-Identifier: GPL-3.0-or-later
#include "RootImage.h"
#include <assert.h>
#include <stdio.h>
#include <string.h>

enum { DIR_MODE = 0040755, FILE_MODE = 0100644, LINK_MODE = 0120777 };

static void put(uint8_t *dst, uint64_t value, unsigned n) {
    for (unsigned i = 0; i < n; ++i) dst[i] = (uint8_t)(value >> (8 * i));
}

static size_t add(uint8_t *p, const char *path, uint32_t mode, const char *data) {
    size_t len = strlen(path), size = strlen(data);
    put(p, len, 4);
    put(p + 4, mode, 4);
    put(p + 8, size, 8);
    memcpy(p + 16, path, len);
    memcpy(p + 16 + len, data, size);
    return 16 + len + size;
}

static void reject(const uint8_t *p, size_t size) {
    NGRoot *root = NULL;
    assert(ng_root_open(&root, p, size) < 0 && !root);
}

static void malformed(void) {
    uint8_t buf[1024] = "NGFS0001";
    put(buf + 8, 1, 4);
    const char *bad[] = {"/", "bad", "/a/b", "/.", "/..", "//a", "/a/", "/a\\b",
                         "/\xc0\x80", "/\xed\xa0\x80", "/\xe0\x88\x80", "/\xf4\x90\x80\x80",
                         "/\xff", "/\x80", "/\xf0\x9b"};
    for (size_t i = 0; i < sizeof bad / sizeof bad[0]; ++i)
        reject(buf, 12 + add(buf + 12, bad[i], FILE_MODE, ""));
    reject(buf, 12 + add(buf + 12, "/a", LINK_MODE, ""));
    reject(buf, 12 + add(buf + 12, "/a", LINK_MODE, "\xc2"));
    reject(buf, 12 + add(buf + 12, "/a", DIR_MODE, "x"));
    reject(buf, 12 + add(buf + 12, "/a", 0020600, ""));
    char long_name[257];
    memset(long_name, 'a', 256);
    long_name[256] = 0;
    reject(buf, 12 + add(buf + 12, "/a", LINK_MODE, long_name));
    size_t n = 12 + add(buf + 12, "/a", FILE_MODE, "x");
    put(buf + 8, 2, 4);
    reject(buf, n + add(buf + n, "/a/b", FILE_MODE, ""));
    reject(buf, n + add(buf + n, "/a", FILE_MODE, ""));
    reject(buf, n + add(buf + n, "/A", FILE_MODE, ""));
    put(buf + 8, 1, 4);
    put(buf + 20, UINT64_MAX, 8);
    reject(buf, n);
    put(buf + 20, 1, 8);
    put(buf + 12, UINT32_MAX, 4);
    reject(buf, n);
    put(buf + 8, UINT32_MAX, 4);
    reject(buf, n);
}

int main(void) {
    uint8_t buf[1024] = "xNGFS0001";
    uint8_t *p = buf + 1;
    NGRoot *root = NULL;
    assert(!ng_root_open(&root, p, 12));
    assert(ng_root_child(root, 0, 0) == 0);
    ng_root_close(root);
    size_t n = 12;
    put(p + 8, 10, 4);
    n += add(p + n, "/bin", LINK_MODE, "usr/bin");
    n += add(p + n, "/dangling", LINK_MODE, "/absent");
    n += add(p + n, "/etc", DIR_MODE, "");
    n += add(p + n, "/etc-name", FILE_MODE, "sibling before nested path");
    n += add(p + n, "/etc/tool", LINK_MODE, "../bin/tool");
    n += add(p + n, "/loop", LINK_MODE, "/loop");
    n += add(p + n, "/usr", DIR_MODE, "");
    n += add(p + n, "/usr/bin", DIR_MODE, "");
    n += add(p + n, "/usr/bin/tool", FILE_MODE, "abc");
    n += add(p + n, "/\xe6\xb5\x8b", LINK_MODE, "/etc/tool");
    for (size_t len = 0; len < n; ++len) reject(p, len);
    reject(p, n + 1);
    assert(!ng_root_open(&root, p, n));
    assert(!ng_root_entry(root, -1) && !ng_root_entry(root, 11));
    assert(ng_root_entry(root, 0)->parent == 0);
    assert(ng_root_resolve(root, -1, "/../../", true) == 0);
    assert(ng_root_resolve(root, 0, "/bin", false) == 1);
    assert(ng_root_resolve(root, 0, "/bin/", false) == 8);
    assert(ng_root_resolve(root, 0, "/bin/..", true) == 7);
    assert(ng_root_resolve(root, 3, "tool", false) == 5);
    assert(ng_root_resolve(root, 3, "tool", true) == 9);
    assert(ng_root_resolve(root, 7, "./bin//tool", false) == 9);
    assert(ng_root_resolve(root, 3, "../\xe6\xb5\x8b", true) == 9);
    assert(ng_root_resolve(root, 0, "/loop", true) == -40);
    assert(ng_root_resolve(root, 0, "/dangling", true) == -2);
    assert(ng_root_resolve(root, 0, "/bin/tool/", false) == -20);
    assert(ng_root_resolve(root, 9, "..", true) == -20);
    assert(ng_root_resolve(root, 0, "", false) == -2);
    assert(ng_root_resolve(root, 11, "bin", true) == -9);
    const NGRootEntry *file = ng_root_entry(root, 9);
    assert(file->mode == FILE_MODE && file->size == 3 && file->parent == 8);
    assert(!strcmp(file->path, "/usr/bin/tool") && !memcmp(file->data, "abc", 3));
    assert(file->data >= p && file->data < p + n);
    assert(ng_root_child(root, 0, 4) == 6);
    assert(ng_root_child(root, 0, 5) == -22);
    assert(ng_root_child(root, 9, 0) == -20);
    assert(ng_root_child(root, 3, 0) == 5 && ng_root_child(root, 3, 5) == 0);
    ng_root_close(root);
    malformed();
    puts("PASS: NGFS image bounds, directory index, rooted paths and symbolic links");
    return 0;
}
