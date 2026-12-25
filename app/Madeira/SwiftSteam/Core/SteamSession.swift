// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 Jfishin, 125hz
// Madeira Converter Exception: see LICENSE-EXCEPTION.md
//
// Derived from Jfishin's Madeira Steam client, used in Madeira with the
// author's permission (see docs/STEAM_SIGNIN.md, "Provenance"). Adapted for
// the owned library and downloads (docs/STEAM_LIBRARY.md): the session is
// suspended while a game runs, and the sign-in stays in SteamSignIn.

import Foundation

/// Manages the authenticated Steam session: on-demand login, heartbeat and message routing.
@Observable
@MainActor
class SteamSession {
    // MARK: - Published State

    private(set) var connectionState: SteamConnectionState = .disconnected
    private(set) var steamID: UInt64 = 0
    private(set) var accountName: String = ""
    private(set) var personaName: String = ""
    private(set) var cellID: UInt32 = 0
    /// While true the session neither connects nor reconnects: a game session
    /// runs, and Valve's own client must be the only one logged on with this
    /// account (see `suspend()`).
    private(set) var isSuspended = false

    // MARK: - Internal State

    private var connection = SteamConnection()
    let serverList = CMServerList()
    private var sessionID: Int32 = 0
    private var heartbeatInterval: Int32 = 30  // seconds
    private var heartbeatTask: Task<Void, Never>?
    // All callers on this account wait for the same authenticated result.
    private var flight: UUID?
    private var attempt: UUID?
    private var loginTask: Task<Void, Never>?
    private var deadline: Task<Void, Never>?
    private var waiters: [UUID: CheckedContinuation<Void, Error>] = [:]
    private var abortLogon: ((Error) -> Void)?
    private var retired = false
    private var idleDisconnectTask: Task<Void, Never>?
    /// How long to stay connected after the last activity before auto-disconnecting (seconds)
    private let idleTimeout: TimeInterval = 60
    private var jobIDCounter: UInt64 = 0
    private var pendingJobs: [UInt64: CheckedContinuation<SteamMessageCodec.IncomingMessage, Error>] = [:]
    private var messageHandlers: [UInt32: (SteamMessageCodec.IncomingMessage) -> Void] = [:]

    private struct PICSAccumulator {
        var messages: [SteamMessageCodec.IncomingMessage]
        var continuation: CheckedContinuation<[SteamMessageCodec.IncomingMessage], Error>
    }
    private var pendingPICSJobs: [UInt64: PICSAccumulator] = [:]
    private let licenseListBox = LicenseListBox()

    /// SteamID used for pre-logon messages.
    /// Universe=Public(1), Type=Individual(1), Instance=Desktop(1), AccountID=0
    /// → 76561197960265728. Using raw 0 causes EResult 5 (InvalidPassword) on
    /// some CM servers.
    private static let preLogonSteamID: UInt64 = 76561197960265728

    // MARK: - Lifecycle

    func ensureConnected() async throws {
        try await connectAndLogin()
    }

