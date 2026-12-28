import Foundation
import HerdrKit
import HerdrSSH
import SwiftUI

/// Connection state for one device, mirroring the Mac app's session states.
enum MobileConnectionState: Equatable {
    case idle
    case connecting
    case connected(version: String)
    case failed(String)

    var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }
}

private struct SnapshotEnvelope: Codable { let snapshot: SessionSnapshot }

/// One device's live herdr view: transport + snapshot + event pump.
@MainActor
final class MobileDeviceSession {
    let device: MobileDevice
    var state: MobileConnectionState = .idle
    var snapshot: SessionSnapshot?
    /// The snapshot came from disk, not from the server this launch.
    private(set) var snapshotIsCached = false
    private(set) var snapshotSavedAt: Date?
    private var lastSnapshotWrite = Date.distantPast
    /// Called with every snapshot the server sends.
    var onSnapshot: ((SessionSnapshot) -> Void)?
    /// When each agent (by pane) last wrote to its transcript, from the device.
    private(set) var agentLastWrite: [String: Date] = [:]
    private var lastActivityScan = Date.distantPast
    private var activityScanRunning = false
    private(set) var transport: MobileTransport?
    private var eventTask: Task<Void, Never>?
    private var refreshDebounceTask: Task<Void, Never>?
    private var refreshDebouncePending = false
    private var snapshotRefreshTask: Task<Bool, Never>?
    private var snapshotRefreshToken: UUID?
    private var refreshRequested = false
    private var statusGeneration: UInt64 = 0
    private var probing = false
    /// The attempt in flight; everyone who needs a connection waits on this one.
    private var connectTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var livenessTask: Task<Void, Never>?
    private var lastError: Error?
    private var lastFailureAt: Date?
    /// Which step of the attempt in flight, for the server list.
    private(set) var phase: MobileConnectPhase?
    let log = MobileConnectionLog()

    var onChange: (() -> Void)?

    /// What chat and terminal screens use: always there, and it reconnects
    /// for them instead of handing out a dead transport.
    private(set) lazy var proxy: SessionTransportProxy = {
        let link = SessionTransportProxy.Link(
            ready: { [weak self] in
                guard let self else { throw SSHError.connectionInvalidated }
                return try await self.readyTransport()
            },
            failed: { [weak self] transport, error in
                await self?.noteFailure(of: transport, error: error)
            }
        )
        return device.kind == .tailcat
            ? SessionTransportProxy(link: link)
            : SSHSessionTransportProxy(link: link)
    }()

    init(device: MobileDevice) {
        self.device = device
        if let cached = MobileCache.read(CachedSnapshot.self, name: CachedSnapshot.name(for: device.id)) {
            snapshot = cached.snapshot
            snapshotSavedAt = cached.savedAt
            snapshotIsCached = true
            agentLastWrite = (cached.lastActivity ?? [:]).mapValues { Date(timeIntervalSince1970: $0) }
        }
    }

    /// "Saved 5 minutes ago" while the list on screen is the cached one.
    var savedListNote: String? {
        guard snapshotIsCached, let snapshotSavedAt else { return nil }
        let when = RelativeDateTimeFormatter().localizedString(for: snapshotSavedAt, relativeTo: Date())
        return String(localized: "Showing the list saved \(when).")
    }

    /// Connects, or waits for the attempt already running. Safe to call from
    /// anywhere, any number of times.
    func connect() async {
        if let task = connectTask {
            await task.value
            return
        }
        let task = Task { @MainActor [weak self] in
            await self?.performConnect()
            self?.connectTask = nil
        }
        connectTask = task
        await task.value
    }

