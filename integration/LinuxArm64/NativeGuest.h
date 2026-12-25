// SPDX-License-Identifier: GPL-3.0-or-later
#ifndef MDECK_NATIVE_GUEST_H
#define MDECK_NATIVE_GUEST_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct NGGuest NGGuest;

typedef enum {
    NG_RUNNING,
    NG_EXITED,
    NG_INVALID_ELF,
    NG_UNSUPPORTED_ELF,
    NG_BAD_SEGMENT,
    NG_BAD_ENTRY,
    NG_NO_MEMORY,
    NG_FETCH_FAULT,
    NG_DATA_FAULT,
    NG_UNSUPPORTED_INSTRUCTION,
    NG_STEP_LIMIT,
    NG_CANCELLED
} NGStatus;

typedef struct {
    NGStatus status;
    uint64_t pc;
    uint64_t steps;
    uint32_t instruction;
    uint32_t last_unknown_syscall;
    int exit_code;
    size_t output_size;
    uint8_t output[4096];
} NGReport;

// Diagnostic subset for trusted, static fixtures. The input may be released after load.
// On failure *out is NULL. Each session has one owner and no global CPU state.
NGStatus ng_load(NGGuest **out, const uint8_t *elf, size_t size, uint64_t step_limit);
typedef enum {
    NG_HELLO, NG_LOOP, NG_WRITE_RX, NG_EXEC_RW, NG_BAD_PTR, NG_UNKNOWN, NG_TLS
} NGSample;
NGStatus ng_load_sample(NGGuest **out, NGSample sample, uint64_t step_limit);
static inline const uint8_t *ng_output(const NGReport *report) { return report->output; }
void ng_free(NGGuest *guest);
const NGReport *ng_report(const NGGuest *guest);

// Run at most 'slice' instructions. The owner may cancel between slices.
NGStatus ng_run(NGGuest *guest, uint32_t slice);
void ng_cancel(NGGuest *guest);

#ifdef __cplusplus
}
#endif
#endif
