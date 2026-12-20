import Foundation

/// What saving an edited server has to do besides storing the new values:
/// forget the old host key (a new address is a new trust decision), drop a
/// password the server no longer uses, and reconnect when the connection
/// itself changed. A relay Mac can only be renamed: pairing owns the rest.
public struct DeviceEditPlan: Equatable, Sendable {
    public enum Auth: Sendable, Equatable { case deviceKey, password, identity }

    public struct Settings: Sendable, Equatable {
        public var isRelay: Bool
        public var host: String
        public var port: UInt16
        public var username: String
        public var auth: Auth
        public var identityID: UUID?

        public init(isRelay: Bool, host: String, port: UInt16, username: String, auth: Auth, identityID: UUID?) {
            self.isRelay = isRelay
            self.host = host
            self.port = port
            self.username = username
            self.auth = auth
            self.identityID = identityID
        }
    }

    public struct HostKey: Sendable, Equatable {
        public let host: String
        public let port: UInt16
    }

    /// The old address whose pinned host key is dropped; nil to keep pins.
    public let forgetHostKeyOf: HostKey?
    public let clearPassword: Bool
    public let reconnect: Bool

    public init(forgetHostKeyOf: HostKey?, clearPassword: Bool, reconnect: Bool) {
        self.forgetHostKeyOf = forgetHostKeyOf
        self.clearPassword = clearPassword
        self.reconnect = reconnect
    }

    /// `newSecret`: a new password or token was typed (the empty field keeps the old one).
    public static func make(old: Settings, new: Settings, newSecret: Bool) -> DeviceEditPlan {
        if old.isRelay {
            return DeviceEditPlan(forgetHostKeyOf: nil, clearPassword: false, reconnect: false)
        }
        let oldHost = normalized(old.host), newHost = normalized(new.host)
        let addressChanged = oldHost != newHost || old.port != new.port
        let changed = addressChanged
            || old.username != new.username
            || old.auth != new.auth
            || old.identityID != new.identityID
            || newSecret
        return DeviceEditPlan(
            forgetHostKeyOf: addressChanged ? HostKey(host: old.host, port: old.port) : nil,
            clearPassword: old.auth == .password && new.auth != .password,
            reconnect: changed
        )
    }

    private static func normalized(_ host: String) -> String {
        host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}