    private func performConnect() async {
        guard !probing else { return }
        // Back from the background (or an app switch) the old connection is
        // usually still up: keep it, with its open terminals, when it answers.
        if case .connected = state, let transport {
            probing = true
            log.begin(device.name)
            log.add(String(localized: "Checking the existing connection…"))
            let alive = await Self.answers(transport)
            probing = false
            if alive, self.transport === transport {
                log.add(String(localized: "The existing connection answers."))
                if eventTask == nil { startEventPump() }
                if livenessTask == nil { startLiveness() }
                await refresh()
                return
            }
            log.add(String(localized: "The existing connection is dead; reconnecting."))
        } else {
            log.begin(device.name)
        }
        await dropTransport()
        state = .connecting
        onChange?()
        var attempt = 0
        var attempting: MobileTransport?
        while true {
            attempt += 1
            do {
                setPhase(.dialing(attempt: attempt, tunnel: device.looksLikeTailscale))
                let transport: MobileTransport
                switch device.kind {
                case .ssh, .relay:
                    transport = try await SSHDirectTransport.connect(device: device) { [weak self] phase in
                        Task { @MainActor in self?.setPhase(phase) }
                    }
                case .tailcat:
                    transport = try await TailcatMobileTransport.connect(device: device)
                }
                attempting = transport
                // The snapshot says which herdr this is, so it doubles as the
                // check; a separate ping would cost a round trip.
                setPhase(.loadingList)
                let fetched = try await transport.request(
                    method: "session.snapshot", as: SnapshotEnvelope.self
                ).snapshot
                var version = fetched.version
                var protocolVersion = fetched.protocolVersion
                if version == nil || protocolVersion == nil {
                    setPhase(.checkingHerdr)
                    let pong = try await transport.request(
                        method: "ping", params: .object([:]), as: PingResult.self
                    )
                    version = pong.version
                    protocolVersion = pong.protocolVersion
                }
                guard (protocolVersion ?? 0) >= 17 else {
                    throw HerdrError.incompatibleProtocol(protocolVersion ?? 0)
                }
                self.transport = transport
                attempting = nil
                state = .connected(version: version ?? "")
                adopt(fetched)
                phase = nil
                lastError = nil
                lastFailureAt = nil
                log.add(String(localized: "Connected."))
                startEventPump()
                startLiveness()
                break
            } catch {
                await attempting?.close()
                attempting = nil
                if case HerdrError.remoteHerdrDown = error, attempt < 3 {
                    // The remembered socket path may be stale; look it up again.
                    SSHDirectTransport.forgetSocketPath(for: device)
                    log.add(String(localized: "herdr didn't answer at the remembered path; looking it up again."))
                    continue
                }
                if attempt < 3, MobileConnectionErrors.isRetryable(error), !Task.isCancelled {
                    log.add(String(localized: "Attempt \(attempt) failed: \(MobileConnectionErrors.describe(error)) Trying again."))
                    try? await Task.sleep(for: .seconds(1))
                    continue
                }
                phase = nil
                lastError = error
                lastFailureAt = Date()
                let reason = MobileConnectionErrors.describe(error)
                log.add(String(localized: "Failed: \(reason)"))
                state = .failed(reason)
                break
            }
        }
        onChange?()
    }

    private func setPhase(_ newPhase: MobileConnectPhase) {
        phase = newPhase
        log.add(newPhase.title)
        onChange?()
    }

    /// A connected transport for a screen's request: waits for an attempt in
    /// flight, connects if there is none, and gives up quickly while the
    /// last attempt has only just failed (screens poll; don't hammer).
    func readyTransport() async throws -> MobileTransport {
        if let task = connectTask { await task.value }
        if case .connected = state, let transport { return transport }
        if let failedAt = lastFailureAt, Date().timeIntervalSince(failedAt) < 5, let lastError {
            throw lastError
        }
        await connect()
        if case .connected = state, let transport { return transport }
        throw lastError ?? SSHError.connectionFailed
    }

    /// A screen's request failed on `failed`. If that connection really is
    /// gone (or the error says so), reconnect and let the caller retry.
    func noteFailure(of failed: MobileTransport, error: Error) async {
        guard transport === failed else {
            if let task = connectTask { await task.value }
            return
        }
        if !MobileConnectionErrors.isDefinitelyDead(error), await Self.answers(failed) {
            return // the link is fine; the error was about that one request
        }
        guard transport === failed else {
            if let task = connectTask { await task.value }
            return
        }
        log.add(String(localized: "Connection lost: \(MobileConnectionErrors.describe(error))"))
        state = .failed(MobileConnectionErrors.describe(error))
        onChange?()
        await connect()
    }

    /// Reconnects on its own after the connection drops, with growing pauses.
    private func autoReconnect() {
        guard reconnectTask == nil else { return }
        reconnectTask = Task { @MainActor [weak self] in
            for delay in [0.0, 2, 5, 12] {
                try? await Task.sleep(for: .seconds(delay))
                guard let self, !Task.isCancelled else { return }
                await self.connect()
                if case .connected = self.state { break }
            }
            self?.reconnectTask = nil
        }
    }