    /// A verifier uses a separate session. Never join an unrelated override
    /// to a login in progress or satisfy it from a previously logged-in socket.
    func connectAndLogin(credentialsOverride: (accountName: String, refreshToken: String)? = nil) async throws {
        try Task.checkCancellation()
        guard !isSuspended, !retired else { throw SteamError.disconnected }
        if credentialsOverride != nil && (flight != nil || connectionState != .disconnected) {
            throw SteamError.disconnected
        }
        if flight == nil, connectionState == .authenticated, steamID != 0 {
            resetIdleTimer()
            return
        }
        let socket = connection
        let waiter = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                waiters[waiter] = continuation
                guard flight == nil else {
                    SteamLog.event("[steam-demand] cm=join")
                    return
                }
                let id = UUID()
                flight = id
                connectionState = .connecting
                SteamLog.event("[steam-demand] cm=connect")
                deadline = Task { [weak self] in
                    // Covers directory, socket, hello, both logons and CM failover.
                    do { try await Task.sleep(nanoseconds: 65_000_000_000) } catch { return }
                    guard let self, self.flight == id else { return }
                    SteamLog.event("[steam-demand] cm=deadline")
                    self.disconnect(reason: SteamError.connectionTimeout)
                }
                loginTask = Task {
                    do {
                        try await self.authenticate(id, override: credentialsOverride)
                        guard self.flight == id else { return }
                        guard self.connectionState == .authenticated, self.steamID != 0 else {
                            throw SteamError.disconnected
                        }
                        SteamLog.event("[steam-demand] cm=ready")
                        self.finishLogin(.success(()))
                    } catch {
                        guard self.flight == id else { return }
                        SteamLog.event("[steam-demand] cm=failed")
                        self.disconnect(reason: error)
                    }
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, let removed = self.waiters.removeValue(forKey: waiter) else { return }
                removed.resume(throwing: CancellationError())
                if self.waiters.isEmpty { self.disconnect() }
            }
        }
        try Task.checkCancellation()
        guard connection === socket, !isSuspended, !retired, connectionState == .authenticated, steamID != 0 else {
            throw SteamError.disconnected
        }
    }

    private func finishLogin(_ result: Result<Void, Error>) {
        flight = nil
        deadline?.cancel()
        deadline = nil
        loginTask = nil
        let pending = waiters
        waiters.removeAll()
        for waiter in pending.values { waiter.resume(with: result) }
    }

    private func authenticate(_ id: UUID, override: (accountName: String, refreshToken: String)?) async throws {
        let socket = connection
        func current() throws {
            try Task.checkCancellation()
            guard flight == id, !isSuspended, !retired else { throw SteamError.disconnected }
        }
        try current()
        for number in 1...2 {
            let generation = UUID()
            attempt = generation
            licenseListBox.reset()
            connectionState = .connecting
            if number == 1 { try await socket.connect() }
            else { try await socket.reconnect() }
            try current()
            await socket.setMessageHandler { [weak self] data in
                Task { @MainActor [weak self] in
                    guard let self, self.attempt == generation else { return }
                    self.handleMessage(data)
                }
            }
            await socket.setDisconnectHandler { [weak self] error in
                Task { @MainActor [weak self] in
                    guard let self, self.attempt == generation else { return }
                    self.handleDisconnect(error: error)
                }
            }
            try current()
            registerHandler(for: .clientLicenseList) { [weak self] message in
                guard let self, self.attempt == generation else { return }
                do {
                    let list = try CMsgClientLicenseList.deserialize(from: message.body)
                    self.licenseListBox.set(list.licenses.map { $0.packageID })
                } catch {
                    SteamLog.trace("ClientLicenseList deserialize failed")
                }
            }
            connectionState = .connected
            SteamLog.event("[steam-demand] cm=socket attempt=\(number)")
            let hello = SteamMessageCodec.encodeClientMessage(eMsg: .clientHello, body: CMsgClientHello().serialize(),
                                                             steamID: Self.preLogonSteamID, sessionID: 0)
            try await socket.send(hello)
            try current()
            guard let tokens = override ?? SteamSignIn.credentialsForDock() else { throw SteamError.invalidCredentials }
            do {
                SteamLog.event("[steam-demand] cm=authenticate")
                try await loginWithToken(accessToken: tokens.refreshToken, accountName: tokens.accountName)
                return
            } catch SteamError.connectionFailed(let reason) where number == 1 && reason == "TryAnotherCM" {
                SteamLog.event("[steam-demand] cm=redirect")
            } catch SteamError.connectionTimeout where number == 1 {
                SteamLog.event("[steam-demand] cm=logon-timeout")
            }
            try current()
        }
    }

    /// The owned package IDs from the license list Steam pushes after logon.
    /// Waits for the push if it hasn't landed yet.
    func awaitLicenseList(timeout: TimeInterval = 15) async throws -> [UInt32] {
        try await licenseListBox.value(timeout: timeout)
    }

    /// Packages a free-license request just granted join the license list at once.
    func addGrantedLicenses(_ packageIDs: [UInt32]) {
        licenseListBox.add(packageIDs)
    }

    /// Reset the idle disconnect timer — called after each activity
    private func resetIdleTimer() {
        idleDisconnectTask?.cancel()
        idleDisconnectTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64((self?.idleTimeout ?? 60) * 1_000_000_000))
            guard !Task.isCancelled else { return }
            guard let self, self.connectionState == .authenticated else { return }
            SteamLog.trace("Idle timeout — disconnecting to release the server-side session")
            await self.disconnectGracefully()
        }
    }

    /// Send `ClientLogOff` so Steam servers release the session cleanly,
    /// then tear down the WebSocket. Prefer this over plain `disconnect()`
    /// whenever another session for the same account may log in next —
    /// a raw socket close leaves the session hanging on the server for
    /// several minutes, which can make the next login look like a
    /// duplicate/already-online session.
    ///
    /// Safe to call from any state — only sends logoff when authenticated;
    /// always tears down so a half-connected session can still be cleaned
    /// up.
    func disconnectGracefully() async {
        let socket = connection
        if connectionState == .authenticated {
            let logoffData = SteamMessageCodec.encodeClientMessage(
                eMsg: .clientLogOff,
                body: Data(),
                steamID: steamID,
                sessionID: sessionID
            )
            try? await socket.send(logoffData)
        }
        if socket === connection { disconnect() }
        await socket.disconnect()
    }

    /// Stops the session for the length of a game session: logs off, closes the
    /// socket (awaited, so the account is free before Valve's client signs in)
    /// and refuses to connect until `resume()`. A second logon for the same
    /// account would otherwise log one of the two out.
    func suspend() async {
        let connection = self.connection
        isSuspended = true
        await disconnectGracefully()
        await connection.disconnect()
    }

    func resume() { isSuspended = false }

    /// Log in using the refresh token from the auth flow.
    /// NOTE: Despite the parameter name, CM logon requires the *refresh* token (audience: "renew"),
    /// not the access token (audience: "web"). The CMsgClientLogon.access_token field accepts both,
    /// but only the refresh token establishes a CM session.
    private func loginWithToken(accessToken: String, accountName: String) async throws {
        let socket = connection
        guard await socket.isConnected, socket === connection, !Task.isCancelled else {
            throw SteamError.disconnected
        }

        self.accountName = accountName

        // Build logon message
        var logon = CMsgClientLogon()
        logon.accountName = accountName
        logon.accessToken = accessToken
        logon.machineName = SteamDevice.name
        logon.clientOSType = -102  // macOS

        let logonData = SteamMessageCodec.encodeClientMessage(
            eMsg: .clientLogon,
            body: logon.serialize(),
            steamID: Self.preLogonSteamID,
            sessionID: 0
        )

        // No logon bytes, token fragments or token claims are logged.

        // ClientLogonResponse (EMsg 5515) is NOT job-correlated — it's an unsolicited push.
        // Register a one-time handler that resolves the continuation when the response arrives.
        // Also handle legacy EMsg 751 (old CMsgClientLogOnResponse numbering).
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            // All callbacks run on MainActor. Only the winning callback may
            // remove handlers. A previous attempt's timer must be a no-op.
            var done = false
            var timer: Task<Void, Never>?
            let claim = { [weak self] () -> Bool in
                guard !done else { return false }
                done = true
                timer?.cancel()
                self?.abortLogon = nil
                self?.messageHandlers.removeValue(forKey: EMsg.clientLogonResponse.rawValue)
                self?.messageHandlers.removeValue(forKey: 751)
                self?.messageHandlers.removeValue(forKey: EMsg.clientLoggedOff.rawValue)
                return true
            }
            let fail: (Error) -> Void = { error in
                if claim() { continuation.resume(throwing: error) }
            }
            abortLogon = fail
            let handleLogonResponse: (SteamMessageCodec.IncomingMessage) -> Void = { [weak self] message in
                guard let self, claim() else { return }

                let eResultCode: UInt32
                let heartbeatSecs: Int32
                let outCellID: UInt32

                if message.isProtobuf {
                    // EMsg 5515: standard protobuf ClientLogonResponse
                    do {
                        let logonResponse = try CMsgClientLogonResponse.deserialize(from: message.body)
                        eResultCode = UInt32(logonResponse.eresult)
                        heartbeatSecs = logonResponse.heartbeatSeconds > 0 ? logonResponse.heartbeatSeconds : 30
                        outCellID = logonResponse.cellID
                    } catch {
                        continuation.resume(throwing: error)
                        return
                    }
                } else {
                    // EMsg 751: legacy non-protobuf format. Body = [4 bytes EResult as UInt32 LE][...]
                    guard message.body.count >= 4 else {
                        continuation.resume(throwing: SteamError.invalidMessage)
                        return
                    }
                    eResultCode = message.body.withUnsafeBytes {
                        UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 0, as: UInt32.self))
                    }
                    heartbeatSecs = 30
                    outCellID = 0
                }

                SteamLog.trace("ClientLogonResponse: eresult=\(eResultCode)")

                // TryAnotherCM (48): server is overloaded, need to connect to a different server
                if eResultCode == EResult.tryAnotherCM.rawValue {
                    SteamLog.trace("Server says TryAnotherCM — will reconnect to different CM server")
                    continuation.resume(throwing: SteamError.connectionFailed("TryAnotherCM"))
                    return
                }

                guard let result = EResult(rawValue: eResultCode), result.isSuccess else {
                    continuation.resume(throwing: SteamError.logonDenied(eResultCode))
                    return
                }

                // A game session took the account while this logon was on its way
                // (suspend() ran): log straight off again instead of staying online
                // next to Valve's client.
                if self.isSuspended {
                    let logoff = SteamMessageCodec.encodeClientMessage(eMsg: .clientLogOff, body: Data(),
                                                                      steamID: message.header.steamid,
                                                                      sessionID: message.header.clientSessionid)
                    Task { [connection = self.connection] in
                        try? await connection.send(logoff)
                        await connection.disconnect()
                    }
                    SteamLog.trace("Logon completed during a game session: logged off again")
                    continuation.resume(throwing: SteamError.disconnected)
                    return
                }

                guard message.header.steamid != 0 else {
                    continuation.resume(throwing: SteamError.invalidMessage)
                    return
                }
                self.steamID = message.header.steamid
                self.sessionID = message.header.clientSessionid
                self.heartbeatInterval = heartbeatSecs
                self.cellID = outCellID
                self.connectionState = .authenticated
                SteamLog.trace("Authenticated")
                self.startHeartbeat()
                self.resetIdleTimer()
                continuation.resume()
            }

            messageHandlers[EMsg.clientLogonResponse.rawValue] = handleLogonResponse
            messageHandlers[751] = handleLogonResponse  // Legacy EMsg numbering

            messageHandlers[EMsg.clientLoggedOff.rawValue] = { _ in
                fail(SteamError.authenticationFailed("Server sent ClientLoggedOff during logon"))
            }
            Task {
                guard !done else { return }
                do { try await socket.send(logonData) }
                catch { fail(error) }
            }
            timer = Task {
                do { try await Task.sleep(nanoseconds: 20_000_000_000) } catch { return }
                fail(SteamError.connectionTimeout)
            }
        }
    }

    func disconnect() { disconnect(reason: SteamError.disconnected) }

    private func disconnect(reason: Error) {
        attempt = nil
        loginTask?.cancel()
        abortLogon?(reason)
        finishLogin(.failure(reason))
        licenseListBox.reset()
        heartbeatTask?.cancel()
        heartbeatTask = nil
        idleDisconnectTask?.cancel()
        idleDisconnectTask = nil

        // Cancel all pending jobs
        for (_, continuation) in pendingJobs {
            continuation.resume(throwing: SteamError.disconnected)
        }
        pendingJobs.removeAll()
        for (_, acc) in pendingPICSJobs {
            acc.continuation.resume(throwing: SteamError.disconnected)
        }
        pendingPICSJobs.removeAll()

        // Detach before scheduling cleanup. Even an immediate retry gets
        // its own transport and cannot be closed by the old task.
        let socket = connection
        connection = SteamConnection()
        Task { await socket.disconnect() }
        connectionState = .disconnected
        cellID = 0
        steamID = 0
        sessionID = 0
        SteamLog.trace("Session disconnected")
    }

    /// Log off and disconnect. The stored sign-in is left alone: signing out
    /// goes through `SteamSignIn.signOut()`.
    func logoff() {
        retired = true
        // Send logoff message (best-effort)
        if connectionState == .authenticated {
            let logoffData = SteamMessageCodec.encodeClientMessage(
                eMsg: .clientLogOff,
                body: Data(),
                steamID: steamID,
                sessionID: sessionID
            )
            Task { [connection] in
                try? await connection.send(logoffData)
            }
        }

        disconnect()
        accountName = ""
        personaName = ""
    }

    // MARK: - Message Sending

    /// Get a unique job ID for request/response correlation
    func nextJobID() -> UInt64 {
        jobIDCounter += 1
        return jobIDCounter
    }

    /// Send a message and wait for a specific response
    func sendAndWait(
        eMsg: EMsg,
        body: Data,
        responseEMsg: EMsg,
        timeout: TimeInterval = 10
    ) async throws -> SteamMessageCodec.IncomingMessage {
        resetIdleTimer()
        let jobID = nextJobID()

        let data = SteamMessageCodec.encodeClientMessage(
            eMsg: eMsg,
            body: body,
            steamID: steamID,
            sessionID: sessionID,
            jobID: jobID
        )

        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                pendingJobs[jobID] = continuation

                Task { [connection] in
                    do {
                        guard pendingJobs[jobID] != nil else { return }
                        try await connection.send(data)
                    } catch {
                        if pendingJobs.removeValue(forKey: jobID) != nil {
                            continuation.resume(throwing: error)
                        }
                    }
                }

                // Timeout
                Task {
                    try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                    if let cont = pendingJobs.removeValue(forKey: jobID) {
                        cont.resume(throwing: SteamError.connectionTimeout)
                    }
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.pendingJobs.removeValue(forKey: jobID)?.resume(throwing: CancellationError())
            }
        }
    }

    /// Send a PICSProductInfo request and collect all response messages until pendingResponseCount == 0.
    /// Steam splits large PICS responses across multiple messages with the same jobidTarget.
    func sendAndWaitPICS(
        eMsg: EMsg,
        body: Data,
        timeout: TimeInterval = 30
    ) async throws -> [SteamMessageCodec.IncomingMessage] {
        resetIdleTimer()
        let jobID = nextJobID()

        let data = SteamMessageCodec.encodeClientMessage(
            eMsg: eMsg,
            body: body,
            steamID: steamID,
            sessionID: sessionID,
            jobID: jobID
        )

        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                pendingPICSJobs[jobID] = PICSAccumulator(messages: [], continuation: continuation)

                Task { [connection] in
                    do {
                        guard pendingPICSJobs[jobID] != nil else { return }
                        try await connection.send(data)
                    } catch {
                        if pendingPICSJobs.removeValue(forKey: jobID) != nil {
                            continuation.resume(throwing: error)
                        }
                    }
                }

                // Preserve partial packets for diagnostics. The last packet's
                // pendingResponseCount stays nonzero (see completePICS).
                Task {
                    try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                    if let acc = pendingPICSJobs.removeValue(forKey: jobID) {
                        if acc.messages.isEmpty {
                            acc.continuation.resume(throwing: SteamError.connectionTimeout)
                        } else {
                            acc.continuation.resume(returning: acc.messages)
                        }
                    }
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.pendingPICSJobs.removeValue(forKey: jobID)?.continuation.resume(throwing: CancellationError())
            }
        }
    }

    /// Send a service method call and wait for response
    func callServiceMethod(
        method: SteamServiceMethod,
        body: Data,
        timeout: TimeInterval = 10
    ) async throws -> Data {
        try await callServiceMethodWithResult(method: method, body: body, timeout: timeout).body
    }

    /// A service method call that also returns the response header's EResult
    /// (Steam Workshop's subscribe calls answer with an empty body either way).
    func callServiceMethodWithResult(
        method: SteamServiceMethod,
        body: Data,
        timeout: TimeInterval = 10
    ) async throws -> (eresult: Int32, body: Data) {
        let response = try await serviceResponse(method: method, body: body, timeout: timeout)
        return (response.header.eresult, response.body)
    }

    func callServiceMethodWithPresence(method: SteamServiceMethod, body: Data, timeout: TimeInterval) async throws
        -> (eresult: Int32, hasEResult: Bool, body: Data) {
        let response = try await serviceResponse(method: method, body: body, timeout: timeout)
        return (response.header.eresult, response.header.hasEResult, response.body)
    }

    private func serviceResponse(method: SteamServiceMethod, body: Data, timeout: TimeInterval) async throws
        -> SteamMessageCodec.IncomingMessage {
        resetIdleTimer()
        let jobID = nextJobID()

        var header = CMsgProtoBufHeader()
        header.steamid = steamID
        header.clientSessionid = sessionID
        header.targetJobName = method.rawValue
        header.jobidSource = jobID

        let data = SteamMessageCodec.encode(
            eMsg: .serviceMethodCallFromClient,
            header: header,
            body: body
        )

        let response: SteamMessageCodec.IncomingMessage = try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                pendingJobs[jobID] = continuation

                Task {
                    do {
                        guard pendingJobs[jobID] != nil else { return }
                        try await connection.send(data)
                    } catch {
                        // disconnect(), the response or the timeout may have resumed it already.
                        if let cont = pendingJobs.removeValue(forKey: jobID) {
                            cont.resume(throwing: error)
                        }
                    }
                }

                // Timeout
                Task {
                    try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                    if let cont = pendingJobs.removeValue(forKey: jobID) {
                        cont.resume(throwing: SteamError.connectionTimeout)
                    }
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.pendingJobs.removeValue(forKey: jobID)?.resume(throwing: CancellationError())
            }
        }
        try Task.checkCancellation()
        if method == .steamPipeServers {
            guard response.rawEMsg == EMsg.serviceMethodResponse.rawValue,
                  response.header.targetJobName.isEmpty || response.header.targetJobName == method.rawValue
            else { throw SteamError.invalidMessage }
        }

        // Blocking batch completion has an empty body. Only an explicit OK
        // confirms it. Never parse a rejected cloud request as a valid listing.
        if method == .cloudCompleteAppUploadBatch || (method.rawValue.hasPrefix("Cloud.") && response.header.hasEResult) {
            guard response.header.eresult == 1 else { throw SteamError.invalidMessage }
        }

        if response.header.eresult != 1 {
            if method.rawValue.hasPrefix("RemoteClient.") || method == .requestPeerContentServer || method == .getPeerContentInfo {
                SteamLog.event("[steam-lan] \(method.rawValue) eresult=\(response.header.eresult)")
            } else {
                SteamLog.trace("\(method.rawValue) header eresult=\(response.header.eresult)")
            }
        }
        return response
    }

    /// A unified-service notification (a method that returns NoResponse):
    /// no source job, so the CM neither answers nor rejects it as a call.
    func sendServiceNotification(method: SteamServiceMethod, body: Data) async throws {
        resetIdleTimer()
        var header = CMsgProtoBufHeader()
        header.steamid = steamID
        header.clientSessionid = sessionID
        header.targetJobName = method.rawValue
        let data = SteamMessageCodec.encode(eMsg: .serviceMethodCallFromClient, header: header, body: body)
        try await connection.send(data)
    }

    /// A packet another client of this account sent through Steam: a status
    /// is kept for SteamLANPeer; a discovery is answered with this device's
    /// status, once it has one.
    private func handleRelayed(method: String, body: Data) {
        guard method.hasPrefix("RemoteClientSteamClient.NotifySteamBroadcastPacket"),
              let packet = SteamLANPeer.relayedPacket(body) else { return }
        let relay = SteamLANRelay.shared
        if let status = SteamLANPeer.parseStatus(packet.payload) {
            if relay.record(status) {
                SteamLog.event("[steam-lan] relayed status host=\(status.hostname) client=\(status.clientID) addresses=\(status.addresses.count)")
            }
        } else if SteamLANPeer.packetType([UInt8](packet.payload)) == 0, let own = relay.ownStatus, packet.clientID != own.clientID {
            let reply = SteamLANPeer.steamBroadcast(steamID: steamID, clientID: own.clientID, payload: own.status)
            Task { try? await self.sendServiceNotification(method: .remoteClientSendSteamBroadcastPacket, body: reply) }
        }
    }

    /// Send a message without waiting for response
    func sendMessage(eMsg: EMsg, body: Data) async throws {
        let data = SteamMessageCodec.encodeClientMessage(
            eMsg: eMsg,
            body: body,
            steamID: steamID,
            sessionID: sessionID
        )
        try await connection.send(data)
    }

    /// Register a handler for a specific message type
    func registerHandler(for eMsg: EMsg, handler: @escaping (SteamMessageCodec.IncomingMessage) -> Void) {
        messageHandlers[eMsg.rawValue] = handler
    }

    // MARK: - Message Handling

    private func handleMessage(_ data: Data) {
        let message: SteamMessageCodec.IncomingMessage
        do {
            message = try SteamMessageCodec.decode(data)
        } catch {
            SteamLog.trace("Failed to decode message (\(data.count) bytes): \(error)")
            return
        }

        // Every received message, when tracing.
        SteamLog.trace("← \(Self.messageName(message.rawEMsg)) (\(message.body.count) bytes)" +
              (message.header.jobidTarget != UInt64.max ? " jobTarget=\(message.header.jobidTarget)" : "") +
              (SteamServiceMethod(rawValue: message.header.targetJobName).map { " method=\($0.rawValue)" } ?? ""))

        // Handle multi-message containers
        if message.rawEMsg == EMsg.multi.rawValue {
            handleMultiMessage(message)
            return
        }

        // Accumulate multi-part PICSProductInfoResponse messages.
        // Steam sends several responses per request; pendingResponseCount counts down to 0.
        if message.rawEMsg == EMsg.clientPICSProductInfoResponse.rawValue,
           message.header.jobidTarget != UInt64.max,
           var acc = pendingPICSJobs[message.header.jobidTarget] {
            acc.messages.append(message)
            guard let pending = (try? CMsgClientPICSProductInfoResponse.deserialize(from: message.body))?.pendingResponseCount else {
                pendingPICSJobs.removeValue(forKey: message.header.jobidTarget)
                acc.continuation.resume(throwing: SteamError.invalidMessage)
                return
            }
            if pending == 0 {
                pendingPICSJobs.removeValue(forKey: message.header.jobidTarget)
                acc.continuation.resume(returning: acc.messages)
            } else {
                pendingPICSJobs[message.header.jobidTarget] = acc
            }
            return
        }

        // Check for pending job response (jobidTarget matches our jobidSource)
        if message.header.jobidTarget != UInt64.max,
           let continuation = pendingJobs.removeValue(forKey: message.header.jobidTarget) {
            continuation.resume(returning: message)
            return
        }

        // Log unmatched service method responses for debugging
        if message.rawEMsg == EMsg.serviceMethodResponse.rawValue {
            SteamLog.trace("ServiceMethodResponse not matched: jobTarget=\(message.header.jobidTarget), pending=\(Array(pendingJobs.keys))")
        }

        // What Steam relays between this account's devices (SteamLANPeer):
        // the other clients' discovery answers and connection packets.
        if message.rawEMsg == EMsg.serviceMethod.rawValue, message.header.targetJobName.hasPrefix("RemoteClientSteamClient.") {
            handleRelayed(method: message.header.targetJobName, body: message.body)
            return
        }

        // Dispatch to registered handlers
        if let handler = messageHandlers[message.rawEMsg] {
            handler(message)
            return
        }

        // Handle known unsolicited messages
        handleUnsolicitedMessage(message)
    }

    private static func messageName(_ raw: UInt32) -> String {
        switch raw {
        case EMsg.multi.rawValue: return "Multi"
        case EMsg.clientLogon.rawValue: return "ClientLogon"
        case EMsg.clientLogonResponse.rawValue: return "ClientLogonResponse"
        case 751: return "ClientLogOnResponse(legacy)"
        case EMsg.clientLoggedOff.rawValue: return "ClientLoggedOff"
        case EMsg.clientHeartBeat.rawValue: return "ClientHeartBeat"
        case EMsg.clientHello.rawValue: return "ClientHello"
        case EMsg.serviceMethodResponse.rawValue: return "ServiceMethodResponse"
        default: return "EMsg\(raw)"
        }
    }

    private func handleMultiMessage(_ message: SteamMessageCodec.IncomingMessage) {
        do {
            let multi = try CMsgMulti.deserialize(from: message.body)
            var payload = multi.messageBody

            // If sizeUnzipped > 0, the payload is gzip compressed
            if multi.sizeUnzipped > 0 {
                guard let decompressed = payload.gunzip(expectedSize: Int(multi.sizeUnzipped)) else {
                    SteamLog.trace("Failed to decompress multi message")
                    return
                }
                payload = decompressed
            }

            // Parse sub-messages: each is [4 bytes length][message data]
            var offset = 0
            while offset + 4 <= payload.count {
                let subLen = payload.withUnsafeBytes { ptr -> UInt32 in
                    ptr.loadUnaligned(fromByteOffset: offset, as: UInt32.self)
                }
                let length = Int(UInt32(littleEndian: subLen))
                offset += 4

                guard offset + length <= payload.count else { break }
                let subData = payload.subdata(in: offset..<offset + length)
                offset += length

                handleMessage(subData)
            }
        } catch {
            SteamLog.trace("Failed to parse multi message: \(error)")
        }
    }

    private func handleUnsolicitedMessage(_ message: SteamMessageCodec.IncomingMessage) {
        switch message.rawEMsg {
        case EMsg.clientLoggedOff.rawValue:
            SteamLog.trace("Received ClientLoggedOff")
            handleDisconnect(error: nil)
        case 751:
            // Late-arriving ClientLogOnResponse (handlers already cleaned up by timeout).
            // Parse eresult so we can log it accurately.
            if !message.isProtobuf, message.body.count >= 4 {
                let eResult = message.body.withUnsafeBytes {
                    UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 0, as: UInt32.self))
                }
                let label = eResult == EResult.tryAnotherCM.rawValue ? " (TryAnotherCM — handled by retry logic)" : ""
                SteamLog.trace("Late ClientLogOnResponse: eresult=\(eResult)\(label)")
            }
        default:
            SteamLog.trace("Unhandled EMsg \(message.rawEMsg) (\(message.body.count) bytes)")
        }
    }

    // MARK: - Heartbeat

    private func startHeartbeat() {
        heartbeatTask?.cancel()
        heartbeatTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64((self?.heartbeatInterval ?? 30)) * 1_000_000_000)
                guard !Task.isCancelled else { break }

                do {
                    try await self?.sendMessage(eMsg: .clientHeartBeat, body: Data())
                } catch {
                    SteamLog.trace("Heartbeat failed: \(error)")
                    break
                }
            }
        }
    }

    private func handleDisconnect(error: Error?) {
        guard connectionState != .disconnected else { return }
        SteamLog.event("[steam-demand] cm=lost")
        // Release all pending jobs. The next explicit request reconnects.
        disconnect(reason: error ?? SteamError.disconnected)
    }
}

