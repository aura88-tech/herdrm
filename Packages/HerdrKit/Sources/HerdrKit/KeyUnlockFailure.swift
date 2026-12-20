import Foundation

/// Why Face ID / the passcode didn't unlock a protected key. Built from the
/// LocalAuthentication error code (`LAError.Code.rawValue`), so this stays
/// free of the framework and testable.
public enum KeyUnlockFailure: Equatable, Sendable {
    case cancelled
    case notAccepted
    case lockedOut
    case passcodeNotSet
    /// No Face ID to use: not set up, or the user denied it to this app.
    case faceIDUnavailable
    case other(Int)

    public init(authCode: Int) {
        switch authCode {
        case -2, -4, -9, -1004: self = .cancelled
        case -1, -3: self = .notAccepted
        case -8: self = .lockedOut
        case -5: self = .passcodeNotSet
        case -6, -7: self = .faceIDUnavailable
        default: self = .other(authCode)
        }
    }

    public var isCancellation: Bool { self == .cancelled }
}
