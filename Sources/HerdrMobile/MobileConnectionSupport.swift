import Foundation
import HerdrKit
import HerdrSSH

/// Where a connection attempt is, shown in the server list while it runs.
enum MobileConnectPhase: Equatable, Sendable {
    /// `tunnel`: the host is a Tailscale address, so the first packets may
    /// wait for the tunnel to wake up.
    case dialing(attempt: Int, tunnel: Bool)
    case hostKey
    case signingIn
    case findingHerdr
    case checkingHerdr
    case loadingList

    var title: String {
        switch self {
        case .dialing(let attempt, let tunnel):
            let base = tunnel
                ? String(localized: "Waiting for the Tailscale tunnel…")
                : String(localized: "Reaching the server…")
            return attempt > 1 ? base + " (\(attempt)/3)" : base
        case .hostKey: return String(localized: "Checking the server's key…")
        case .signingIn: return String(localized: "Signing in…")
        case .findingHerdr: return String(localized: "Finding herdr…")
        case .checkingHerdr: return String(localized: "Checking herdr…")
        case .loadingList: return String(localized: "Loading the list…")
        }
    }
}

/// A short, in-memory record of the latest connection attempt: what happened
/// and when, so a slow or failed connect can be explained.
@MainActor
final class MobileConnectionLog {
    private(set) var lines: [String] = []
    private var origin = Date()

    func begin(_ deviceName: String) {
        origin = Date()
        lines = ["0.0s  \(String(localized: "Connecting to \(deviceName)"))"]
    }

    func add(_ text: String) {
        let seconds = Date().timeIntervalSince(origin)
        lines.append(String(format: "%.1fs  ", seconds) + text)
        if lines.count > 200 { lines.removeFirst(lines.count - 200) }
    }

    var text: String { lines.joined(separator: "\n") }
}

extension MobileDevice {
    /// 100.64.0.0/10 (Tailscale's range) or a `.ts.net` name.
    var looksLikeTailscale: Bool {
        if host.lowercased().hasSuffix(".ts.net") { return true }
        let parts = host.split(separator: ".").compactMap { Int($0) }
        return parts.count == 4 && parts[0] == 100 && (64...127).contains(parts[1])
    }
}

enum MobileConnectionErrors {
    /// Worth another try right away: the network or the tunnel, not a wrong
    /// key or a changed host key.
    static func isRetryable(_ error: Error) -> Bool {
        if let ssh = error as? SSHError {
            switch ssh {
            case .connectionFailed, .timedOut, .unexpectedEOF, .targetUnreachable: return true
            default: return false
            }
        }
        if case HerdrError.connectionFailed = error { return true }
        return false
    }

    /// The link itself is gone (as opposed to a slow or refused request).
    static func isDefinitelyDead(_ error: Error) -> Bool {
        if let ssh = error as? SSHError {
            switch ssh {
            case .connectionInvalidated, .unexpectedEOF, .connectionFailed: return true
            default: return false
            }
        }
        if case HerdrError.connectionFailed = error { return true }
        return false
    }

    /// A failed request that may be the connection's fault.
    static func suggestsLostConnection(_ error: Error) -> Bool {
        if isDefinitelyDead(error) { return true }
        if let ssh = error as? SSHError {
            switch ssh {
            case .channelFailed, .timedOut: return true
            default: return false
            }
        }
        return false
    }

    static func describe(_ error: Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }
}

/// Plain-language text for the SSH layer's errors, instead of the case name.
extension SSHError: @retroactive LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .invalidEndpoint:
            return String(localized: "The server address isn't valid. Check it in the server's settings.")
        case .connectionFailed:
            return String(localized: "Couldn't reach the server. If it is on Tailscale, make sure Tailscale is on.")
        case .algorithmNegotiationFailed:
            return String(localized: "The server and this app don't share an SSH encryption method.")
        case .authenticationFailed:
            return String(localized: "The server didn't accept the key or password.")
        case .privateKeyUnreadable:
            return String(localized: "The key couldn't be read. The passphrase may be wrong.")
        case .timedOut:
            return String(localized: "The server didn't answer in time.")
        case .cancelled:
            return String(localized: "Cancelled.")
        case .channelFailed:
            return String(localized: "The connection to the server was interrupted.")
        case .forwardingDenied:
            return String(localized: "The server refused to forward the connection.")
        case .targetUnreachable:
            return String(localized: "The server's next hop isn't reachable.")
        case .streamLocalOpenFailed:
            return String(localized: "herdr isn't answering on the server. Is it running?")
        case .unexpectedEOF:
            return String(localized: "The server closed the connection.")
        case .responseTooLarge:
            return String(localized: "The server's reply was too large.")
        case .sftpUnavailable:
            return String(localized: "File transfer isn't available on this server.")
        case .sftpFailure:
            return String(localized: "The server refused the file operation.")
        case .connectionInvalidated:
            return String(localized: "The connection to the server dropped.")
        }
    }
}
