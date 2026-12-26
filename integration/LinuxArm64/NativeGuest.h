// SPDX-License-Identifier: GPL-3.0-or-later
#ifndef MDECK_NATIVE_GUEST_H
#define MDECK_NATIVE_GUEST_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct NGGuest NGGuest;
typedef struct NGRoot NGRoot;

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
    NG_CANCELLED,
    NG_BAD_STARTUP,
    NG_THREAD_DEADLOCK,
    NG_MISSING_PROGRAM,
    NG_MISSING_INTERPRETER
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
    size_t stderr_size;
    uint8_t stderr_data[4096];
} NGReport;

// Diagnostic subset for trusted, static fixtures. The input may be released after load.
// On failure *out is NULL. Each session has one owner and no global CPU state.
NGStatus ng_load(NGGuest **out, const uint8_t *elf, size_t size, uint64_t step_limit);
// A trusted static Linux executable with a private initial stack and no inherited host environment.
NGStatus ng_load_program(NGGuest **out, const uint8_t *elf, size_t size, uint64_t step_limit,
                         size_t argc, const char *const argv[]);
// Explicit interpreter bytes only. No host path is resolved from PT_INTERP.
NGStatus ng_load_musl(NGGuest **out, const uint8_t *elf, size_t size,
                      const uint8_t *interp, size_t interp_size, uint64_t step_limit,
                      size_t argc, const char *const argv[]);
// argv[0] is an absolute guest path. Keep root and its bytes alive until ng_free.
NGStatus ng_load_root(NGGuest **out, const NGRoot *root, uint64_t step_limit,
                      size_t argc, const char *const argv[]);
typedef enum {
    NG_HELLO, NG_LOOP, NG_WRITE_RX, NG_EXEC_RW, NG_BAD_PTR, NG_UNKNOWN, NG_TLS, NG_P3_IPC,
    NG_P35_IO, NG_P36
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
#include "GuestJIT.h"
#endif
