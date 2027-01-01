import Foundation
import HerdrKit
import PhotosUI
import SwiftUI
import UIKit

/// A transport that can run a short command on the device (SSH). The chat reads
/// the agent's transcript this way; without one it still answers choices and
/// sends prompts, both of which are herdr RPCs.
protocol MobileCommandRunning: AnyObject {
    func runCommand(_ command: String, timeout: Duration) async throws -> (stdout: Data, status: Int32)
}

/// A transport that can put a file on the device (SSH) and returns its path there.
protocol MobileAttachmentUploading: AnyObject {
    func uploadAttachment(_ data: Data, originalName: String) async throws -> String
}

/// A file picked in the composer, on its way to the device.
struct ChatAttachment: Equatable, Identifiable {
    enum State: Equatable {
        case uploading
        case ready(path: String)
        case failed(String)
    }

    let id = UUID()
    let name: String
    var state: State

    var path: String? {
        if case .ready(let path) = state { return path }
        return nil
    }
    var isUploading: Bool { state == .uploading }
}

/// Drives one agent's Chat tab: polls the transcript tail over SSH while the tab
/// is visible, reads the pane's screen while herdr reports the agent blocked,
/// and answers the choice the agent waits on with the keys its TUI expects.
///
/// Only official herdr methods are used: `pane.read` (visible text),
/// `pane.send_input` (one key per request) and `agent.prompt`.
@MainActor
final class MobileAgentChatModel: ObservableObject {
    enum Availability: Equatable {
        case loading
        case ready
        /// herdr reports no session id for this pane (no official integration).
        case noSession
        /// The agent is not one the chat can read.
        case unsupportedAgent
        /// The transport has no shell (tailcat).
        case noShell
        /// No transcript file for this session on the device.
        case missing
        case failed(String)
    }

    enum Answering: Equatable {
        /// Keys are going out for this option (0 = submit, -1 = cancel).
        case sending(Int)
        /// Sent; waiting for the prompt to go away.
        case waiting(fingerprint: String, since: Date)
    }

    @Published private(set) var items: [AgentChatItem] = []
    @Published private(set) var availability: Availability = .loading
    @Published private(set) var choice: AgentPendingChoice?
    @Published private(set) var answering: Answering?
    @Published var notice: String?
    /// Prompts sent from the composer that the transcript has not shown yet.
    @Published private(set) var outgoing: [String] = []
    /// How many user messages the transcript had when each pending one was sent.
    private var outgoingSince: [String: Int] = [:]
    @Published private(set) var status: AgentStatus
    /// The files attached to the next message, each on its way to (or already on) the device.
    @Published private(set) var attachments: [ChatAttachment] = []
    static let maxAttachments = 10
    /// Showing the cached chat while the newer part is still being read.
    @Published private(set) var isCatchingUp = false

    /// `question`: a message was just sent; put it at the top with the reply below it.
    enum ScrollEdge { case top, bottom, question }
    struct ScrollRequest: Equatable { let edge: ScrollEdge; let serial: Int }
    /// Set by tapping the session's name: top first, then the end, alternating.
    @Published private(set) var scrollRequest: ScrollRequest?

    func toggleScrollEdge() {
        let next: ScrollEdge = scrollRequest?.edge == .top ? .bottom : .top
        scrollRequest = ScrollRequest(edge: next, serial: (scrollRequest?.serial ?? 0) + 1)
    }

    /// Further behind the file's end than this, the cached chat is dropped for a fresh tail
    /// instead of being read forward 256 KB at a time (a 90 MB session took over a minute).
    static let catchUpLimit = 1024 * 1024

    let kind: AgentChatKind?
    let paneID: String
    private let transport: MobileTransport
    /// The transcript being read. herdr keeps naming the session the pane started with,
    /// but Claude moves on to a new one after compaction (`continued-in`), so this follows it.
    private var sessionID: String?
    private var followHops = 0
    /// The newest `continued-in` target seen in anything read (fresh or cached).
    private var continuedInto: String?
    private var parser: (any AgentChatTranscriptParsing)?
    private var path: String?
    private var offset: Int?
    private var missingUntil: Date?
    private var loop: Task<Void, Never>?
    private var wake = false
    private var uploadTasks: [UUID: Task<Void, Never>] = [:]
    private var photoSerial = 0
    /// The agent left `blocked` after the last answer went out.
    private var leftBlockedSinceAnswer = false

