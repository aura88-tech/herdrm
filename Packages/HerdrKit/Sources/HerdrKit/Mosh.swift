#if os(macOS)
import Foundation

/// Running a device's terminals over mosh instead of `ssh -tt`. The `mosh`
/// wrapper uses ssh once to start `mosh-server` on the host, then runs
/// `mosh-client` over UDP, which keeps the pane alive across network changes
/// and sleep. Only the terminal moves: the sidebar's RPC tunnel and the stats
/// stream stay on SSH, and so does file transfer.
public enum Mosh {
    /// Seconds without contact after which a mosh-server exits: a day, long enough to ride out
    /// a night's sleep. The agent lives in herdr, so a server that ends only drops the view.
    public static let serverNetworkTimeout = 24 * 60 * 60

    /// Where to point ssh: the host (with any user), and a port for `ssh -p`,
    /// because mosh takes neither `host:port` nor `ssh://` destinations.
    public struct Destination: Equatable, Sendable {
        public let host: String
        public let port: Int?
    }

    public static let installHint =
        "mosh isn't installed on this Mac. Install it with: brew install mosh"

    public static func destination(for target: String) -> Destination {
        let normalized = SSHTunnel.sshDestination(target)
        let rest = normalized.hasPrefix("ssh://") ? String(normalized.dropFirst("ssh://".count)) : normalized

        var user = ""
        var hostAndPort = Substring(rest)
        if let at = rest.lastIndex(of: "@") {
            user = String(rest[...at])
            hostAndPort = rest[rest.index(after: at)...]
        }

        if hostAndPort.hasPrefix("["), let close = hostAndPort.firstIndex(of: "]") {
            let host = hostAndPort[hostAndPort.index(after: hostAndPort.startIndex)..<close]
            let tail = hostAndPort[hostAndPort.index(after: close)...]
            return Destination(host: user + host, port: tail.hasPrefix(":") ? validPort(tail.dropFirst()) : nil)
        }
        // A lone colon is host:port; several are a bare IPv6 address.
        if hostAndPort.filter({ $0 == ":" }).count == 1,
           let colon = hostAndPort.lastIndex(of: ":"),
           let port = validPort(hostAndPort[hostAndPort.index(after: colon)...]) {
            return Destination(host: user + hostAndPort[..<colon], port: port)
        }
        return Destination(host: user + hostAndPort, port: nil)
    }

    private static func validPort(_ text: Substring) -> Int? {
        guard let port = Int(text), (1...65535).contains(port) else { return nil }
        return port
    }

    /// The first `mosh` found along a PATH.
    public static func locate(
        inPATH path: String?,
        isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
    ) -> String? {
        (path ?? "").split(separator: ":")
            .map { "\($0)/mosh" }
            .first(where: isExecutable)
    }

    /// Arguments for the mosh wrapper. `remoteCommand` runs under `sh` on the
    /// host in place of a login shell. `sshArguments` are joined into mosh's
    /// `--ssh` string, so none may contain a space.
    static func arguments(
        sshExecutable: String,
        sshArguments: [String],
        target: String,
        remoteCommand: String?
    ) -> [String] {
        let destination = destination(for: target)
        var ssh = [sshExecutable] + sshArguments
        if let port = destination.port { ssh += ["-p", String(port)] }
        var arguments = [
            "--ssh=\(ssh.joined(separator: " "))",
            // sshd's exec PATH has neither Homebrew nor ~/.local, where mosh-server lives.
            // mosh-server also never exits on its own once its client is gone (the Mac quit or
            // slept through the shutdown), so a day without contact ends it.
            "--server=env PATH=\"$HOME/.local/bin:$HOME/.cargo/bin:/opt/homebrew/bin:/usr/local/bin:$PATH\" MOSH_SERVER_NETWORK_TMOUT=\(serverNetworkTimeout) mosh-server",
            destination.host,
        ]
        if let remoteCommand { arguments += ["--", "/bin/sh", "-c", remoteCommand] }
        return arguments
    }
}
#endif
