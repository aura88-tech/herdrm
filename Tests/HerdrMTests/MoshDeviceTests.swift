import XCTest
import HerdrKit
@testable import herdrm

/// Add Device / Edit Device: the "Use mosh" switch is kept per device and survives relaunch.
@MainActor
final class MoshDeviceTests: XCTestCase {
    private func makeModel() throws -> (model: AppModel, directory: URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MoshDeviceTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let suite = "MoshDeviceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let model = AppModel(
            recentPanesDefaults: defaults, attentionDefaults: defaults, sidebarDefaults: defaults,
            deviceStore: DeviceStore(directory: directory)
        )
        return (model, directory)
    }

    func testAddingADeviceWithMosh() throws {
        let (model, directory) = try makeModel()
        model.addDevice(name: "test1", sshTarget: "test1@test.invalid", usesMosh: true)
        let id = try XCTUnwrap(model.devices.first { $0.name == "test1" }?.id)
        defer { if let device = model.device(id) { model.removeDevice(device) } }

        XCTAssertEqual(model.device(id)?.usesMosh, true)
        let saved = DeviceStore(directory: directory).load().first { $0.id == id }
        XCTAssertEqual(saved?.usesMosh, true, "mosh survives relaunch")
    }

    func testAddingADeviceDefaultsToSSH() throws {
        let (model, _) = try makeModel()
        model.addDevice(name: "test1", sshTarget: "test1@test.invalid")
        let id = try XCTUnwrap(model.devices.first { $0.name == "test1" }?.id)
        defer { if let device = model.device(id) { model.removeDevice(device) } }

        XCTAssertEqual(model.device(id)?.usesMosh, false)
    }

    func testEditingTurnsMoshOnAndOffAndPersistsIt() throws {
        let (model, directory) = try makeModel()
        let remote = Device(name: "test1", kind: .ssh(target: "test1@test.invalid"))
        model.devices = [.local, remote]
        defer { model.removeDevice(remote) }

        model.updateDevice(remote.id, name: "test1", sshTarget: "test1@test.invalid", usesMosh: true)
        XCTAssertEqual(model.device(remote.id)?.usesMosh, true)
        XCTAssertEqual(DeviceStore(directory: directory).load().first { $0.id == remote.id }?.usesMosh, true)

        model.updateDevice(remote.id, name: "test1", sshTarget: "test1@test.invalid", usesMosh: false)
        XCTAssertEqual(model.device(remote.id)?.usesMosh, false)
        XCTAssertEqual(DeviceStore(directory: directory).load().first { $0.id == remote.id }?.usesMosh, false)
    }

    func testARenameKeepsMosh() throws {
        let (model, _) = try makeModel()
        let remote = Device(name: "test1", kind: .ssh(target: "test1@test.invalid"), usesMosh: true)
        model.devices = [.local, remote]
        defer { model.removeDevice(remote) }

        model.updateDevice(remote.id, name: "renamed", sshTarget: "test1@test.invalid")
        XCTAssertEqual(model.device(remote.id)?.usesMosh, true, "an edit that doesn't mention mosh leaves it alone")
    }
}