    static let pollInterval: Duration = .milliseconds(1500)
    /// Kept small: over a relayed (DERP) path 3 MB took ~19 s, past the 20 s
    /// command timeout, and starved the terminal on the shared connection.
    static let firstReadBytes = 256 * 1024
    static let laterReadBytes = 256 * 1024
    /// How long an answer may go unacknowledged before the card comes back.
    static let answerTimeout: TimeInterval = 8

    /// Names this chat's on-disk transcript cache (device + pane); nil = none.
    private let cacheKey: String?
    private var tailBytes = Data()
    private var tailStart = 0
    private var lastCacheWrite = Date.distantPast
    private static let cachedTailBytes = 256 * 1024

    init(transport: MobileTransport, agent: AgentInfo, cacheKey: String? = nil) {
        self.transport = transport
        self.cacheKey = cacheKey
        paneID = agent.paneID
        kind = AgentChatKind(agentKind: agent.agentKindRaw)
        sessionID = kind?.sessionID(from: agent.agentSession)
        status = agent.status
        if kind == nil {
            availability = .unsupportedAgent
        } else if !(transport is MobileCommandRunning) {
            availability = .noShell
        } else if sessionID == nil {
            availability = .noSession
        } else {
            restoreFromCache()
        }
    }

    /// Fills the chat from the last transcript tail read on this phone, so it
    /// opens with its history; polling then continues from where that ended.
    private func restoreFromCache() {
        guard let cacheKey, let kind, let sessionID,
              let cached = MobileCache.read(CachedTranscript.self, name: CachedTranscript.name(for: cacheKey)),
              cached.sessionID == sessionID, !cached.body.isEmpty
        else { return }
        var restored = Self.makeParser(kind, startsMidFile: cached.start > 0)
        guard restored.ingest(cached.body) || !restored.items.isEmpty else { return }
        parser = restored
        items = restored.items
        path = cached.path
        offset = cached.start + cached.body.count
        tailBytes = cached.body
        tailStart = cached.start
        noteContinuation(in: cached.body)
        availability = .ready
        isCatchingUp = true
    }

    /// Keeps the last 256 KB read and writes it out (at most every 3 s).
    private func remember(_ chunk: AgentChatRemoteSource.Chunk, continuing: Bool) {
        guard let cacheKey, let sessionID else { return }
        if continuing {
            tailBytes.append(chunk.body)
        } else {
            tailBytes = chunk.body
            tailStart = chunk.start
        }
        if tailBytes.count > Self.cachedTailBytes {
            tailBytes = tailBytes.suffix(Self.cachedTailBytes)
            tailStart = chunk.end - tailBytes.count
        }
        guard Date().timeIntervalSince(lastCacheWrite) > 3 else { return }
        lastCacheWrite = Date()
        MobileCache.write(
            CachedTranscript(sessionID: sessionID, path: chunk.path, start: tailStart, body: tailBytes),
            name: CachedTranscript.name(for: cacheKey), prefix: "chat", keepNewest: 40
        )
    }

    var pendingToolCall: AgentChatToolCall? { parser?.pendingToolCall }

    // MARK: - Lifecycle

