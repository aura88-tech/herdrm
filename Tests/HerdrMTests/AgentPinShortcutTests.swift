import XCTest
import HerdrKit
@testable import herdrm

/// ⌘P pins the agent that is on screen, ⌘U unpins it. Both do nothing where no agent is shown.
@MainActor
final class AgentPinShortcutTests: XCTestCase {
    private func titles(_ model: AppModel) -> [String] {
        model.agentSectionRows.compactMap { $0.agent?.title }
    }

    private func select(_ pane: String, in model: AppModel) throws {
        let device = try XCTUnwrap(model.devices.first)
        model.selectedPane = PaneRef(deviceID: device.id, paneID: pane)
    }

    func testPinPinsTheSelectedAgentAndPutsItOnTop() throws {
        let sidebar = try SidebarHarness(spaces: 1, agents: 3, pinnedHeaders: false)
        let model = sidebar.model
        try select("pane-2", in: model)

        model.pinSelectedAgent()

        XCTAssertEqual(titles(model), ["Agent 3", "Agent 1", "Agent 2"])
        XCTAssertEqual(model.pinReveal?.ref.paneID, "pane-2", "the list scrolls to it, as for the menu's Pin Agent")
    }

    func testPinningAnAlreadyPinnedAgentChangesNothing() throws {
        let sidebar = try SidebarHarness(spaces: 1, agents: 3, pinnedHeaders: false)
        let model = sidebar.model
        try select("pane-1", in: model)
        model.pinSelectedAgent()
        try select("pane-2", in: model)
        model.pinSelectedAgent()
        let order = titles(model)
        let reveal = model.pinReveal

        try select("pane-1", in: model)
        model.pinSelectedAgent()

        XCTAssertEqual(titles(model), order, "it does not jump to the top again")
        XCTAssertEqual(model.pinReveal, reveal)
    }

    func testUnpinUnpinsTheSelectedAgent() throws {
        let sidebar = try SidebarHarness(spaces: 1, agents: 3, pinnedHeaders: false)
        let model = sidebar.model
        try select("pane-2", in: model)
        model.pinSelectedAgent()
        XCTAssertEqual(titles(model), ["Agent 3", "Agent 1", "Agent 2"])

        model.unpinSelectedAgent()

        XCTAssertEqual(titles(model), ["Agent 1", "Agent 2", "Agent 3"])
    }

    func testUnpinningAnAgentThatIsNotPinnedChangesNothing() throws {
        let sidebar = try SidebarHarness(spaces: 1, agents: 3, pinnedHeaders: false)
        let model = sidebar.model
        try select("pane-1", in: model)
        model.pinSelectedAgent()
        try select("pane-2", in: model)
        let order = titles(model)

        model.unpinSelectedAgent()

        XCTAssertEqual(titles(model), order)
        XCTAssertEqual(titles(model).first, "Agent 2", "the pinned one stays pinned")
    }

    func testNothingHappensWithNothingSelected() throws {
        let sidebar = try SidebarHarness(spaces: 1, agents: 3, pinnedHeaders: false)
        let model = sidebar.model
        model.selectedPane = nil

        model.pinSelectedAgent()
        model.unpinSelectedAgent()

        XCTAssertNil(model.selectedPinnableAgent)
        XCTAssertTrue(model.pinnedAgents.isEmpty)
    }

    func testAPlainTerminalIsNotAnAgent() throws {
        let sidebar = try SidebarHarness(spaces: 1, agents: 2, terminals: 1, pinnedHeaders: false)
        let model = sidebar.model
        try select("term-pane-0", in: model)

        model.pinSelectedAgent()

        XCTAssertNil(model.selectedPinnableAgent)
        XCTAssertTrue(model.pinnedAgents.isEmpty)
    }

    func testNothingIsPinnedWhileAnotherViewCoversTheAgent() throws {
        let sidebar = try SidebarHarness(spaces: 1, agents: 2, pinnedHeaders: false)
        let model = sidebar.model
        try select("pane-0", in: model)
        XCTAssertNotNil(model.selectedPinnableAgent)

        model.isFileManagerActive = true
        model.pinSelectedAgent()

        XCTAssertNil(model.selectedPinnableAgent, "the agent is selected but Files is on screen")
        XCTAssertTrue(model.pinnedAgents.isEmpty)
    }

    func testTheShortcutsDoNotCollideWithOtherAppShortcuts() throws {
        // ⌘P and ⌘U are new: the other fixed shortcuts the app defines must not use them.
        let source = try String(contentsOfFile: URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/HerdrM/HerdrMApp.swift").path, encoding: .utf8)
        let pairs = source.components(separatedBy: "\n").filter { $0.contains(".keyboardShortcut(\"p\", modifiers: .command)") }
        XCTAssertEqual(pairs.count, 1, "⌘P is used once")
        let unpins = source.components(separatedBy: "\n").filter { $0.contains(".keyboardShortcut(\"u\", modifiers: .command)") }
        XCTAssertEqual(unpins.count, 1, "⌘U is used once")
    }
}
