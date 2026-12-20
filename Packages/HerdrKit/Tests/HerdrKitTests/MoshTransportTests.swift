#if os(macOS)
import XCTest
@testable import HerdrKit

/// A device can run its terminals over mosh: the pane survives network changes
/// and sleep. The sidebar's RPC and stats stay on SSH.
final class MoshTransportTests: XCTestCase {
    private let mosh = "/opt/homebrew/bin/mosh"

    private func service(
        _ target: String = "u@h",
        mosh usesMosh: Bool = true,
        osID: String? = nil,
        moshPath: String? = "/opt/homebrew/bin/mosh"
    ) -> HerdrService {
        HerdrService(
            device: Device(name: "R", kind: .ssh(target: target), osID: osID, usesMosh: usesMosh),
            localServer: nil,
            moshPath: { moshPath }
        )
    }

    // MARK: - Device

    func testMoshIsOffByDefault() {
        XCTAssertFalse(Device(name: "R", kind: .ssh(target: "u@h")).usesMosh)
    }

    func testDevicesSavedBeforeMoshStillDecodeWithItOff() throws {
        let legacy = #"[{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","name":"studio","kind":{"ssh":{"target":"u@h"}}}]"#
        let devices = try JSONDecoder().decode([Device].self, from: Data(legacy.utf8))
        XCTAssertEqual(devices.first?.usesMosh, false)
    }

    func testMoshSurvivesSavingAndLoading() throws {
        let device = Device(name: "R", kind: .ssh(target: "u@h"), usesMosh: true)
        let loaded = try JSONDecoder().decode(Device.self, from: JSONEncoder().encode(device))
        XCTAssertTrue(loaded.usesMosh)
    }