    func start() {
        guard loop == nil else { return }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.pollTranscript()
                await self.pollScreen()
                await self.sleepUntilNextPoll()
            }
        }
    }

    func stop() {
        loop?.cancel()
        loop = nil
    }

    /// herdr's status for the pane changed (from the session's event pump).
    func update(status: AgentStatus) {
        guard status != self.status else { return }
        if self.status == .blocked { leftBlockedSinceAnswer = true }
        self.status = status
        pollSoon()
    }

    func pollSoon() { wake = true }

    private func sleepUntilNextPoll() async {
        let deadline = ContinuousClock.now + Self.pollInterval
        while !Task.isCancelled, !wake, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(100))
        }
        wake = false
    }

    // MARK: - Transcript

    private func pollTranscript() async {
        var moreToRead = false
        defer { if !moreToRead { isCatchingUp = false } }
        guard let kind, sessionID != nil, let runner = transport as? MobileCommandRunning else { return }
        if let missingUntil, missingUntil > Date() { return }
        for _ in 0..<8 {
            guard let sessionID else { return }
            let first = parser == nil
            guard let command = AgentChatRemoteSource.command(
                agent: kind, sessionID: sessionID, knownPath: path, offset: offset,
                maxBytes: first ? Self.firstReadBytes : Self.laterReadBytes
            ) else {
                availability = .noSession
                return
            }
            let output: (stdout: Data, status: Int32)
            do {
                output = try await runner.runCommand(command, timeout: .seconds(20))
            } catch {
                if items.isEmpty { availability = .failed((error as? LocalizedError)?.errorDescription ?? "\(error)") }
                return
            }
            guard !Task.isCancelled else { return }
            if output.status == AgentChatRemoteSource.missingStatus {
                missingUntil = Date().addingTimeInterval(10)
                if items.isEmpty { availability = .missing }
                return
            }
            guard let chunk = AgentChatRemoteSource.parse(output.stdout) else {
                if items.isEmpty { availability = .failed(String(localized: "The device returned an unreadable transcript.")) }
                return
            }
            let continuing = !(first || chunk.start != offset || chunk.path != path)
            if continuing, chunk.size - chunk.end > Self.catchUpLimit {
                // Far behind: skip to the file's tail rather than reading it all forward.
                parser = nil
                offset = nil
                tailBytes = Data()
                tailStart = 0
                continue
            }
            if !continuing {
                parser = Self.makeParser(kind, startsMidFile: chunk.start > 0)
            }
            remember(chunk, continuing: continuing && !tailBytes.isEmpty)
            path = chunk.path
            offset = chunk.end
            if parser?.ingest(chunk.body) == true, let parsed = parser?.items {
                items = parsed
                reconcileOutgoing()
            }
            availability = .ready
            noteContinuation(in: chunk.body)
            if !chunk.hasMore, followContinuation() { continue }
            guard chunk.hasMore, !chunk.body.isEmpty else { return }
        }
        moreToRead = true
    }

    /// Remembers where a Claude transcript says it was carried on (`continued-in`).
    private func noteContinuation(in body: Data) {
        guard kind == .claude else { return }
        let marker = Data("\"continuedInSessionId\":\"".utf8)
        guard let hit = body.range(of: marker, options: .backwards) else { return }
        let rest = body[hit.upperBound...].prefix(36)
        guard rest.count == 36, let next = String(data: rest, encoding: .utf8),
              next.allSatisfy({ $0.isHexDigit || $0 == "-" }) else { return }
        continuedInto = next
    }

    /// Switches to the continuation file and starts the read over. Returns whether it switched.
    private func followContinuation() -> Bool {
        guard let next = continuedInto, next != sessionID, followHops < 5 else { return false }
        followHops += 1
        sessionID = next
        continuedInto = nil
        parser = nil
        path = nil
        offset = nil
        tailBytes = Data()
        tailStart = 0
        items = []
        return true
    }

    private static func makeParser(_ kind: AgentChatKind, startsMidFile: Bool) -> any AgentChatTranscriptParsing {
        switch kind {
        case .claude: return AgentChatClaudeTranscript(startsMidFile: startsMidFile)
        case .codex: return AgentChatCodexTranscript(startsMidFile: startsMidFile)
        }
    }

    private func reconcileOutgoing() {
        guard !outgoing.isEmpty else { return }
        let userTexts = items.compactMap { item -> String? in
            if case .user(let text, _) = item.content { return text }
            return nil
        }
        let seen = userTexts.suffix(20).map(Self.normalized).filter { !$0.isEmpty }
        outgoing.removeAll { sent in
            let key = Self.normalized(sent)
            // Same text once the quirks are ignored, or, whatever the text, a
            // newer user message has landed in the transcript since it was sent.
            if seen.contains(where: { Self.sameMessage($0, key) }) { return true }
            if let base = outgoingSince[sent], userTexts.count > base { return true }
            return false
        }
        outgoingSince = outgoingSince.filter { outgoing.contains($0.key) }
    }

    /// The transcript can store a prompt differently from what was sent:
    /// whitespace changes, an attached image becomes "[Image #N]" with the file
    /// path dropped. Compare what is left once those are removed.
    private static func normalized(_ text: String) -> String {
        var t = text
        t = t.replacingOccurrences(of: #"\[Image #\d+\]"#, with: " ", options: .regularExpression)
        t = t.replacingOccurrences(of: #"'/[^']*'"#, with: " ", options: .regularExpression)
        t = t.replacingOccurrences(of: #"(?<!\S)/\S+\.[A-Za-z0-9]{2,5}(?!\S)"#, with: " ", options: .regularExpression)
        return t.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func sameMessage(_ a: String, _ b: String) -> Bool {
        if a == b { return true }
        let (short, long) = a.count <= b.count ? (a, b) : (b, a)
        return short.count >= 20 && long.hasPrefix(short)
    }

    // MARK: - Pending choice

    /// The screen is read only while the agent may be waiting on a choice: herdr
    /// says blocked, or a tool call is still open while the agent is not working.
    private var mayBeWaiting: Bool {
        status == .blocked || (pendingToolCall != nil && status != .working)
    }

    private func pollScreen() async {
        guard kind != nil else { return }
        if case .sending = answering { return }
        guard mayBeWaiting else {
            choice = nil
            settleAnswer(current: nil)
            return
        }
        let current = await readChoice()
        settleAnswer(current: current)
        choice = current
    }

    private func readChoice() async -> AgentPendingChoice? {
        do {
            let result = try await transport.request(
                method: "pane.read",
                params: .object([
                    "pane_id": .string(paneID),
                    "source": .string("visible"),
                    "format": .string("text"),
                ])
            )
            return result["read"]?["text"]?.stringValue.flatMap(AgentChoicePrompt.parse)
        } catch {
            return nil
        }
    }

    /// An answer is done once its prompt is gone, replaced, or herdr has seen the
    /// agent leave `blocked` (a re-shown plan prompt looks the same as the old one).
    private func settleAnswer(current: AgentPendingChoice?) {
        guard case .waiting(let fingerprint, let since) = answering else { return }
        if current?.fingerprint != fingerprint || leftBlockedSinceAnswer {
            answering = nil
        } else if Date().timeIntervalSince(since) > Self.answerTimeout {
            answering = nil
            notice = String(localized: "The agent didn't respond to that answer. Check the Terminal tab.")
        }
    }

    /// Picks `option`; for options that take words, types `text` into it and submits.
    func choose(_ option: AgentPendingChoice.Option, text: String? = nil) {
        guard let kind, answering == nil else { return }
        answering = .sending(option.number)
        notice = nil
        Task {
            guard let fresh = await verifiedChoice() else { return }
            guard let target = fresh.options.first(where: { $0.number == option.number }) else {
                answering = nil
                return
            }
            let ok = await send(AgentChoiceKeys.select(target, in: fresh, agent: kind))
            var typed = false
            if ok, let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty, target.acceptsText {
                try? await Task.sleep(for: .milliseconds(350))
                typed = await sendText(text)
                try? await Task.sleep(for: .milliseconds(200))
                typed = await send(["enter"]) && typed
            }
            guard ok, text == nil || typed else {
                answering = nil
                notice = String(localized: "Couldn't send the answer. Check the connection and try again.")
                return
            }
            if fresh.isMultiSelect, target.isChecked != nil {
                // A toggle: the question stays; show the new checkbox state.
                answering = nil
                choice = await readChoice() ?? fresh
                return
            }
            leftBlockedSinceAnswer = false
            answering = .waiting(fingerprint: fresh.fingerprint, since: Date())
            pollSoon()
        }
    }

    /// Multi-select: confirms the ticked options.
    func submit() {
        guard let kind, answering == nil else { return }
        answering = .sending(0)
        Task {
            guard let fresh = await verifiedChoice() else { return }
            guard await send(AgentChoiceKeys.submit(fresh, agent: kind)) else {
                answering = nil
                notice = String(localized: "Couldn't send the answer. Check the connection and try again.")
                return
            }
            leftBlockedSinceAnswer = false
            answering = .waiting(fingerprint: fresh.fingerprint, since: Date())
            pollSoon()
        }
    }

    /// Esc: dismisses the prompt (Claude treats it as "No").
    func cancelChoice() {
        guard answering == nil else { return }
        answering = .sending(-1)
        Task {
            guard let fresh = await verifiedChoice() else { return }
            _ = await send(AgentChoiceKeys.cancel)
            leftBlockedSinceAnswer = false
            answering = .waiting(fingerprint: fresh.fingerprint, since: Date())
            pollSoon()
        }
    }

    /// Re-reads the screen right before typing: a digit sent after the prompt
    /// closed would land in the agent's input box as text.
    private func verifiedChoice() async -> AgentPendingChoice? {
        let shown = choice
        let fresh = await readChoice()
        guard let fresh, let shown, fresh.fingerprint == shown.fingerprint else {
            choice = fresh
            answering = nil
            notice = String(localized: "The question changed. Check the options again.")
            return nil
        }
        return fresh
    }

    /// One key per request: Claude Code ignores two digits that arrive in one read.
    private func send(_ keys: [String]) async -> Bool {
        for (index, key) in keys.enumerated() {
            if index > 0 { try? await Task.sleep(for: .milliseconds(90)) }
            do {
                _ = try await transport.request(
                    method: "pane.send_input",
                    params: .object(["pane_id": .string(paneID), "keys": .array([.string(key)])])
                )
            } catch {
                return false
            }
        }
        return true
    }

    private func sendText(_ text: String) async -> Bool {
        do {
            _ = try await transport.request(
                method: "pane.send_input",
                params: .object(["pane_id": .string(paneID), "text": .string(text)])
            )
            return true
        } catch {
            return false
        }
    }

    // MARK: - Composer

    /// Whether this device can take a file (SSH only; tailcat has no shell).
    var canAttach: Bool { transport is MobileAttachmentUploading }

    /// Reads the picked file and sends it to the device; the composer shows it
    /// as a chip until the message goes out.
    func attach(fileAt url: URL) {
        upload(name: url.lastPathComponent) {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard size <= AttachmentUpload.maximumBytes else {
                throw AttachError.tooLarge(AttachmentUpload.maximumBytes / (1024 * 1024))
            }
            return try await Task.detached { try Data(contentsOf: url) }.value
        }
    }

    /// Sends an image picked from the photo library. PNG, JPEG and GIF go as
    /// they are; anything else (HEIC, the iPhone default) becomes a JPEG, since
    /// agents cannot read HEIC.
    func attach(photo item: PhotosPickerItem) {
        let type = item.supportedContentTypes.first { $0.conforms(to: .image) }
        let stamp = Int(Date().timeIntervalSince1970)
        photoSerial += 1
        let serial = photoSerial
        let keepsFormat = type.map { $0.conforms(to: .png) || $0.conforms(to: .jpeg) || $0.conforms(to: .gif) } ?? false
        let ext = keepsFormat ? (type?.preferredFilenameExtension ?? "jpg") : "jpg"
        upload(name: "photo-\(stamp)-\(serial).\(ext)") {
            let data = try await Self.loadPhotoData(item)
            let bytes: Data
            if keepsFormat {
                bytes = data
            } else {
                guard let image = UIImage(data: data), let jpeg = image.jpegData(compressionQuality: 0.9) else {
                    throw AttachError.unreadablePhoto("unsupported image data")
                }
                bytes = jpeg
            }
            guard bytes.count <= AttachmentUpload.maximumBytes else {
                throw AttachError.tooLarge(AttachmentUpload.maximumBytes / (1024 * 1024))
            }
            return bytes
        }
    }

    /// The picker's bytes. Data first; if the system refuses, the file it
    /// hands out (some library items only load that way). Both failures are
    /// named in the error, so the composer says why.
    private static func loadPhotoData(_ item: PhotosPickerItem) async throws -> Data {
        var reasons: [String] = []
        do {
            if let data = try await item.loadTransferable(type: Data.self) { return data }
            reasons.append("no data")
        } catch {
            reasons.append(error.localizedDescription)
        }
        do {
            if let picked = try await item.loadTransferable(type: PickedImageFile.self) {
                defer { try? FileManager.default.removeItem(at: picked.url) }
                return try Data(contentsOf: picked.url)
            }
            reasons.append("no file")
        } catch {
            reasons.append(error.localizedDescription)
        }
        throw AttachError.unreadablePhoto(reasons.joined(separator: "; "))
    }

    private func upload(name: String, load: @escaping @Sendable () async throws -> Data) {
        guard let uploader = transport as? MobileAttachmentUploading,
              attachments.count < Self.maxAttachments else { return }
        var current = ChatAttachment(name: name, state: .uploading)
        let id = current.id
        attachments.append(current)
        uploadTasks[id] = Task { [weak self] in
            defer { self?.uploadTasks[id] = nil }
            do {
                let data = try await load()
                let path = try await uploader.uploadAttachment(data, originalName: name)
                guard !Task.isCancelled else { return }
                current.state = .ready(path: path)
            } catch {
                guard !Task.isCancelled else { return }
                current.state = .failed(
                    (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                )
            }
            if let index = self?.attachments.firstIndex(where: { $0.id == id }) {
                self?.attachments[index] = current
            }
        }
    }

    func removeAttachment(_ id: UUID) {
        uploadTasks[id]?.cancel()
        uploadTasks[id] = nil
        attachments.removeAll { $0.id == id }
    }

    var isUploading: Bool { attachments.contains { $0.isUploading } }

    private enum AttachError: LocalizedError {
        case tooLarge(Int)
        case unreadablePhoto(String)
        var errorDescription: String? {
            switch self {
            case .tooLarge(let megabytes):
                return String(localized: "The file is larger than \(megabytes) MB.")
            case .unreadablePhoto(let detail):
                return String(localized: "Couldn't read the photo: \(detail)")
            }
        }
    }

    func sendPrompt(_ text: String) {
        if isUploading { return }
        let sentAttachments = attachments
        let full = AttachmentUpload.promptText(message: text, paths: sentAttachments.compactMap(\.path))
        guard !full.isEmpty else { return }
        attachments = []
        outgoingSince[full] = items.reduce(0) { count, item in
            if case .user = item.content { return count + 1 }
            return count
        }
        outgoing.append(full)
        scrollRequest = ScrollRequest(edge: .question, serial: (scrollRequest?.serial ?? 0) + 1)
        Task {
            do {
                _ = try await transport.request(
                    method: "agent.prompt",
                    params: .object(["target": .string(paneID), "text": .string(full)])
                )
                pollSoon()
            } catch {
                outgoing.removeAll { $0 == full }
                outgoingSince[full] = nil
                if attachments.isEmpty { attachments = sentAttachments }
                notice = (error as? LocalizedError)?.errorDescription
                    ?? String(localized: "Couldn't send the message.")
            }
        }
    }

    /// Interrupts the agent's current turn, as Esc does in its terminal.
    func interrupt() {
        Task { _ = await send(["esc"]) }
    }
}

/// A picked library image as a file: the system copies it into a temporary
/// location, which is moved aside before the picker removes it.
private struct PickedImageFile: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .image) { received in
            let copy = FileManager.default.temporaryDirectory
                .appendingPathComponent("picked-\(UUID().uuidString)")
            try FileManager.default.copyItem(at: received.file, to: copy)
            return PickedImageFile(url: copy)
        }
    }
}
