#pragma once
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

void madeira_config_ready(void);
void madeira_config_export(const char *name, const char *value);
void madeira_config_end(void);

typedef enum {
    MADEIRA_GRAPHICS_PROFILE_NONE = 0,
    MADEIRA_GRAPHICS_PROFILE_STEAM_BASE,
    MADEIRA_GRAPHICS_PROFILE_GAME,
} MadeiraGraphicsProfileSource;

typedef struct {
    // -1 inherits configuration, 0 is an explicit Off.
    int vrr_entry, fg_entry;
    int vrr_profile_source, fg_profile_source;
} MadeiraGraphicsLaunch;

typedef void (^MadeiraGraphicsResolved)(int vrr, int fg);
// Start Wine on a background thread after wineserver is running.
// The optional resolution callback runs on that thread before the guest starts.
// Returns 0 on success, -1 on error.
int wine_process_start(const char *prefix_path, MadeiraGraphicsLaunch graphics,
                       MadeiraGraphicsResolved resolved);

// Build 153: explicit session route state for background Steam client swap priority.
// Active only when mdeck library launches a game through SteamClient.entry with a
// valid steamClientAppID. Cleared on session exit, launch failure, retry, and reentry.
void wine_steam_launcher_session_configure(int active, uint32_t app_id, const char *client_windows_dir);
void wine_steam_launcher_session_clear(void);

/* Guest stdin. -1 until the pipe is enabled via Documents/madeira-stdin.txt. */
extern int madeira_stdin_master;
int  madeira_stdin_is_open(void);
long madeira_stdin_write(const void *buf, unsigned long len);
void madeira_stdin_close(void);

/* Guest stdout. Closed until Documents/madeira-stdout.txt enables the
 * pipe; with it, the guest's stdout is separated from the runtime's log.
 *
 * Deliberately a function rather than the extern global the stdin half also
 * avoids: Swift 6 rejects a C global `var` as shared mutable state, so the
 * global stays internal to the .m and callers ask through here. Read returns
 * bytes read, 0 at EOF, or -1 with errno EAGAIN when nothing is pending. */
int  madeira_stdout_is_open(void);
long madeira_stdout_read(void *buf, unsigned long len);

// Check if Wine process is running
int wine_process_is_running(void);
/* Quit game was asked: a launcher session stops waiting for its game 10 s later (quit-ends-children). */
void wine_session_quit_asked(void);

/* How the last guest program ended. Only meaningful once
 * wine_process_is_running() returns 0. */
int wine_process_exit_code(void);

// Session exit report (the library front end). ntdll calls
// wine_launched_process_did_exit() when the program the app launched (the
// session's initial process) exits; other processes are not reported.
// Returns 1 and fills *status when that program ended with an NTSTATUS error
// (0xC...) since the last reset.
void wine_launched_process_did_exit(int status);
int wine_crash_exit_status(uint32_t *status);
// madeira-log-trail: the same program's exit status, any value (0 included); 1 when it ended.
int wine_launched_exit_code(uint32_t *status);
// Forget the recorded status (and the Steam request below); called when a session begins.
void wine_exit_status_reset(void);
void madeira_respawn_guard_reset(void);
int madeira_respawn_guard_image(char *buf, int len);
// A game in a Madeira Dock session asked Steam to start another game
// (steam://run/<App ID>). ntdll calls wine_steam_run_requested(); returns 1
// and fills *appid when one was asked since the last reset.
void wine_steam_run_requested(unsigned int appid);
int wine_steam_run_request(uint32_t *appid);
// A game asked Windows to open a web page (winebrowser.exe <address>); ntdll calls
// wine_open_link_requested() with the http(s) address and the app opens it in Safari.
void wine_open_link_requested(const char *url);
// The session's own program ended while a steam.exe it started still ran (a Steam
// game started without Madeira Dock); 1 since the last reset.
int wine_handed_to_steam(void);

// Steam S0 net-test VPN gate: write C:\madeira-continue.flag into the
// prefix's drive_c so the paused winhttp-test.exe resumes to the Steam
// stage. Called by the "Continue Net Test" UI button after the user has
// detached the JIT debugger and switched VPNs. Returns 0 on success.
int madeira_write_continue_flag(void);

// Extract the bundled prefix template if the prefix is new (idempotent).
// Madeira Dock's component setup calls it before writing Steam's registry keys.
void madeira_seed_prefix_if_needed(const char *prefix_path);

#ifdef __cplusplus
}
#endif