    func testADeviceWithMoshOffEncodesAsBefore() throws {
        let data = try JSONEncoder().encode(Device(name: "R", kind: .ssh(target: "u@h")))
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("mosh"))
    }

    func testSubtitleSaysMosh() {
        XCTAssertEqual(Device(name: "R", kind: .ssh(target: "u@h"), usesMosh: true).subtitle, "u@h · mosh")
        XCTAssertEqual(Device(name: "R", kind: .ssh(target: "u@h")).subtitle, "u@h · SSH")
    }

    // MARK: - Targets

    func testTargetsSplitIntoHostAndPort() {
        let cases: [(String, String, Int?)] = [
            ("u@h", "u@h", nil),
            ("alias", "alias", nil),
            ("u@h:2222", "u@h", 2222),
            ("ssh://u@h", "u@h", nil),
            ("ssh://u@h:2222", "u@h", 2222),
            ("u@[::1]:2222", "u@::1", 2222),
            ("vincent@fe80::1", "vincent@fe80::1", nil),
            ("host:99999", "host:99999", nil),
        ]
        for (target, host, port) in cases {
            let destination = Mosh.destination(for: target)
            XCTAssertEqual(destination.host, host, target)
            XCTAssertEqual(destination.port, port, target)
        }
    }

    // MARK: - Finding mosh

    func testMoshIsFoundOnThePathInOrder() {
        let found = Mosh.locate(inPATH: "/a:/opt/homebrew/bin:/usr/local/bin") {
            $0 == "/opt/homebrew/bin/mosh" || $0 == "/usr/local/bin/mosh"
        }
        XCTAssertEqual(found, "/opt/homebrew/bin/mosh")
    }

    func testNoMoshMeansNil() {
        XCTAssertNil(Mosh.locate(inPATH: "/a:/b") { _ in false })
        XCTAssertNil(Mosh.locate(inPATH: nil) { _ in false })
    }

    // MARK: - Terminal commands

    func testAttachRunsMoshWithTheSameScriptAsSSH() throws {
        let command = service().attachCommand(paneID: "w1:p1", serverVersion: "0.9.5")

        XCTAssertEqual(command.executable, mosh)
        XCTAssertFalse(command.args.contains("-tt"))
        let ssh = try XCTUnwrap(command.args.first { $0.hasPrefix("--ssh=") })
        XCTAssertTrue(ssh.hasPrefix("--ssh=/usr/bin/ssh "), ssh)
        XCTAssertTrue(ssh.contains("-o BatchMode=yes"), ssh)
        XCTAssertTrue(ssh.contains("StrictHostKeyChecking=accept-new"), ssh)
        XCTAssertFalse(ssh.contains("-p "), "no port was given: \(ssh)")

        let server = try XCTUnwrap(command.args.first { $0.hasPrefix("--server=") })
        XCTAssertTrue(server.hasSuffix("mosh-server"), server)
        XCTAssertTrue(server.contains("/opt/homebrew/bin"), "sshd's PATH lacks Homebrew: \(server)")

        // A server whose client is gone ends on its own instead of piling up on the host.
        XCTAssertTrue(server.contains("MOSH_SERVER_NETWORK_TMOUT=86400"), server)

        // The destination, then the remote command, exactly as the SSH path runs it.
        let dash = try XCTUnwrap(command.args.firstIndex(of: "--"))
        XCTAssertEqual(command.args[dash - 1], "u@h")
        XCTAssertEqual(Array(command.args[(dash + 1)...].prefix(2)), ["/bin/sh", "-c"])
        let script = try XCTUnwrap(command.args.last)
        XCTAssertTrue(script.contains("exec \"$hb\" agent attach 'w1:p1' --takeover"), script)
        XCTAssertTrue(script.contains("export HERDR_ATTACH_GRAPHICS=1;"), script)
    }

    func testTheServerGivesUpAfterADayWithoutContact() throws {
        let command = service().terminalCommand()
        let server = try XCTUnwrap(command.args.first { $0.hasPrefix("--server=") })

        // The variable is set for mosh-server itself, and `mosh-server` is still the command.
        XCTAssertTrue(server.hasPrefix("--server=env "), server)
        XCTAssertTrue(server.hasSuffix(" mosh-server"), server)
        XCTAssertEqual(server.components(separatedBy: "MOSH_SERVER_NETWORK_TMOUT=").count, 2)
        XCTAssertEqual(Mosh.serverNetworkTimeout, 24 * 60 * 60)
    }

    func testAttachToATerminalUsesTerminalAttach() throws {
        let command = service().attachCommand(target: .terminal(terminalID: "term_abc"), serverVersion: "0.9.5")
        XCTAssertTrue(try XCTUnwrap(command.args.last).contains("terminal attach 'term_abc' --takeover"))
    }

    func testAPortGoesToSSHAndTheDestinationLosesIt() throws {
        let command = service("u@h:2222").attachCommand(paneID: "w1:p1", serverVersion: nil)

        let ssh = try XCTUnwrap(command.args.first { $0.hasPrefix("--ssh=") })
        XCTAssertTrue(ssh.hasSuffix("-p 2222") || ssh.contains("-p 2222 "), ssh)
        let dash = try XCTUnwrap(command.args.firstIndex(of: "--"))
        XCTAssertEqual(command.args[dash - 1], "u@h")
    }

    func testStandaloneShellRunsMoshWithoutACommand() throws {
        let command = service().terminalCommand()

        XCTAssertEqual(command.executable, mosh)
        XCTAssertTrue(command.args.contains { $0.hasPrefix("--ssh=") })
        XCTAssertEqual(command.args.last, "u@h", "a login shell: nothing after the destination")
        XCTAssertFalse(command.args.contains("--"))
    }

    func testMoshKeepsTheCredentialEnvironmentAndAUTF8Locale() {
        let command = service().attachCommand(paneID: "w1:p1", serverVersion: nil)

        XCTAssertNil(command.environment["TERM"], "the terminal owns TERM")
        XCTAssertTrue(command.environment["PATH"]?.contains("/opt/homebrew/bin") == true)
        let locale = command.environment["LC_ALL"] ?? command.environment["LC_CTYPE"] ?? command.environment["LANG"]
        XCTAssertTrue(locale?.uppercased().contains("UTF-8") == true, "\(String(describing: locale))")
    }

    func testWithoutMoshInstalledTheTerminalSaysHowToGetIt() {
        let command = service(moshPath: nil).attachCommand(paneID: "w1:p1", serverVersion: nil)

        XCTAssertEqual(command.executable, "/bin/sh")
        let script = command.args.joined(separator: " ")
        XCTAssertTrue(script.contains("brew install mosh"), script)
        XCTAssertTrue(script.contains("exit 1"), script)
        XCTAssertNil(command.authorizationID)
    }

    func testWithMoshOffNothingChanges() {
        let command = service(mosh: false).attachCommand(paneID: "w1:p1", serverVersion: "0.9.5")
        XCTAssertEqual(command.executable, "/usr/bin/ssh")
        XCTAssertTrue(command.args.contains("-tt"))
    }

    func testAWindowsHostKeepsItsBridgeAttach() {
        let command = service(osID: "windows").attachCommand(paneID: "w1:p1", serverVersion: "0.9.5")
        XCTAssertEqual(command.executable, "/bin/sh")
        XCTAssertNotNil(command.environment["HERDR_SOCKET_PATH"])
    }
}
#endif