    /// While connected, a ping every 20 s finds a link that died quietly
    /// (the phone slept, the tunnel went away) before a screen trips on it.
    private func startLiveness() {
        livenessTask?.cancel()
        livenessTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(20))
                guard let self, !Task.isCancelled else { return }
                guard case .connected = self.state, let transport = self.transport,
                      !self.probing, self.connectTask == nil else { continue }
                if !(await Self.answers(transport)) {
                    await self.noteFailure(of: transport, error: SSHError.connectionInvalidated)
                }
            }
        }
    }

    /// Whether `transport` still answers a ping within a few seconds.
    private static func answers(_ transport: MobileTransport) async -> Bool {
        await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                (try? await transport.request(method: "ping", params: .object([:]), as: PingResult.self)) != nil
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(4))
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
    }

    /// Stops the event pump and closes the transport, keeping the snapshot so
    /// the lists stay on screen while the connection comes back.
    private func dropTransport() async {
        eventTask?.cancel()
        eventTask = nil
        livenessTask?.cancel()
        livenessTask = nil
        if let transport {
            self.transport = nil
            await transport.close()
        }
    }

    func disconnect() async {
        reconnectTask?.cancel()
        reconnectTask = nil
        livenessTask?.cancel()
        livenessTask = nil
        connectTask?.cancel()
        connectTask = nil
        eventTask?.cancel()
        eventTask = nil
        refreshDebounceTask?.cancel()
        refreshDebounceTask = nil
        refreshDebouncePending = false
        snapshotRefreshTask?.cancel()
        snapshotRefreshTask = nil
        snapshotRefreshToken = nil
        refreshRequested = false
        if let transport {
            await transport.close()
        }
        transport = nil
        state = .idle
        onChange?()
    }

    @discardableResult
    func refresh() async -> Bool {
        refreshRequested = true
        if let task = snapshotRefreshTask {
            return await task.value
        }
        let token = UUID()
        snapshotRefreshToken = token
        let task = Task { @MainActor [weak self] in
            guard let self else { return false }
            var latestSucceeded = false
            while !Task.isCancelled, self.refreshRequested {
                self.refreshRequested = false
                latestSucceeded = await self.performRefresh()
            }
            if self.snapshotRefreshToken == token {
                self.snapshotRefreshToken = nil
                self.snapshotRefreshTask = nil
            }
            return latestSucceeded
        }
        snapshotRefreshTask = task
        return await task.value
    }

    private func performRefresh() async -> Bool {
        guard let transport else { return false }
        let generation = statusGeneration
        do {
            let fetched = try await transport.request(
                method: "session.snapshot", as: SnapshotEnvelope.self
            ).snapshot
            guard !Task.isCancelled, self.transport === transport else {
                return false
            }
            guard statusGeneration == generation else {
                refreshRequested = true
                return true
            }
            adopt(fetched)
            return true
        } catch {
            // A failed refresh keeps the last snapshot; the event pump's own
            // failure handling decides when the connection is actually gone.
            return false
        }
    }

    /// Makes a snapshot from the server the one on screen.
    private func adopt(_ fetched: SessionSnapshot) {
        snapshot = fetched
        snapshotIsCached = false
        snapshotSavedAt = Date()
        persistSnapshot(fetched)
        scanActivityIfDue()
        onSnapshot?(fetched)
        onChange?()
    }

    /// Reads every agent's last transcript write in one command, at most every
    /// 30 s, then tells the list to re-sort.
    private func scanActivityIfDue() {
        guard !activityScanRunning, Date().timeIntervalSince(lastActivityScan) > 30,
              let runner = transport as? MobileCommandRunning,
              let agents = snapshot?.agents, !agents.isEmpty else { return }
        activityScanRunning = true
        lastActivityScan = Date()
        Task { @MainActor [weak self] in
            defer { self?.activityScanRunning = false }
            guard let output = try? await runner.runCommand(MobileActivityScan.command(for: agents), timeout: .seconds(20)),
                  let self else { return }
            let found = MobileActivityScan.lastWrites(output: output.stdout, agents: agents)
            if found != self.agentLastWrite {
                self.agentLastWrite = found.merging(self.agentLastWrite) { new, _ in new }
                self.onChange?()
            }
        }
    }

    /// At most one write every 5 s: events can refresh the snapshot often.
    private func persistSnapshot(_ snapshot: SessionSnapshot) {
        guard Date().timeIntervalSince(lastSnapshotWrite) > 5 else { return }
        lastSnapshotWrite = Date()
        MobileCache.write(
            CachedSnapshot(
                savedAt: Date(), snapshot: snapshot,
                lastActivity: agentLastWrite.mapValues(\.timeIntervalSince1970)
            ),
            name: CachedSnapshot.name(for: device.id), prefix: "snapshot", keepNewest: 20
        )
    }

    private func startEventPump() {
        guard let transport else { return }
        eventTask?.cancel()
        eventTask = Task { [weak self] in
            do {
                eventSubscriptions: while !Task.isCancelled {
                    guard let self else { return }
                    let subscribedPaneIDs = self.statusSubscriptionPaneIDs
                    let stream = transport.events(
                        kinds: HerdrEvent.allKinds,
                        statusPaneIDs: subscribedPaneIDs
                    )
                    var needsResubscribe = false
                    var resubscribeDelay = Duration.milliseconds(100)
                    for try await event in stream {
                        guard !Task.isCancelled else { return }
                        if event.kind == HerdrEvent.agentStatusChangedKind,
                           self.applyAgentStatusEvent(event) {
                            self.scheduleRefresh()
                        } else if event.kind == HerdrEvent.subscriptionStartedKind
                            || event.kind == HerdrEvent.agentStatusChangedKind
                            || Self.paneTopologyEventKinds.contains(event.kind) {
                            if !(await self.refresh()) {
                                needsResubscribe = true
                                resubscribeDelay = .milliseconds(500)
                                break
                            }
                        } else {
                            self.scheduleRefresh()
                        }

                        if event.kind == HerdrEvent.subscriptionStartedKind
                            || Self.paneTopologyEventKinds.contains(event.kind),
                           self.statusSubscriptionPaneIDs != subscribedPaneIDs {
                            needsResubscribe = true
                            break
                        }
                    }
                    if needsResubscribe {
                        try? await Task.sleep(for: resubscribeDelay)
                        continue eventSubscriptions
                    }
                    guard !Task.isCancelled else { return }
                    throw HerdrError.connectionFailed("event stream ended")
                }
            } catch {}
            // Stream ended: the connection is likely gone. Reflect it so the
            // UI offers Reconnect instead of silently going stale.
            guard let self, !Task.isCancelled else { return }
            if case .connected = self.state {
                self.log.add(String(localized: "The event stream ended; the connection is gone."))
                self.state = .failed(String(localized: "Connection lost"))
                self.onChange?()
                self.autoReconnect()
            }
        }
    }

    /// Coalesces event bursts into one snapshot fetch per 300 ms.
    private func scheduleRefresh() {
        guard refreshDebounceTask == nil else {
            refreshDebouncePending = true
            return
        }
        refreshDebounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard let self, !Task.isCancelled else { return }
            await self.refresh()
            self.refreshDebounceTask = nil
            if self.refreshDebouncePending {
                self.refreshDebouncePending = false
                self.scheduleRefresh()
            }
        }
    }

    private var statusSubscriptionPaneIDs: [String] {
        guard let snapshot else { return [] }
        return Array(Set(
            snapshot.agents.map(\.paneID)
                + snapshot.ordinaryTerminalPanes.map(\.paneID)
        )).sorted()
    }

    private func applyAgentStatusEvent(_ event: HerdrEvent) -> Bool {
        guard let paneID = event.payload["data"]?["pane_id"]?.stringValue,
              let statusRaw = event.payload["data"]?["agent_status"]?.stringValue,
              let updated = snapshot?.updatingAgentStatus(
                  paneID: paneID,
                  status: AgentStatus(wire: statusRaw)
              )
        else { return false }
        snapshot = updated
        statusGeneration &+= 1
        onChange?()
        return true
    }

    private static let paneTopologyEventKinds: Set<String> = [
        "pane.created",
        "pane.closed",
        "pane.moved",
        "pane.agent_detected",
    ]
}

