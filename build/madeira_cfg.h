/* madeira_cfg.h -- ONE configuration file for every runtime switch (ml1095).
 *
 *   Documents/madeira.cfg
 *     # comments start with #
 *     key = value            (whitespace around key and value is trimmed;
 *                             the value runs to the end of the line, so it
 *                             may itself contain '='; the last line wins)
 *
 * Keys are the old per-file names without the "madeira-" prefix and ".txt"
 * suffix: swap-mb, vram-mb, pool, totalphys, inproc-sync, wx, ...
 * Environment exports are "env.NAME = value" (see madeira_cfg_env_export).
 * A library game's own lines ($MADEIRA_CFG_GAME, same syntax) are read after
 * madeira.cfg, so its keys win (madeira_cfg_get).
 *
 * Header-only and dependency-free on purpose: it is included from six
 * separately built libraries (ntdll unix, wineserver, madsync, the winemetal
 * bridge, the shader converter, the app) that share no link step. Each call
 * re-reads the file; every caller runs once at start-up and caches its own
 * answer, and a file this small costs nothing.
 *
 * Only the flat preamble is global. The app flattens a selected profile
 * into a temporary launch file. Legacy switch files are never read. */
#ifndef MADEIRA_CFG_H
#define MADEIRA_CFG_H

#include <fcntl.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define MADEIRA_CFG_FILE "madeira.cfg"
#include <stdio.h>

static void madeira_cfg__trim(char *s)
{
    size_t n = strlen(s), i = 0;
    while (n && (s[n - 1] == ' ' || s[n - 1] == '\t' || s[n - 1] == '\r' || s[n - 1] == '\n')) s[--n] = '\0';
    while (s[i] == ' ' || s[i] == '\t') i++;
    if (i) memmove(s, s + i, n - i + 1);
}

/* Directory that holds the configuration: $MADEIRA_DOCS_DIR, else the app
 * container's Documents from $CFFIXED_USER_HOME, else $HOME/Documents.
 *
 * The in-app wineserver thread sets HOME to the Wine prefix (Documents/wine)
 * before it creates its first object. A reader that runs inside the server in
 * that window (madsync's inproc-sync switch is read there and kept for the
 * whole app run) used to look for Documents/wine/Documents/madeira.cfg, find
 * nothing and return the default. The app now exports MADEIRA_DOCS_DIR before
 * main() (WineProcessBridge.m); CFFIXED_USER_HOME is the sandbox home the
 * system sets and nothing in the app rewrites it, so it is a second,
 * independent anchor. MADEIRA_CFG_EARLY_DOCS=0 restores the old lookup. */
static int madeira_cfg__early_docs_enabled(void)
{
    const char *k = getenv("MADEIRA_CFG_EARLY_DOCS");
    return !(k && (!strcmp(k, "0") || !strcmp(k, "off") || !strcmp(k, "no")));
}

/* Which rule chose the directory, for logging: "env", "container", "home" or "none". */
static const char *madeira_cfg_dir_source(void)
{
    const char *v = getenv("MADEIRA_DOCS_DIR");
    if (v && *v) return "env";
    v = getenv("CFFIXED_USER_HOME");
    if (v && *v && madeira_cfg__early_docs_enabled()) return "container";
    v = getenv("HOME");
    return (v && *v) ? "home" : "none";
}

static int madeira_cfg__dir(char *out, size_t cap)
{
    const char *docs = getenv("MADEIRA_DOCS_DIR");
    if (docs && *docs) { if (strlen(docs) >= cap) return 0; strcpy(out, docs); return 1; }
    docs = getenv("CFFIXED_USER_HOME");
    if (docs && *docs && madeira_cfg__early_docs_enabled() && strlen(docs) + 11 < cap)
    {
        strcpy(out, docs); strcat(out, "/Documents");
        return 1;
    }
    docs = getenv("HOME");
    if (!docs || !*docs || strlen(docs) + 11 >= cap) return 0;
    strcpy(out, docs); strcat(out, "/Documents");
    return 1;
}

