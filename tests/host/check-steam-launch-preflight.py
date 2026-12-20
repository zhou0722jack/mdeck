#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Check the launch handoffs shared by interactive Steam, direct games and Dock.

The Swift fixtures in check-steam-games, check-steam-workshop, check-frontend
and check-dock-* exercise the file and argument handling behind these calls.
"""
import json
from pathlib import Path
import re

app = Path(__file__).resolve().parents[2] / "app/Madeira"


def read(file):
    return (app / (file + ".swift")).read_text(encoding="utf-8")


def ordered(body, *steps):
    at = 0
    for step in steps:
        found = body.find(step, at)
        if found == -1:
            raise AssertionError(f"missing or out of order: {step}")
        at = found + len(step)


content = read("ContentView")
ordered(content, "private func steamPreflight(", "guard !steamPreflightRunning",
        'MadeiraConfig.flag("MADEIRA_INSTALL_CHECK")', "!installChecked.contains(appID)",
        'appID == 550 && MadeiraConfig.flag("MADEIRA_L4D2_WORKSHOP_SYNC")',
        "Task.detached(", "SteamInstallFiles.installCheck(", "installChecked.insert(appID)",
        "case .short", "library.error = warning", "return", "if workshop",
        "Task.detached(", "L4D2Workshop.sync(", "steamPreflightRunning = false", "resume()")
ordered(content, "private func launchLibraryEntry(", "steamPreflight(game, dock: false",
        "SteamClient.entry(install: !SteamClient.installed, appID: appID)", "steamPreparation.request(")
ordered(content, "private func startDock(", "steamPreflight(game, dock: true", "SteamInstallFiles.betaKey(",
        "SteamDirectStart.choose(", "branch: branch", "SteamDirectStart.dockFallbackIndex(",
        "MadeiraDock.configure(", "DockStartProgram.apply(", "DockInstallers.prepare(")
ordered(content, "private func startLibraryEntry(", "let savedArguments = entry.arguments",
        "SteamRuntimeFiles.isPinnedClient(", 'entry.arguments = "-nobootstrapperupdate ',
        "entry.configureLaunch()", "entry.arguments = savedArguments", "library.begin(")
ordered(content, "ExternalDrives.prepareForWine(", "self.startWineserver()", "private func startWineserver()",
        "wineserver_is_running() == 0", "SteamRuntimeFiles.syncPinCfg(", "MADEIRA_STEAM_PIN_CLIENT",
        "MadeiraDock.syncUpdateHold(", 'flag("MADEIRA_STEAM_UPDATE_HOLD", fallback: false)',
        "wineserver_start(winePrefixPath)")
ordered(read("SteamDownloadBackground"), "task.expirationHandler =", "self.continued === task",
        "self.finishContinued(success: false)", "guard self.isBackground, self.activeDownload?() == true",
        "MADEIRA_BG_EXPIRY_FALLBACK", "self.beginGrace()", "self.graceTask != nil", "return", "self.pauseDownloads?()")
strings = json.loads((app / "Localizable.xcstrings").read_text(encoding="utf-8"))["strings"]
warning = re.search(r'LF\("(%@ may be missing files[^"]+)"', content).group(1)
for key in [warning, "Wine's own DirectX is used"]:
    translated = strings[key]["localizations"]["zh-Hans"]["stringUnit"]["value"]
    assert translated != key and translated.count("%@") == key.count("%@")
print("PASS: Steam preflight, client pinning, update hold, Dock handoff, download expiry and localization")