@MainActor
@Observable
final class MobileAppModel {
    var devices: [MobileDevice] = []
    var selectedDeviceID: UUID?
    var selectedSpaceID: String?
    /// The quick filter on the server's spaces and agents.
    var filterText = ""
    /// Opening an agent counts as activity for the "by activity" order.
    var selectedAgentPaneID: String? {
        didSet {
            guard let paneID = selectedAgentPaneID, let deviceID = selectedDeviceID else { return }
            activity.touch(AgentActivity.key(deviceID: deviceID, paneID: paneID), at: Date())
            activity.save()
        }
    }
    /// How the main screen lists agents; remembered between launches.
    enum ListOrder: String, CaseIterable {
        case bySpace
        case byActivity
    }
    var listOrder: ListOrder = ListOrder(
        rawValue: UserDefaults.standard.string(forKey: "mobile.listOrder") ?? ""
    ) ?? .bySpace {
        didSet { UserDefaults.standard.set(listOrder.rawValue, forKey: "mobile.listOrder") }
    }
    /// When each agent last had activity (a status or revision change, or the
    /// user opened it). herdr reports no such time, so it is stamped here.
    private(set) var activity = AgentActivity.load()
    /// The recent-activity row order last shown; kept while an agent is open.
    @ObservationIgnored private var frozenActivityOrder: [String] = []
    var showAddDevice = false
    /// A herdr pairing link the system opened Herdrm with (the iPhone Camera
    /// scanned the Mac's code); Add Device pairs with it right away.
    var pendingPairingLink: RelayPairingLink?

