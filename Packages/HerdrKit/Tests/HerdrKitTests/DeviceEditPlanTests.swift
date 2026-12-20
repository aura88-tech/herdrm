import XCTest
@testable import HerdrKit

/// What saving an edited server has to do besides storing the new values:
/// forget the old host key, drop a stale password, reconnect.
final class DeviceEditPlanTests: XCTestCase {
    private let key = UUID()

    private func ssh(
        host: String = "mac.local", port: UInt16 = 22, user: String = "me",
        auth: DeviceEditPlan.Auth = .identity, identity: UUID? = nil
    ) -> DeviceEditPlan.Settings {
        .init(isRelay: false, host: host, port: port, username: user, auth: auth, identityID: identity)
    }

    func testRenamingOnlyChangesNothingElse() {
        let plan = DeviceEditPlan.make(old: ssh(), new: ssh(), newSecret: false)
        XCTAssertEqual(plan, DeviceEditPlan(forgetHostKeyOf: nil, clearPassword: false, reconnect: false))
    }

    func testAnotherHostForgetsTheOldHostKeyAndReconnects() {
        let plan = DeviceEditPlan.make(old: ssh(host: "a.local"), new: ssh(host: "b.local"), newSecret: false)
        XCTAssertEqual(plan.forgetHostKeyOf?.host, "a.local")
        XCTAssertEqual(plan.forgetHostKeyOf?.port, 22)
        XCTAssertTrue(plan.reconnect)
    }

    func testAnotherPortForgetsTheOldHostKey() {
        let plan = DeviceEditPlan.make(old: ssh(port: 22), new: ssh(port: 2222), newSecret: false)
        XCTAssertEqual(plan.forgetHostKeyOf?.port, 22)
        XCTAssertTrue(plan.reconnect)
    }

    func testHostCaseAndSpacesAreNotAChange() {
        let plan = DeviceEditPlan.make(old: ssh(host: "Mac.local"), new: ssh(host: " mac.local "), newSecret: false)
        XCTAssertNil(plan.forgetHostKeyOf)
        XCTAssertFalse(plan.reconnect)
    }

    func testAnotherLoginReconnectsButKeepsTheHostKey() {
        let plan = DeviceEditPlan.make(old: ssh(user: "me"), new: ssh(user: "root"), newSecret: false)
        XCTAssertNil(plan.forgetHostKeyOf)
        XCTAssertTrue(plan.reconnect)
    }

    func testAnotherKeyOrAuthenticationReconnects() {
        XCTAssertTrue(DeviceEditPlan.make(old: ssh(identity: nil), new: ssh(identity: key), newSecret: false).reconnect)
        XCTAssertTrue(DeviceEditPlan.make(old: ssh(auth: .identity), new: ssh(auth: .deviceKey), newSecret: false).reconnect)
    }

    func testLeavingPasswordAuthenticationDropsThePassword() {
        let plan = DeviceEditPlan.make(old: ssh(auth: .password), new: ssh(auth: .identity), newSecret: false)
        XCTAssertTrue(plan.clearPassword)
    }

    func testKeepingPasswordAuthenticationKeepsThePassword() {
        let plan = DeviceEditPlan.make(old: ssh(auth: .password), new: ssh(auth: .password), newSecret: false)
        XCTAssertFalse(plan.clearPassword)
        XCTAssertFalse(plan.reconnect)
    }

    func testANewPasswordOrTokenReconnects() {
        let plan = DeviceEditPlan.make(old: ssh(auth: .password), new: ssh(auth: .password), newSecret: true)
        XCTAssertTrue(plan.reconnect)
        XCTAssertFalse(plan.clearPassword)
    }

    func testARelayDeviceOnlyEverRenames() {
        let old = DeviceEditPlan.Settings(isRelay: true, host: "h", port: 22, username: "me", auth: .deviceKey, identityID: nil)
        let new = DeviceEditPlan.Settings(isRelay: true, host: "other", port: 1, username: "you", auth: .password, identityID: key)
        let plan = DeviceEditPlan.make(old: old, new: new, newSecret: true)
        XCTAssertEqual(plan, DeviceEditPlan(forgetHostKeyOf: nil, clearPassword: false, reconnect: false))
    }
}