extension SteamSession: SteamCMSession {}

// MARK: - Data Extensions

import Compression

extension Data {
    /// Decompress gzip data using the Compression framework
    /// `expectedSize` is the sender's declared inflated length (CMsgMulti
    /// size_unzipped). A fixed 10x estimate silently truncated
    /// highly compressible PICS batches; the declared size is used, bounded.
    func gunzip(expectedSize: Int = 0) -> Data? {
        guard count > 10 else { return nil }

        // Check for gzip magic number
        guard self[startIndex] == 0x1f && self[startIndex + 1] == 0x8b else {
            return nil  // Not gzipped
        }

        // Skip the gzip header (RFC 1952: FEXTRA, FNAME, FCOMMENT, FHCRC).
        let bytes = [UInt8](self)
        let flags = bytes[3]
        var pos = 10
        if flags & 0x04 != 0 {
            guard pos + 2 <= bytes.count else { return nil }
            pos += 2 + (Int(bytes[pos]) | Int(bytes[pos + 1]) << 8)
        }
        for flag: UInt8 in [0x08, 0x10] where flags & flag != 0 {
            while pos < bytes.count && bytes[pos] != 0 { pos += 1 }
            pos += 1
        }
        if flags & 0x02 != 0 { pos += 2 }
        guard pos + 8 < bytes.count else { return nil }

        let compressedPayload = Data(bytes[pos..<(bytes.count - 8)]) // Remove header and trailer (CRC32 + size)
        guard compressedPayload.count > 0 else { return nil }

        // Decompress using raw deflate (COMPRESSION_ZLIB)
        let outputSize = expectedSize > 0 && expectedSize <= 256 * 1024 * 1024 ? expectedSize : count * 10
        var outputBuffer = Data(count: outputSize)

        let decompressedSize = compressedPayload.withUnsafeBytes { srcPtr -> Int in
            outputBuffer.withUnsafeMutableBytes { dstPtr -> Int in
                guard let src = srcPtr.baseAddress?.assumingMemoryBound(to: UInt8.self),
                      let dst = dstPtr.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return 0 }

                let result = compression_decode_buffer(
                    dst, outputSize,
                    src, compressedPayload.count,
                    nil,
                    COMPRESSION_ZLIB
                )
                return result > 0 ? result : 0
            }
        }

        guard decompressedSize > 0 else { return nil }
        outputBuffer.count = decompressedSize
        return outputBuffer
    }
}
