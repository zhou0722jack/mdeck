#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""Production lifecycle and actual download pipeline with isolated defaults and fake transports."""
from pathlib import Path
import subprocess
import sys
import os

root = Path(__file__).resolve().parents[2]
source = (root / 'app/Madeira/SteamOwnedLibrary.swift').read_text()
games = (root / 'app/Madeira/SteamGames.swift').read_text()


def block(text, header):
    start = text.index(header)
    opening = text.index('{', start)
    depth, end = 1, opening + 1
    while depth:
        depth += (text[end] == '{') - (text[end] == '}')
        end += 1
    return text[start:end]


app = root / 'app/Madeira'
for screen in ('SteamGames', 'LibraryGridPage', 'DeckSteamCatalog', 'Library'):
    text = (app / (screen + '.swift')).read_text()
    assert 'steam.reconcileSession()' in text and 'refreshAfterForeground' not in text, screen
for signature in ('    func start()', '    func reconcileSession()', '    func sessionChanged(active running: Bool)'):
    code = block(source, signature)
    assert not any(action in code for action in ('refreshLibrary(', 'refreshPlaytime(', 'auditCloudSaves(', 'session.ensureConnected('))
assert 'refreshIfStale' not in source
assert 'Task { await steam.syncCloud(' in games and '.task { await steam.syncCloud' not in games
assert 'await steam.refreshBranches(' in games and '.task(id: appID) { await steam.refreshBranches' not in games
assert 'allowNetwork: Bool = false' in source and 'guard allowNetwork' in block(source, '    func launchOptions(')
art = (app / 'LibraryCoverCache.swift').read_text()
assert 'online: Bool = false' in art and 'guard job.allowNetwork' in block(art, '    private func needsNetwork(')
assert 'online: true' not in block(art, '    func prefetchAhead(')
assert 'URLCache.shared.cachedResponse' in art
assert 'await model.refresh(appID)' not in '\n'.join(line for line in (app/'SteamWorkshop.swift').read_text().splitlines() if '.task(' in line)
assert 'allowNetwork: true' in (app/'ContentView.swift').read_text()
assert 'loadCaches()' in block(source, '    func start()')
assert 'LibraryCoverCache.shared.refreshMissingArtwork()' in block(source, '    func refreshLibrary(interactive:')
print('PASS: regular and Deck lifecycle, cover prefetch, game details and explicit controls')
# Same synthetic production pipeline as the full host run, with the startup/retry phase selected.
run = subprocess.run([sys.executable, str(root / 'tests/host/check-steam-library.py')],
                     cwd=root, env=dict(os.environ, MADEIRA_DEMAND_ONLY='1'), capture_output=True, text=True)
if run.returncode:
    print(run.stdout[-4800:], run.stderr[-2400:])
    sys.exit(run.returncode)
assert 'PASS: demand phase' in run.stdout
print(run.stdout.split('PASS: Swift phase "units" ran clean under AddressSanitizer')[-1])
print('check-steam-library-retry: PASS')
