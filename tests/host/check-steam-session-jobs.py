#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright 2026 125hz
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""Host check for SteamSession's pending jobs; never contacts Steam.

Each request (callServiceMethod, sendAndWait, sendAndWaitPICS) parks a
CheckedContinuation in a dictionary. Whoever removes it from the dictionary
resumes it, exactly once: the response, the timeout, disconnect() or a failed
send. A second resume traps the app.

This builds the production SteamSession.swift with a stand-in SteamConnection
whose send() parks until the check releases it and then fails, the way a write
fails on a socket that is closing. For each request the check runs the order
that crashed the app: the send is in flight, disconnect() fails the request,
then the send fails too.
"""
from pathlib import Path
import os
import shutil
import subprocess
import sys
import tempfile

root = Path(__file__).resolve().parents[2]
steam = root / 'app/Madeira/SwiftSteam'
SWIFTC = os.environ.get('SWIFTC') or shutil.which('swiftc') or str(Path.home() / '.local/share/swiftly/bin/swiftc')
failures = 0


def require(condition, label):
    global failures
    print(('PASS: ' if condition else 'FAIL: ') + label)
    if not condition:
        failures += 1


# The gzip helper at the end of the file needs Apple's Compression; no job path uses it.
ref = os.environ.get("MADEIRA_REFERENCE")
core = steam
if ref:
    assert subprocess.check_output(['git', '-C', ref, 'rev-parse', 'HEAD'], text=True).strip() == 'fbad430410b4075192166172447c859714726de9'
    core = Path(ref).resolve() / 'app/Madeira/SwiftSteam'
session = (core / 'Core/SteamSession.swift').read_text()
session = 'import Observation\n' + session[:session.index('// MARK: - Data Extensions')]

# Shorten only wall-clock delays in this isolated harness.
session = session.replace('20_000_000_000', '600_000_000').replace('65_000_000_000', '1_800_000_000')
stubs = r'''
import Foundation
enum SteamLog {
    static func trace(_ m: @autoclosure () -> String) {
        precondition(!m().contains("private-response-text"))
    }
    static func event(_ m: String) { precondition(!m.contains("private-response-text")) }
}
enum SteamDevice { static let name = "host" }
enum SteamSignIn { static func credentialsForDock() -> (accountName: String, refreshToken: String)? { ("fixture", "dummy") } }
actor CMServerList {}
extension Data { func gunzip(expectedSize: Int = 0) -> Data? { nil } }

/// Stand-in for the WebSocket. send() parks until release(), then fails.
actor SteamConnection {
    nonisolated(unsafe) static var last: SteamConnection?
    private var parked: CheckedContinuation<Void, Never>?
    nonisolated(unsafe) static var reconnectFailures = 0
    nonisolated(unsafe) static var reject = false
    nonisolated(unsafe) static var slow = false
    nonisolated(unsafe) static var connects = 0
    var picsParts: [UInt8] = [1]
    func setParts(_ parts: [UInt8]) { picsParts = parts }
    var park = false
    func blockWrites() { park = true }
    init() { Self.last = self }
    var isConnected: Bool { true }
    var isSending: Bool { parked != nil }
    var incoming: ((Data) -> Void)?
    var dropped: ((Error?) -> Void)?
    var logins = 0, sends = 0
    var delayed = [Data]()
    func deliver() { for message in delayed { incoming?(message) }; delayed = [] }
    func setMessageHandler(_ handler: @escaping (Data) -> Void) { incoming = handler }
    func authenticate(_ id: UInt64 = 9) {
        incoming?(SteamMessageCodec.encodeClientMessage(eMsg: .clientLogonResponse, body: Data([8, 1]), steamID: id, sessionID: 4))
    }
    func lose() { dropped?(SteamError.disconnected) }
    func setDisconnectHandler(_ handler: @escaping (Error?) -> Void) { dropped = handler }
    func connect() async throws {
        Self.connects += 1
        if Self.slow { try await Task.sleep(nanoseconds: 10_000_000_000) }
        if Self.reject {
            Self.reconnectFailures += 1
            throw SteamError.noServersAvailable
        }
    }
    func reconnect() async throws {}
    func disconnect() {}
    func send(_ data: Data) async throws {
        let msg = try SteamMessageCodec.decode(data)
        if msg.eMsg == .clientLogon { logins += 1; return }
        if msg.eMsg == .clientHello || msg.eMsg == .clientLogOff { return }
        sends += 1
        if !park {
            if msg.eMsg == .serviceMethodCallFromClient {
                var header = CMsgProtoBufHeader()
                header.jobidTarget = msg.header.jobidSource
                #if BUILD144
                if msg.header.targetJobName == SteamServiceMethod.steamPipeServers.rawValue {
                    header.targetJobName = msg.header.targetJobName
                    header.eresult = 1
                    let bytes = SteamMessageCodec.encode(eMsg: .serviceMethodResponse, header: header, body: msg.body)
                    if msg.body.first == 2 { delayed.append(bytes) }
                    else { deliver(); incoming?(bytes) }
                    return
                }
                #endif
                header.targetJobName = "private-response-text"
                header.eresult = msg.body.first == 1 ? 1 : 0
                incoming?(SteamMessageCodec.encode(eMsg: .serviceMethodResponse, header: header,
                                                  body: Data("private-response-text".utf8)))
            }
            if msg.eMsg == .clientPICSProductInfoRequest {
                var header = CMsgProtoBufHeader()
                header.jobidTarget = msg.header.jobidSource
                for pending in picsParts {
                    incoming?(SteamMessageCodec.encode(eMsg: .clientPICSProductInfoResponse, header: header, body: Data([48, pending])))
                }
            }
            return
        }
        await withCheckedContinuation { parked = $0 }
        throw SteamError.disconnected
    }
    func release() { parked?.resume(); parked = nil }
}
'''

checks = r'''
import Foundation
var failures = 0
@MainActor func require(_ condition: Bool, _ label: String) {
    if condition { print("PASS: " + label) } else { print("FAIL: " + label); failures += 1 }
}

/// Sends a request, disconnects while its send is in flight, then fails the send.
@MainActor func disconnectDuringSend(_ label: String, _ request: @escaping @MainActor (SteamSession) async throws -> Void) async throws {
    let session = SteamSession()
    let connection = SteamConnection.last!
    let login = Task { try await session.ensureConnected() }
    while await connection.logins == 0 { try await Task.sleep(nanoseconds: 1_000_000) }
    await connection.authenticate()
    try await login.value
    await connection.blockWrites()
    let call = Task { @MainActor () -> String in
        do { try await request(session); return "returned" } catch { return "\(error)" }
    }
    while !(await connection.isSending) { try await Task.sleep(nanoseconds: 1_000_000) }
    session.disconnect()
    let outcome = await call.value
    require(outcome == "disconnected", "\(label): disconnect() fails the request in flight (\(outcome))")
    await connection.release()
    // The send's failure reaches the main actor next; a second resume would trap here.
    try await Task.sleep(nanoseconds: 200_000_000)
    require(true, "\(label): the send failing afterwards does not resume the request again")
}

@main struct Checks {
    @MainActor static func main() async throws {
        let session = SteamSession()
        let first = SteamConnection.last!
        let startup = Task { try await session.ensureConnected() }
        while await first.logins == 0 { try await Task.sleep(nanoseconds: 1_000_000) }
        var completed = false
        let second = Task { try await session.ensureConnected(); completed = true }
        try await Task.sleep(nanoseconds: 20_000_000)
        #if REFERENCE
        try await second.value
        require(session.connectionState == .connected, "original ensureConnected returns during connected login")
        #else
        require(!completed && session.steamID == 0 && session.connectionState == .connected, "connected is not authenticated")
        let cancelling = Task { try await session.ensureConnected() }
        try await Task.sleep(nanoseconds: 20_000_000)
        cancelling.cancel()
        do { try await cancelling.value; require(false, "cancelled waiter returned") }
        catch is CancellationError { require(!completed, "cancel one waiter while others still wait") }
        #endif
        await first.authenticate()
        try await startup.value
        try await second.value
        try await session.ensureConnected()
        require(SteamConnection.connects == 1 && completed, "all waiters and subsequent calls reuse the same connection")
        require(await first.logins == 1 && session.steamID == 9, "one login for concurrent callers")
        #if BUILD144
        let absent = try await session.callServiceMethodWithPresence(method: .getCDNAuthToken, body: Data(), timeout: 1)
        let present = try await session.callServiceMethodWithPresence(method: .getCDNAuthToken, body: Data([1]), timeout: 1)
        let zero = try CMsgProtoBufHeader.deserialize(from: Data([104,0]))
        func directory(_ input: UInt8, _ timeout: Double) async throws -> Data {
            try await session.callServiceMethodWithPresence(method: .steamPipeServers, body: Data([input]), timeout: timeout).body
        }
        do { _ = try await directory(2, 0.04); require(false, "CM timeout") }
        catch { require(error as? SteamError == .connectionTimeout, "CM timeout removes directory job") }
        let cancelled = Task { try await directory(2, 2) }
        while await first.delayed.count < 2 { try await Task.sleep(nanoseconds: 1_000_000) }
        cancelled.cancel()
        do { _ = try await cancelled.value; require(false,"CM cancelled") }
        catch is CancellationError { require(true,"CM cancellation removes directory job") }
        let fresh = try await directory(3, 1)
        require(fresh == Data([3]), "late CM replies cannot settle a new request")
        require(!absent.hasEResult && absent.eresult == 0 && present.hasEResult && present.eresult == 1 &&
                zero.hasEResult && zero.eresult == 0, "matched service replies preserve missing versus explicit EResult, TRACE excludes private values")
        #endif
        func read() async throws -> [SteamMessageCodec.IncomingMessage] {
            try await session.sendAndWaitPICS(eMsg: .clientPICSProductInfoRequest, body: Data(), timeout: 0.08)
        }
        let partial = try await read()
        require(partial.map(\.body) == [Data([48,1])], "upstream returns a received PICS part at timeout")
        await first.setParts([2,1,0])
        let full = try await read()
        require(full.map(\.body) == [2,1,0].map { Data([48,UInt8($0)]) }, "PICS parts accumulate in order through zero")
        await first.setParts([])
        do { _ = try await read(); require(false, "empty PICS timeout") }
        catch { require(error as? SteamError == .connectionTimeout, "no PICS parts is a timeout") }
        await session.suspend()
        do { try await session.ensureConnected(); require(false, "retired account") }
        catch { require(session.steamID == 0 && session.isSuspended, "old account cannot reconnect") }
        let replacement = SteamSession()
        let socket = SteamConnection.last!
        let login = Task { try await replacement.ensureConnected() }
        while await socket.logins == 0 { try await Task.sleep(nanoseconds: 1_000_000) }
        await first.authenticate(33)
        await socket.authenticate(44)
        try await login.value
        require(replacement.steamID == 44 && session.steamID == 0, "late frames stay with the retired session")
        await replacement.suspend()
        do { try await replacement.ensureConnected(); require(false, "suspend") }
        catch { require(replacement.steamID == 0 && replacement.isSuspended, "suspended login refused") }
        try await disconnectDuringSend("callServiceMethod") { session in
            _ = try await session.callServiceMethod(method: .getOwnedGames, body: Data(), timeout: 60)
        }
        try await disconnectDuringSend("sendAndWait") { session in
            _ = try await session.sendAndWait(eMsg: .clientPICSAccessTokenRequest, body: Data(),
                                              responseEMsg: .clientPICSAccessTokenResponse, timeout: 60)
        }
        try await disconnectDuringSend("sendAndWaitPICS") { session in
            _ = try await session.sendAndWaitPICS(eMsg: .clientPICSProductInfoRequest, body: Data(), timeout: 60)
        }
        #if BUILD144
        let offline = SteamSession()
        SteamConnection.reject = true
        do { try await offline.ensureConnected(); require(false, "offline") }
        catch { require(error as? SteamError == .noServersAvailable, "offline failure passes through") }
        SteamConnection.reject = false
        let timeoutSocket = SteamConnection.last!
        do { try await offline.ensureConnected(); require(false, "logon timeout") }
        catch { require(error as? SteamError == .connectionTimeout, "two unanswered logons time out") }
        require(await timeoutSocket.logins == 2, "bounded logon failover")
        let oldSocket = SteamConnection.last!
        let retry = Task { try await offline.ensureConnected() }
        while await oldSocket.logins == 0 { try await Task.sleep(nanoseconds: 1_000_000) }
        try await Task.sleep(nanoseconds: 310_000_000)
        await oldSocket.lose()
        do { try await retry.value; require(false, "disconnect") }
        catch { require(error as? SteamError == .disconnected, "connection loss wakes logon waiters") }
        let freshSocket = SteamConnection.last!
        let recovering = Task { try await offline.ensureConnected() }
        while await freshSocket.logins == 0 { try await Task.sleep(nanoseconds: 1_000_000) }
        await oldSocket.authenticate(99)
        await oldSocket.lose()
        try await Task.sleep(nanoseconds: 380_000_000)
        require(offline.steamID == 0 && offline.connectionState == .connected, "late frames and old timer cannot affect retry")
        await freshSocket.authenticate(88)
        try await recovering.value
        require(offline.steamID == 88, "offline retry succeeds")
        await freshSocket.lose()
        try await Task.sleep(nanoseconds: 20_000_000)
        let count = SteamConnection.connects
        try await Task.sleep(nanoseconds: 1_100_000_000)
        require(offline.connectionState == .disconnected && SteamConnection.connects == count, "idle loss does not auto-connect")
        SteamConnection.slow = true
        let hung = Task { try await offline.ensureConnected() }
        try await Task.sleep(nanoseconds: 50_000_000)
        let joined = Task { try await offline.ensureConnected() }
        do { try await hung.value; require(false, "hung socket") }
        catch { require(error as? SteamError == .connectionTimeout, "whole-flight deadline includes socket handshake") }
        do { try await joined.value; require(false, "joined socket") }
        catch { require(error as? SteamError == .connectionTimeout && SteamConnection.connects == count + 1, "all connecting waiters share deadline") }
        SteamConnection.slow = false
        let lastSocket = SteamConnection.last!
        let ending = Task { try await offline.ensureConnected() }
        while await lastSocket.logins == 0 { try await Task.sleep(nanoseconds: 1_000_000) }
        offline.logoff()
        await lastSocket.authenticate(55)
        do { try await ending.value; require(false, "account switch") }
        catch { require(offline.steamID == 0, "switch cancels outstanding login") }
        do { try await offline.ensureConnected(); require(false, "retired session may not reconnect") }
        catch { require(error as? SteamError == .disconnected, "logged-off session stays retired") }
        #endif
        if failures > 0 { print("FAILURES: \(failures)"); exit(1) }
        print("PASS: all SteamSession job checks")
    }
}
'''

with tempfile.TemporaryDirectory() as tmp:
    tmp = Path(tmp)
    (tmp / 'session.swift').write_text(session)
    (tmp / 'stubs.swift').write_text(stubs)
    (tmp / 'checks.swift').write_text(checks)
    sources = [tmp / 'session.swift', tmp / 'stubs.swift', tmp / 'checks.swift',
               steam.parent / 'Localization.swift', steam.parent / 'MadeiraConfig.swift',
               core / 'Proto/SteamProtoMessages.swift', core / 'Core/SteamError.swift', core / 'Core/SteamProtocol.swift',
               core / 'Core/SteamMessageCodec.swift', core / 'Core/SteamCMSession.swift', core / 'Core/LicenseListBox.swift',
               core / 'Content/SteamLANPeer.swift', tmp / 'lan-stub.swift']
    (tmp / 'lan-stub.swift').write_text('enum ContentDecryptor { static let maximumChunkBytes = 64 * 1024 * 1024 }\n')
    exe = tmp / 'swift-checks'
    build = subprocess.run([SWIFTC, '-parse-as-library', '-swift-version', '5', '-D', 'REFERENCE' if ref else 'BUILD144', '-o', str(exe)] + [str(s) for s in sources],
                           capture_output=True, text=True)
    require(build.returncode == 0, 'production SteamSession.swift compiles on the host with a stand-in connection')
    if build.returncode:
        sys.stdout.write(build.stderr[-6000:])
    else:
        # The Swift crash handler would sit on the pipes after a trap; the trap message is enough.
        run = subprocess.run([str(exe)], env=dict(os.environ, SWIFT_BACKTRACE='enable=no'), capture_output=True, text=True, timeout=120)
        sys.stdout.write(run.stdout)
        if run.returncode:
            sys.stdout.write(run.stderr[-3000:])
        require(run.returncode == 0, 'Swift checks exit cleanly (no continuation resumed twice)')

if failures:
    print(f'FAILURES: {failures}')
    sys.exit(1)
print('PASS: all SteamSession job host checks')
