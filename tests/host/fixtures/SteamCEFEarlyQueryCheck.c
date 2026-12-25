#include <assert.h>
#include <mach/mach.h>
#include <stdio.h>
#include <string.h>

static unsigned scenario, queries, failures, summaries;
static kern_return_t test_task_info(task_name_t task, task_flavor_t flavor,
                                    task_info_t data, mach_msg_type_number_t *count)
{
    (void)task;
    assert(flavor == TASK_VM_INFO);
    task_vm_info_t info = (task_vm_info_t)data;
    if (scenario == 0) return KERN_INVALID_ARGUMENT;
    info->max_address = 0x8000000000ull;
    if (scenario == 1) *count = TASK_VM_INFO_REV1_COUNT;
    if (scenario == 2) info->max_address = 0;
    if (scenario == 3) info->max_address = 16ull << 30;
    return KERN_SUCCESS;
}

/* Exercise the complete production entry with only task_info replaced. These
 * query failures and the small map must return before any native reservation. */
#define task_info test_task_info
#include "steam_cef_pools.c"
#undef task_info

void madeira_steam_cef_address_failure(const char *run) { (void)run; assert(0); }
void madeira_steam_initial_window_failure(const char *run) { (void)run; assert(0); }

static void capture(const char *message)
{
    if (strstr(message, "task address query")) queries++;
    if (strstr(message, "cannot read task address limit")) failures++;
    if (strstr(message, "prepared=0/4")) summaries++;
    assert(!strstr(message, "phase=hold"));
}

int main(void)
{
    for (scenario = 0; scenario < 4; scenario++)
    {
        assert(madeira_steam_cef_prepare_pools_logged(capture) == 0);
        assert(early_log_callback == NULL);
    }
    assert(queries == 4 && failures == 3 && summaries == 1);
    puts("PASS: early query error, short result, zero limit and small map reach the App log callback");
}
