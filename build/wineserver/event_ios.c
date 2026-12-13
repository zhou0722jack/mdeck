/*
 * iOS wineserver wrapper for upstream wine/server/event.c.
 *
 * Keeps wine/ submodule untouched while recording observable subscription,
 * query, in-process sync bind, and server-side wait evidence strictly for
 * \KernelObjects\LowMemoryCondition and \KernelObjects\HighMemoryCondition.
 */

#include "memory_notify_ios.h"

#define req_open_event           wine_req_open_event
#define req_create_event         wine_req_create_event
#define req_query_event          wine_req_query_event
#define ios_evt_note_wait        wine_ios_evt_note_wait
#define madeira_event_cell_index wine_madeira_event_cell_index

#include "../../wine/server/event.c"

#undef req_open_event
#undef req_create_event
#undef req_query_event
#undef ios_evt_note_wait
#undef madeira_event_cell_index

static void note_mem_event_handle(obj_handle_t handle, int is_open)
{
    unsigned int saved_err;
    struct event *event;
    int which;

    if (!handle || !current || !current->process) return;
    saved_err = get_error();
    event = get_event_obj(current->process, handle, 0);
    if (event) {
        which = madeira_memory_notify_match_event(event);
        release_object(event);
        if (which) {
            if (is_open) madeira_memory_notify_note_open(which);
            else madeira_memory_notify_note_query(which);
        }
    }
    set_error(saved_err);
}

DECL_HANDLER(create_event)
{
    wine_req_create_event(req, reply);
    if (reply->handle) note_mem_event_handle(reply->handle, 1);
}

DECL_HANDLER(open_event)
{
    wine_req_open_event(req, reply);
    if (reply->handle) note_mem_event_handle(reply->handle, 1);
}

DECL_HANDLER(query_event)
{
    wine_req_query_event(req, reply);
    if (!get_error()) note_mem_event_handle(req->handle, 0);
}

void ios_evt_note_wait(struct object *obj, int begin, unsigned int status)
{
    int which = madeira_memory_notify_match_event(obj);
    if (which) madeira_memory_notify_note_wait(which, begin, status);
    wine_ios_evt_note_wait(obj, begin, status);
}

#ifdef WINE_IOS
int madeira_event_cell_index(struct object *obj, int *manual)
{
    int idx = wine_madeira_event_cell_index(obj, manual);
    if (idx >= 0) {
        int which = madeira_memory_notify_match_event(obj);
        if (which) madeira_memory_notify_note_bind(which);
    }
    return idx;
}
#endif