    func openPairingURL(_ url: URL) {
        guard let link = RelayPairingLink(url: url) else { return }
        pendingPairingLink = link
        showAddDevice = true
    }
    /// Bumped by sessions to publish nested (non-Observable) state changes.
    private(set) var revision = 0

    private let store = MobileDeviceStore()
    private var sessions: [UUID: MobileDeviceSession] = [:]

    init() {
        devices = store.load()
        selectedDeviceID = devices.first?.id
    }

    var selectedDevice: MobileDevice? {
        devices.first { $0.id == selectedDeviceID }
    }

    func session(for deviceID: UUID) -> MobileDeviceSession? {
        if let existing = sessions[deviceID] { return existing }
        guard let device = devices.first(where: { $0.id == deviceID }) else { return nil }
        let session = MobileDeviceSession(device: device)
        session.onChange = { [weak self] in self?.revision += 1 }
        session.onSnapshot = { [weak self] snapshot in
            guard let self else { return }
            let panes = snapshot.agents.map {
                AgentActivity.PaneState(paneID: $0.paneID, status: $0.status, revision: $0.revision)
            }
            if self.activity.observe(deviceID: deviceID, panes: panes, now: Date()) {
                self.activity.save()
            }
        }
        sessions[deviceID] = session
        return session
    }

    var selectedSession: MobileDeviceSession? {
        guard let selectedDeviceID else { return nil }
        return session(for: selectedDeviceID)
    }

    /// Observable connection state: sessions are plain classes, so views must
    /// read this (revision-tracked) rather than session.state directly.
    var selectedConnectionState: MobileConnectionState {
        _ = revision
        return selectedSession?.state ?? .idle
    }

    func connectSelected() {
        guard let session = selectedSession else { return }
        Task { await session.connect() }
    }

    func selectDevice(_ id: UUID) {
        guard id != selectedDeviceID else { return }
        selectedDeviceID = id
        selectedSpaceID = nil
        selectedAgentPaneID = nil
        connectSelected()
    }

    // MARK: - Device management

    func addDevice(
        name: String,
        host: String,
        port: UInt16,
        username: String,
        authMethod: MobileDevice.AuthMethod,
        password: String,
        identityID: UUID? = nil
    ) {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let device = MobileDevice(
            name: trimmedName.isEmpty ? host : trimmedName,
            host: host.trimmingCharacters(in: .whitespacesAndNewlines),
            port: port,
            username: username.trimmingCharacters(in: .whitespacesAndNewlines),
            authMethod: authMethod,
            identityID: identityID
        )
        if authMethod == .password {
            MobileSecretStore.setPassword(password, for: device.id)
        }
        devices.append(device)
        store.save(devices)
        selectDevice(device.id)
    }

    /// Adds a tailcat device: the token goes to the Keychain (keyed by the
    /// new device id), never into the device list. Same posture as the Mac
    /// app's `addTailcatDevice`; no host probe — tailcat has no shell.
    func addTailcatDevice(name: String, token: String) {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let device = MobileDevice(
            kind: .tailcat,
            name: trimmedName.isEmpty ? String(localized: "Tailcat device") : trimmedName
        )
        do {
            try TailcatCredentialStore.setToken(token, for: device.id)
        } catch {
            return
        }
        devices.append(device)
        store.save(devices)
        selectDevice(device.id)
    }

    /// A Mac paired by QR code through the relay (`MobileRelay.pair`). If it
    /// was paired before, the old entry is replaced so the Mac appears once.
    func addRelayDevice(_ device: MobileDevice) {
        if let old = devices.first(where: { $0.kind == .relay && $0.relay?.hostID == device.relay?.hostID }) {
            removeDevice(old)
        }
        devices.append(device)
        store.save(devices)
        selectDevice(device.id)
    }

    /// The line to enroll on a Mac: `echo '<line>' >> ~/.ssh/authorized_keys`.
    var deviceKeyAuthorizedLine: String {
        DeviceKey.authorizedKeysLine(DeviceKey.ensure())
    }

    /// This install's tailcat client public key ("nodekey:…") for a host's
    /// allow.list. Loaded lazily by the tailcat UI so SSH-only installs never
    /// create a client key.
    private(set) var tailcatClientPublicKey: String?
    /// Why the client key could not be read or replaced; shown in its place.
    private(set) var tailcatClientKeyError: String?

    func loadTailcatClientPublicKey() {
        guard tailcatClientPublicKey == nil else { return }
        do {
            tailcatClientPublicKey = try TailcatClientKeyStore.publicKey()
            tailcatClientKeyError = nil
        } catch {
            tailcatClientKeyError = (error as? LocalizedError)?.errorDescription ?? "\(error)"
        }
    }

