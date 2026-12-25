#pragma once
#include <stdint.h>

/* Events are counters, not a per-frame trace. The token comes from the
 * verified layer at setup time, never from the current session at completion. */
enum cs2_fg_event {
    CS2_SETUP, CS2_SETUP_FAILED, CS2_RELEASE_MEMORY, CS2_RELEASE_IDLE,
    CS2_RELEASE_MODE, CS2_REPLACE, CS2_TEXTURE_NIL, CS2_METAL_ERROR
};
#ifdef __OBJC__
@class CAMetalLayer;
uint64_t cs2_diag_token(CAMetalLayer *layer);
#endif
void cs2_diag_fg(uint64_t token, enum cs2_fg_event event, unsigned epoch, int detail);
void cs2_diag_pressure(int level);
