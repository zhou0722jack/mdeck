/*
 * Wineserver bridge for standard Windows memory resource notifications:
 *   \KernelObjects\LowMemoryCondition
 *   \KernelObjects\HighMemoryCondition
 *
 * Strict thread ownership: ONLY the wineserver thread may touch Wine event
 * objects (init, poll/apply, shutdown). Async iOS callbacks only update
 * atomics in memory_policy_ios.c and wake the loop via ios_wineserver_wake().
 */
#ifndef MADEIRA_WINESERVER_MEMORY_NOTIFY_IOS_H
#define MADEIRA_WINESERVER_MEMORY_NOTIFY_IOS_H

#ifdef __cplusplus
extern "C" {
#endif

struct object;

/* Wineserver-thread-only lifecycle & loop hooks. */
void madeira_memory_notify_server_init(void);
void madeira_memory_notify_server_poll(void);
void madeira_memory_notify_server_shutdown(void);

/* Cross-thread-safe wakeup called from memory_policy_ios.c (never touches Wine state). */
void madeira_memory_notify_wake_server(void);

/* Wineserver-thread-only observable evidence hooks called from event_ios.c. */
int  madeira_memory_notify_match_event(const void *event_obj); /* 1=low, 2=high, 0=other */
void madeira_memory_notify_note_open(int which);
void madeira_memory_notify_note_query(int which);
void madeira_memory_notify_note_bind(int which);
void madeira_memory_notify_note_wait(int which, int begin, unsigned int status);

/* Wineserver-thread-only diagnostic snapshot for host verification. */
struct madeira_mem_notify_obs {
    int applied_state;
    int server_active;
    unsigned long long transitions;
    unsigned long long open_low, open_high;
    unsigned long long query_low, query_high;
    unsigned long long bind_low, bind_high;
    unsigned long long wait_begin_low, wait_begin_high;
    unsigned long long wait_ok_low, wait_ok_high;
    unsigned long long wait_to_low, wait_to_high;
};
void madeira_memory_notify_get_obs(struct madeira_mem_notify_obs *out);

#ifdef __cplusplus
}
#endif

#endif /* MADEIRA_WINESERVER_MEMORY_NOTIFY_IOS_H */
