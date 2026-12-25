// SPDX-License-Identifier: GPL-3.0-or-later
#include "RootImage.h"
#include <stdlib.h>
#include <string.h>

enum {
    MAX_ENTRIES = 100000, MAX_IMAGE = 512 << 20, MAX_FILE = 128 << 20,
    PATH_BYTES = 4096, NAME_BYTES = 255, MAX_LINKS = 40,
    TYPE = 0170000, REGULAR = 0100000, DIRECTORY = 0040000, LINK = 0120000
};

typedef struct {
    NGRootEntry entry;
    int first, last, next;
} Node;

struct NGRoot {
    int count;
    Node nodes[];
};

static uint32_t le32(const uint8_t *p) {
    return (uint32_t)p[0] | (uint32_t)p[1] << 8 | (uint32_t)p[2] << 16 | (uint32_t)p[3] << 24;
}

static bool valid_text(const uint8_t *p, size_t n) {
    size_t start = 0;
    for (size_t i = 0; i < n;) {
        uint8_t c = p[i++];
        if (!c || c == '\\') return false;
        if (c == '/') {
            if (i - 1 - start > NAME_BYTES) return false;
            start = i;
        }
        if (c < 0x80) continue;
        if (c < 0xc2 || c > 0xf4) return false;
        size_t more = c < 0xe0 ? 1 : c < 0xf0 ? 2 : 3;
        if (more > n - i) return false;
        // Reject overlong encodings, surrogate code points and values above U+10FFFF.
        if ((c == 0xe0 && p[i] < 0xa0) || (c == 0xed && p[i] > 0x9f) ||
            (c == 0xf0 && p[i] < 0x90) || (c == 0xf4 && p[i] > 0x8f)) return false;
        for (size_t j = 0; j < more; ++j)
            if ((p[i++] & 0xc0) != 0x80) return false;
    }
    return n - start <= NAME_BYTES;
}

const NGRootEntry *ng_root_entry(const NGRoot *root, int id) {
    return root && id >= 0 && id <= root->count ? &root->nodes[id].entry : NULL;
}

int ng_root_child(const NGRoot *root, int parent, int after) {
    const NGRootEntry *dir = ng_root_entry(root, parent);
    if (!dir) return -9;
    if ((dir->mode & TYPE) != DIRECTORY) return -20;
    if (!after) return root->nodes[parent].first;
    const NGRootEntry *prev = ng_root_entry(root, after);
    if (!prev || prev->parent != parent) return -22;
    return root->nodes[after].next;
}

static int find(const NGRoot *root, const char *path) {
    int lo = 1, hi = root->count;
    while (lo <= hi) {
        int mid = (lo + hi) / 2;
        int cmp = strcmp(path, root->nodes[mid].entry.path);
        if (!cmp) return mid;
        if (cmp < 0) hi = mid - 1;
        else lo = mid + 1;
    }
    return -2;
}

void ng_root_close(NGRoot *root) {
    if (!root) return;
    for (int i = 1; i <= root->count; ++i) free((void *)root->nodes[i].entry.path);
    free(root);
}

// A sorted entry's entire parent chain must already have been validated.
static int append(NGRoot *root, char *path, uint32_t mode, const uint8_t *data, size_t size) {
    if (path[0] != '/' || strcmp(root->nodes[root->count].entry.path, path) >= 0)
        return -22;
    char *sep = strrchr(path, '/');
    const char *name = sep + 1;
    if (!*name || !strcmp(name, ".") || !strcmp(name, ".."))
        return -22;
    int parent = 0;
    if (sep != path) {
        *sep = 0;
        parent = find(root, path);
        *sep = '/';
        if (parent < 0 || (root->nodes[parent].entry.mode & TYPE) != DIRECTORY) return -22;
    }
    int id = ++root->count;
    root->nodes[id].entry = (NGRootEntry){path, data, size, mode, parent};
    Node *dir = &root->nodes[parent];
    if (!dir->first) dir->first = id;
    else root->nodes[dir->last].next = id;
    dir->last = id;
    return 0;
}

