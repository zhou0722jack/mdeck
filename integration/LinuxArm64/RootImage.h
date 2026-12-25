// SPDX-License-Identifier: GPL-3.0-or-later
#ifndef MDECK_ROOT_IMAGE_H
#define MDECK_ROOT_IMAGE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct NGRoot NGRoot;
typedef struct NGRootEntry {
    const char *path;
    const uint8_t *data;
    size_t size;
    uint32_t mode;
    int parent;
} NGRootEntry;

// Keep the image bytes alive and immutable until all guests are freed and
// ng_root_close is called. Paths are NUL-terminated; payloads are byte spans.
int ng_root_open(NGRoot **out, const uint8_t *bytes, size_t size);
void ng_root_close(NGRoot *root);

// Node 0 is '/'. Errors are negative Linux errno values. Only a final symlink
// without a trailing slash can be inspected without following its target.
int ng_root_resolve(const NGRoot *root, int cwd, const char *path, bool follow);
const NGRootEntry *ng_root_entry(const NGRoot *root, int id);
// Pass 0 for the first child, then the last returned ID. Zero indicates EOF.
int ng_root_child(const NGRoot *root, int parent, int after);

#ifdef __cplusplus
}
#endif
#endif