    /// Replaces the shared client key, then restarts every tailcat bridge so
    /// it picks up the new identity: `ensureUp` hands back a live bridge
    /// as-is, so each one must be torn down before the reconnect.
    func regenerateTailcatClientKey() {
        do {
            tailcatClientPublicKey = try TailcatClientKeyStore.regenerate()
            tailcatClientKeyError = nil
        } catch {
            tailcatClientKeyError = (error as? LocalizedError)?.errorDescription ?? "\(error)"
            return
        }
        let tailcatIDs = devices.filter(\.isTailcat).map(\.id)
        let dropped = tailcatIDs.compactMap { sessions.removeValue(forKey: $0) }
        let reconnectSelected = selectedDevice?.isTailcat == true
        Task {
            // Sequential on purpose: sessions close, then bridges go down,
            // and only then does the selected device reconnect.
            for session in dropped {
                await session.disconnect()
            }
            for id in tailcatIDs {
                await TailcatBridgeManager.shared.tearDown(deviceID: id)
            }
            if reconnectSelected {
                connectSelected()
            }
        }
    }

    /// Saves an edited SSH server. An empty `password` keeps the stored one.
    /// A relay Mac only takes the new name. The pinned host key of the old
    /// address is forgotten when host or port changed, and the connection is
    /// redone when anything it depends on changed (`DeviceEditPlan`).
    func updateDevice(
        _ id: UUID,
        name: String,
        host: String,
        port: UInt16,
        username: String,
        authMethod: MobileDevice.AuthMethod,
        password: String,
        identityID: UUID?
    ) {
        guard let index = devices.firstIndex(where: { $0.id == id }) else { return }
        let old = devices[index]
        var new = old
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if old.kind == .ssh {
            new.host = host.trimmingCharacters(in: .whitespacesAndNewlines)
            new.port = port
            new.username = username.trimmingCharacters(in: .whitespacesAndNewlines)
            new.authMethod = authMethod
            new.identityID = authMethod == .identity ? identityID : nil
        }
        new.name = trimmedName.isEmpty ? (old.kind == .ssh ? new.host : old.name) : trimmedName
        let plan = DeviceEditPlan.make(
            old: old.editSettings, new: new.editSettings,
            newSecret: authMethod == .password && !password.isEmpty)
        if old.kind == .ssh {
            if let stale = plan.forgetHostKeyOf { KnownHostsStore.unpin(host: stale.host, port: stale.port) }
            if plan.clearPassword { MobileSecretStore.removePassword(for: id) }
            if authMethod == .password, !password.isEmpty { MobileSecretStore.setPassword(password, for: id) }
        }
        apply(new, at: index, reconnect: plan.reconnect)
    }

    /// Saves an edited tailcat server. An empty `token` keeps the stored one.
    func updateTailcatDevice(_ id: UUID, name: String, token: String) {
        guard let index = devices.firstIndex(where: { $0.id == id }) else { return }
        var new = devices[index]
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedName.isEmpty { new.name = trimmedName }
        let trimmedToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedToken.isEmpty {
            guard (try? TailcatCredentialStore.setToken(trimmedToken, for: id)) != nil else { return }
        }
        apply(new, at: index, reconnect: !trimmedToken.isEmpty)
    }

    private func apply(_ device: MobileDevice, at index: Int, reconnect: Bool) {
        devices[index] = device
        store.save(devices)
        guard reconnect else { return }
        let dropped = sessions.removeValue(forKey: device.id)
        let wasSelected = selectedDeviceID == device.id
        if wasSelected {
            selectedSpaceID = nil
            selectedAgentPaneID = nil
        }
        Task {
            // Sequential on purpose: the old session closes (and a tailcat
            // bridge goes down) before the new one connects.
            await dropped?.disconnect()
            if device.isTailcat { await TailcatBridgeManager.shared.tearDown(deviceID: device.id) }
            if wasSelected { connectSelected() }
        }
    }

    func removeDevice(_ device: MobileDevice) {
        if let session = sessions.removeValue(forKey: device.id) {
            Task { await session.disconnect() }
        }
        MobileSecretStore.removePassword(for: device.id)
        if device.isTailcat {
            TailcatCredentialStore.removeToken(for: device.id)
            Task { await TailcatBridgeManager.shared.tearDown(deviceID: device.id) }
        }
        KnownHostsStore.unpin(host: device.host, port: device.port)
        if device.kind == .relay {
            MobileRelay.forget(device.id)
            if let hostID = device.relay?.hostID { KnownHostsStore.unpin(host: "relay:\(hostID)", port: 0) }
        }
        devices.removeAll { $0.id == device.id }
        store.save(devices)
        if selectedDeviceID == device.id {
            selectedDeviceID = devices.first?.id
            selectedSpaceID = nil
            selectedAgentPaneID = nil
            connectSelected()
        }
    }

