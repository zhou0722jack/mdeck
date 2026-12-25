// SPDX-License-Identifier: GPL-3.0-or-later
#ifndef MDECK_GUEST_OVERLAY_H
#define MDECK_GUEST_OVERLAY_H

#include "NativeGuest.h"

#ifdef __cplusplus
extern "C" {
#endif

// Save the private writable tree as an owned buffer. The host owns storage
// and frees the result with free(). Guest paths never become host paths.
int ng_overlay_export(const NGGuest *guest, uint8_t **out, size_t *size);
// Restore before running a new session against the same immutable root image.
int ng_overlay_import(NGGuest *guest, const uint8_t *bytes, size_t size);

#ifdef __cplusplus
}
#endif
#endif
