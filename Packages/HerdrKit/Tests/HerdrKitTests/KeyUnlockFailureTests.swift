import XCTest
@testable import HerdrKit

/// Why unlocking a Face ID-protected key failed, from the LocalAuthentication
/// error code (`LAError.Code` raw values), so the app can say it plainly.
final class KeyUnlockFailureTests: XCTestCase {
    func testCancellationsAreCancelled() {
        for code in [-2, -4, -9, -1004] {
            XCTAssertEqual(KeyUnlockFailure(authCode: code), .cancelled, "code \(code)")
        }
    }

    func testAWrongFaceOrCodeIsNotAccepted() {
        XCTAssertEqual(KeyUnlockFailure(authCode: -1), .notAccepted)
        XCTAssertEqual(KeyUnlockFailure(authCode: -3), .notAccepted)
    }

    func testLockoutAndMissingPasscodeAreTheirOwnCases() {
        XCTAssertEqual(KeyUnlockFailure(authCode: -8), .lockedOut)
        XCTAssertEqual(KeyUnlockFailure(authCode: -5), .passcodeNotSet)
    }

    func testFaceIDUnavailableCoversDeniedToTheApp() {
        XCTAssertEqual(KeyUnlockFailure(authCode: -6), .faceIDUnavailable)
        XCTAssertEqual(KeyUnlockFailure(authCode: -7), .faceIDUnavailable)
    }

    func testAnUnknownCodeIsKept() {
        XCTAssertEqual(KeyUnlockFailure(authCode: -999), .other(-999))
    }

    func testOnlyCancelledIsACancellation() {
        XCTAssertTrue(KeyUnlockFailure.cancelled.isCancellation)
        XCTAssertFalse(KeyUnlockFailure.notAccepted.isCancellation)
        XCTAssertFalse(KeyUnlockFailure.faceIDUnavailable.isCancellation)
    }
}