    // MARK: - New terminal / agent (same RPCs as the Mac app)

    /// Why the last create failed; shown as an alert.
    var actionError: String?
    private(set) var isCreating = false

    /// The space new tabs go into: the one on screen, else the server's
    /// focused or first space (nil only when the server has none).
    private var targetWorkspaceID: String? {
        guard let snapshot = selectedSession?.snapshot else { return selectedSpaceID }
        return selectedSpaceID ?? snapshot.focusedWorkspaceID ?? snapshot.workspaces.first?.workspaceID
    }

    func newTerminal() {
        create { session, transport, workspaceID in
            try await Self.newTab(transport, workspaceID: workspaceID, label: nil)
        }
    }

    /// A fresh tab in the space plus `agent.start`. Agent names are global on
    /// a herdr server, so a taken name retries with a short suffix.
    func newAgent(kind: String) {
        let label = newAgentLabel(kind: kind)
        create { session, transport, workspaceID in
            let paneID = try await Self.newTab(transport, workspaceID: workspaceID, label: label)
            do {
                do {
                    try await Self.startAgent(transport, name: kind, kind: kind, paneID: paneID)
                } catch HerdrError.rpc(let code, _) where code == "agent_name_taken" {
                    let suffix = String(UUID().uuidString.prefix(4)).lowercased()
                    try await Self.startAgent(transport, name: "\(kind)-\(suffix)", kind: kind, paneID: paneID)
                }
            } catch {
                _ = try? await transport.request(method: "pane.close", params: .object(["pane_id": .string(paneID)]))
                throw error
            }
            return paneID
        }
    }

    private func create(
        _ make: @escaping (MobileDeviceSession, MobileTransport, String?) async throws -> String
    ) {
        guard !isCreating, let session = selectedSession, let transport = session.transport else { return }
        let workspaceID = targetWorkspaceID
        isCreating = true
        Task {
            defer { isCreating = false }
            do {
                let paneID = try await make(session, transport, workspaceID)
                await session.refresh()
                if selectedSession === session { selectedAgentPaneID = paneID }
            } catch {
                actionError = (error as? LocalizedError)?.errorDescription ?? "\(error)"
            }
        }
    }

    /// `tab.create` in the space; with no space yet, a new space whose first
    /// pane is used instead (as on the Mac).
    private static func newTab(_ transport: MobileTransport, workspaceID: String?, label: String?) async throws -> String {
        var params: [String: JSONValue] = ["focus": .bool(false)]
        guard let workspaceID else {
            let result = try await transport.request(method: "workspace.create", params: .object(params))
            guard let paneID = result["root_pane"]?["pane_id"]?.stringValue
            else { throw HerdrError.malformedResponse("workspace.create returned no root_pane.pane_id") }
            return paneID
        }
        params["workspace_id"] = .string(workspaceID)
        if let label { params["label"] = .string(label) }
        let result = try await transport.request(method: "tab.create", params: .object(params))
        guard let paneID = result["root_pane"]?["pane_id"]?.stringValue
        else { throw HerdrError.malformedResponse("tab.create returned no root_pane.pane_id") }
        return paneID
    }