int ng_root_open(NGRoot **out, const uint8_t *bytes, size_t size) {
    if (!out) return -22;
    *out = NULL;
    if (!bytes || size < 12 || size > MAX_IMAGE || memcmp(bytes, "NGFS0001", 8)) return -22;
    uint32_t count = le32(bytes + 8);
    if (count > MAX_ENTRIES || count > (size - 12) / 18) return -22;
    NGRoot *root = calloc(1, sizeof *root + (count + 1) * sizeof(Node));
    if (!root) return -12;
    root->nodes[0].entry = (NGRootEntry){"/", NULL, 0, DIRECTORY | 0555, 0};
    size_t pos = 12;
    for (uint32_t i = 0; i < count; ++i) {
        if (size - pos < 16) goto invalid;
        uint32_t len = le32(bytes + pos), mode = le32(bytes + pos + 4);
        uint64_t n = le32(bytes + pos + 8) | (uint64_t)le32(bytes + pos + 12) << 32;
        pos += 16;
        if (len < 2 || len >= PATH_BYTES || len > size - pos ||
            n > MAX_FILE || n > size - pos - len || !valid_text(bytes + pos, len)) goto invalid;
        const uint8_t *data = bytes + pos + len;
        if (mode & ~(TYPE | 0777u)) goto invalid;
        switch (mode & TYPE) {
            case REGULAR: break;
            case DIRECTORY: if (n) goto invalid; break;
            case LINK:
                if (!n || n >= PATH_BYTES || !valid_text(data, (size_t)n)) goto invalid;
                break;
            default: goto invalid;
        }
        char *path = malloc(len + 1);
        if (!path) {
            ng_root_close(root);
            return -12;
        }
        memcpy(path, bytes + pos, len);
        path[len] = 0;
        if (append(root, path, mode, data, (size_t)n)) {
            free(path);
            goto invalid;
        }
        pos += len + (size_t)n;
    }
    if (pos != size) goto invalid;
    *out = root;
    return 0;
invalid:
    ng_root_close(root);
    return -22;
}

int ng_root_resolve(const NGRoot *root, int cwd, const char *path, bool follow) {
    if (!root || !path) return -22;
    if (!*path) return -2;
    int current = path[0] == '/' ? 0 : cwd;
    if (!ng_root_entry(root, current)) return -9;
    char pending[PATH_BYTES], full[PATH_BYTES];
    size_t len = strlen(path);
    if (len >= sizeof pending) return -36;
    memcpy(pending, path, len + 1);
    const char *p = pending;
    unsigned links = 0;
    while (*p) {
        const NGRootEntry *dir = &root->nodes[current].entry;
        if ((dir->mode & TYPE) != DIRECTORY) return -20;
        while (*p == '/') ++p;
        if (!*p) break;
        const char *part = p;
        size_t n = strcspn(part, "/");
        p += n;
        if (n == 1 && *part == '.') continue;
        if (n == 2 && !memcmp(part, "..", 2)) {
            current = dir->parent;
            continue;
        }
        size_t prefix = current ? strlen(dir->path) : 0;
        if (n > NAME_BYTES || prefix + 1 + n >= sizeof full) return -36;
        memcpy(full, dir->path, prefix);
        full[prefix] = '/';
        memcpy(full + prefix + 1, part, n);
        full[prefix + 1 + n] = 0;
        int id = find(root, full);
        if (id < 0) return id;
        const NGRootEntry *entry = &root->nodes[id].entry;
        if ((entry->mode & TYPE) == LINK && (follow || *p)) {
            if (++links > MAX_LINKS) return -40;
            size_t tail = strlen(p);
            if (entry->size + tail >= sizeof pending) return -36;
            memmove(pending + entry->size, p, tail + 1);
            memcpy(pending, entry->data, entry->size);
            if (*pending == '/') current = 0;
            p = pending;
        } else current = id;
    }
    return current;
}