/* 1 = madeira.cfg exists (legacy files are then ignored). */
static int madeira_cfg_present(void)
{
    char path[1024];
    if (!madeira_cfg__dir(path, sizeof path - 32)) return 0;
    strcat(path, "/" MADEIRA_CFG_FILE);
    return access(path, R_OK) == 0;
}

/* Read complete lines, not a fixed prefix of an increasingly large library. */
static int madeira_cfg__scan(const char *path, const char *key, char *out, size_t cap)
{
    FILE *file = fopen(path, "r");
    char *buf = NULL;
    size_t n = 0;
    int found = 0, first = 1;
    if (!file) return 0;
    while (getline(&buf, &n, file) >= 0)
    {
        char *line = buf, *eq;
        if (first && !strncmp(line, "\xef\xbb\xbf", 3)) line += 3;
        first = 0;
        madeira_cfg__trim(line);
        if (*line == '[') break;
        if (!*line || *line == '#') continue;
        eq = strchr(line, '=');
        if (!eq) continue;
        *eq = 0;
        madeira_cfg__trim(line);
        if (strcmp(line, key)) continue;
        madeira_cfg__trim(eq + 1);
        if (cap) { strncpy(out, eq + 1, cap - 1); out[cap - 1] = 0; }
        found = 1;
    }
    free(buf);
    fclose(file);
    return found;
}

static int madeira_cfg_get(const char *key, char *out, size_t cap)
{
    char path[1024];
    const char *game = getenv("MADEIRA_CFG_GAME");
    if (cap) out[0] = 0;
    if (game && *game && madeira_cfg__scan(game, key, out, cap)) return 1;
    if (!madeira_cfg__dir(path, sizeof path - 64)) return 0;
    strcat(path, "/" MADEIRA_CFG_FILE);
    return madeira_cfg__scan(path, key, out, cap);
}

/* Convenience: the value as an integer, or `dflt` when unset or not a number. */
static long long madeira_cfg_int(const char *key, long long dflt)
{
    char v[64], *end;
    long long r;
    if (!madeira_cfg_get(key, v, sizeof v) || !v[0]) return dflt;
    r = strtoll(v, &end, 0);
    return end == v ? dflt : r;
}

/* 1 when the key is set to "1"/"on"/"true"/"yes", 0 when set to anything else,
 * `dflt` when unset. */
static int madeira_cfg_bool(const char *key, int dflt)
{
    char v[32];
    if (!madeira_cfg_get(key, v, sizeof v)) return dflt;
    return (!strcmp(v, "1") || !strcmp(v, "on") || !strcmp(v, "true") || !strcmp(v, "yes")) ? 1 : 0;
}

/* The synchronisation engine madeira.cfg selects (Settings > Sync engine). Madsync
 * only when inproc-sync is on; otherwise env.MADEIRA_FASTSYNC decides (the values
 * Wine treats as on: fastsync; anything else: Wine's own sync). With neither key
 * set it is fastsync, the default. inproc-sync = 0 without env.MADEIRA_FASTSYNC
 * stays Wine's own sync, which is what that choice wrote while madsync was the
 * default. The app mirrors this in SyncEngine.current (Library.swift). */
#define MADEIRA_SYNC_MADSYNC  0
#define MADEIRA_SYNC_FASTSYNC 1
#define MADEIRA_SYNC_WINE     2
static int madeira_cfg_sync_engine(void)
{
    char v[32];
    int inproc = madeira_cfg_get("inproc-sync", v, sizeof v);
    if (inproc && madeira_cfg_bool("inproc-sync", 0)) return MADEIRA_SYNC_MADSYNC;
    if (madeira_cfg_get("env.MADEIRA_FASTSYNC", v, sizeof v))
        return (!strcmp(v, "1") || !strcmp(v, "on") || !strcmp(v, "yes") || !strcmp(v, "auto") || !strcmp(v, "cells"))
               ? MADEIRA_SYNC_FASTSYNC : MADEIRA_SYNC_WINE;
    return inproc ? MADEIRA_SYNC_WINE : MADEIRA_SYNC_FASTSYNC;
}

#endif /* MADEIRA_CFG_H */