    /// `agent.start`, retried for up to two seconds while the new tab's shell
    /// is still starting (herdr answers `agent_pane_busy` until then).
    private static func startAgent(_ transport: MobileTransport, name: String, kind: String, paneID: String) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while true {
            do {
                _ = try await transport.request(method: "agent.start", params: .object([
                    "name": .string(name),
                    "kind": .string(kind),
                    "pane_id": .string(paneID),
                    "args": .array([]),
                ]))
                return
            } catch HerdrError.rpc(let code, let message) where code == "agent_pane_busy" {
                guard ContinuousClock.now < deadline else { throw HerdrError.rpc(code: code, message: message) }
                try await Task.sleep(for: .milliseconds(100))
            }
        }
    }

    /// Named after the space, like the Mac app ("cotabby", then "cotabby 2").
    private func newAgentLabel(kind: String) -> String {
        guard let snapshot = selectedSession?.snapshot else { return kind }
        let space = targetWorkspaceID.flatMap { id in snapshot.workspaces.first { $0.workspaceID == id } }
        let taken = Set(snapshot.agents.map { agent in
            agent.title(tabLabel: snapshot.tabs?.first { $0.tabID == agent.tabID }?.customLabel)
        })
        return NewAgentLabel.make(spaceLabel: space?.label, kind: kind, taken: taken)
    }

    // MARK: - Derived lists (mirror the Mac sidebar)

    var spaces: [WorkspaceInfo] {
        _ = revision
        return selectedSession?.snapshot?.workspaces ?? []
    }

    /// The filter applied to the selected server's spaces and agents.
    var spaceFilter: SpaceAgentFilter.Result {
        _ = revision
        return SpaceAgentFilter.apply(
            query: filterText,
            spaces: selectedSession?.snapshot?.workspaces ?? [],
            agents: selectedSession?.snapshot?.agents ?? [],
            title: { $0.title(tabLabel: self.tabLabel(for: $0)) }
        )
    }

    /// Agents in the selected space (nil = all), waiting-on-you first —
    /// the same Blocked > Done > Working > Idle order as the Mac app and Heeler.
    var agents: [AgentInfo] {
        _ = revision
        guard let snapshot = selectedSession?.snapshot else { return [] }
        var list = snapshot.agents
        if let selectedSpaceID {
            list = list.filter { $0.workspaceID == selectedSpaceID }
        }
        let filter = spaceFilter
        if filter.isFiltering {
            let kept = Set(filter.agents.map(\.paneID))
            list = list.filter { kept.contains($0.paneID) }
        }
        return list.sorted {
            if $0.status.sortBucket != $1.status.sortBucket {
                return $0.status.sortBucket < $1.status.sortBucket
            }
            return $0.paneID < $1.paneID
        }
    }

    /// Every agent on the selected server, the most recently active first,
    /// across all spaces. Agents with no recorded activity follow in the usual
    /// waiting-on-you-first order.
    var agentsByActivity: [AgentInfo] {
        _ = revision
        guard let snapshot = selectedSession?.snapshot else { return [] }
        // While an agent is open, keep the rows where they were: a working agent
        // changes all the time and would otherwise jump around under a push.
        if selectedAgentPaneID != nil, !frozenActivityOrder.isEmpty {
            let position = Dictionary(uniqueKeysWithValues: frozenActivityOrder.enumerated().map { ($1, $0) })
            return snapshot.agents.sorted {
                (position[$0.paneID] ?? Int.max, $0.paneID) < (position[$1.paneID] ?? Int.max, $1.paneID)
            }
        }
        let base = snapshot.agents.sorted {
            if $0.status.sortBucket != $1.status.sortBucket {
                return $0.status.sortBucket < $1.status.sortBucket
            }
            return $0.paneID < $1.paneID
        }
        let ordered = base.enumerated()
            .sorted { lhs, rhs in
                let d0 = lastActive(of: lhs.element) ?? .distantPast
                let d1 = lastActive(of: rhs.element) ?? .distantPast
                if d0 != d1 { return d0 > d1 }
                return lhs.offset < rhs.offset
            }
            .map(\.element)
        frozenActivityOrder = ordered.map(\.paneID)
        return ordered
    }

    /// The later of: when its transcript was last written on the device, and
    /// when this phone saw it change or opened it. Nil when neither is known.
    func lastActive(of agent: AgentInfo) -> Date? {
        _ = revision
        guard let session = selectedSession, let deviceID = selectedDeviceID else { return nil }
        let seen = activity.date(for: AgentActivity.key(deviceID: deviceID, paneID: agent.paneID))
        return [seen, session.agentLastWrite[agent.paneID]].compactMap { $0 }.max()
    }

    func tabLabel(for agent: AgentInfo) -> String? {
        _ = revision
        return selectedSession?.snapshot?.tabs?
            .first { $0.tabID == agent.tabID }?.customLabel
    }

    func spaceName(for workspaceID: String) -> String {
        _ = revision
        return selectedSession?.snapshot?.workspaces
            .first { $0.workspaceID == workspaceID }?.label ?? workspaceID
    }

    var selectedAgent: AgentInfo? {
        _ = revision
        return selectedSession?.snapshot?.agents.first { $0.paneID == selectedAgentPaneID }
    }

    /// Bare herdr terminal panes in the selected space (nil = all).
    var terminalPanes: [PaneInfo] {
        _ = revision
        guard let snapshot = selectedSession?.snapshot else { return [] }
        var panes = snapshot.ordinaryTerminalPanes
        if let selectedSpaceID {
            panes = panes.filter { $0.workspaceID == selectedSpaceID }
        }
        return panes.sorted { $0.paneID < $1.paneID }
    }

    var selectedTerminalPane: PaneInfo? {
        _ = revision
        return terminalPanes.first { $0.paneID == selectedAgentPaneID }
    }

    func terminalLabel(for pane: PaneInfo) -> String {
        _ = revision
        if let tabID = pane.tabID,
           let label = selectedSession?.snapshot?.tabs?
               .first(where: { $0.tabID == tabID })?.customLabel {
            return label
        }
        if let title = pane.terminalTitle, !title.isEmpty { return title }
        return String(localized: "Terminal")
    }
}
