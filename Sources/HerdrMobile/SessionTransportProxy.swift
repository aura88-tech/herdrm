import Foundation
import HerdrKit
import HerdrSSH

/// What screens talk to instead of a raw transport. It never goes away and is
/// never dead: every call asks the device's session for a live transport
/// first (waiting while it reconnects), and a request that fails because the
/// link dropped is retried once on the new one. A chat or terminal screen can
/// therefore stay open across a reconnect.
class SessionTransportProxy: MobileTransport, @unchecked Sendable {
    struct Link: Sendable {
        /// A connected transport, waiting for a reconnect when needed.
        let ready: @Sendable () async throws -> MobileTransport
        /// Tells the session this transport failed with `error`.
        let failed: @Sendable (MobileTransport, Error) async -> Void
    }

    private let link: Link

    init(link: Link) {
        self.link = link
    }

    func perform<T>(_ operation: @Sendable (MobileTransport) async throws -> T) async throws -> T {
        var retried = false
        while true {
            let transport = try await link.ready()
            do {
                return try await operation(transport)
            } catch {
                guard !retried, MobileConnectionErrors.suggestsLostConnection(error) else { throw error }
                retried = true
                await link.failed(transport, error)
            }
        }
    }

    func request(method: String, params: JSONValue) async throws -> JSONValue {
        try await perform { try await $0.request(method: method, params: params) }
    }

    func events(kinds: [String], statusPaneIDs: [String]) -> AsyncThrowingStream<HerdrEvent, Error> {
        let link = link
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let transport = try await link.ready()
                    for try await event in transport.events(kinds: kinds, statusPaneIDs: statusPaneIDs) {
                        continuation.yield(event)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func openTerminal(command: String, columns: Int, rows: Int) async throws -> SSHPTYChannel {
        try await perform { try await $0.openTerminal(command: command, columns: columns, rows: rows) }
    }

    /// The session owns the connection; a screen going away must not close it.
    func close() async {}
}

/// The SSH flavour: also runs short commands and uploads files, like the raw
/// SSH transport it stands in for.
final class SSHSessionTransportProxy: SessionTransportProxy, MobileCommandRunning, MobileAttachmentUploading,
    @unchecked Sendable {
    func runCommand(_ command: String, timeout: Duration) async throws -> (stdout: Data, status: Int32) {
        try await perform { transport in
            guard let runner = transport as? MobileCommandRunning else { throw MobileTransportError.uploadFailed }
            return try await runner.runCommand(command, timeout: timeout)
        }
    }

    func uploadAttachment(_ data: Data, originalName: String) async throws -> String {
        try await perform { transport in
            guard let uploader = transport as? MobileAttachmentUploading else {
                throw MobileTransportError.uploadFailed
            }
            return try await uploader.uploadAttachment(data, originalName: originalName)
        }
    }
}
