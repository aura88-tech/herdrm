import XCTest
import HerdrKit
@testable import herdrm

/// Pinned agents can be dragged into any order, across spaces and devices. The order
/// is kept on this Mac; the herdr tab order is not touched.
@MainActor
final class AgentPinOrderTests: XCTestCase {
    private func titles(_ model: AppModel) -> [String] {
        model.agentSectionRows.compactMap { $0.agent?.title }
    }

    private func entry(_ title: String, in model: AppModel) throws -> AppModel.AgentEntry {
        let device = try XCTUnwrap(model.devices.first)
        let agent = try XCTUnwrap(model.session(device.id).agents.first { $0.title(tabLabel: nil) == title }, title)
        return model.agentEntry(device: device, agent: agent)
    }

    private func pin(_ names: [String], _ model: AppModel) throws {
        for name in names { model.togglePin(try entry(name, in: model)) }
    }

    private func defaults() throws -> UserDefaults {
        let suite = "AgentPinOrderTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return defaults
    }

    // MARK: - New pins go to the top of the pinned ones

    func testTheLatestPinIsOnTop() throws {
        let sidebar = try SidebarHarness(spaces: 1, agents: 5, pinnedHeaders: false)
        try pin(["Agent 4", "Agent 2", "Agent 5"], sidebar.model)

        XCTAssertEqual(titles(sidebar.model), ["Agent 5", "Agent 2", "Agent 4", "Agent 1", "Agent 3"])
    }

    func testUnpinningAndPinningAgainPutsItOnTop() throws {
        let sidebar = try SidebarHarness(spaces: 1, agents: 4, pinnedHeaders: false)
        try pin(["Agent 3", "Agent 1", "Agent 2"], sidebar.model)
        XCTAssertEqual(titles(sidebar.model), ["Agent 2", "Agent 1", "Agent 3", "Agent 4"])

        try pin(["Agent 3"], sidebar.model)   // unpin
        XCTAssertEqual(titles(sidebar.model), ["Agent 2", "Agent 1", "Agent 3", "Agent 4"])
        try pin(["Agent 3"], sidebar.model)   // pin again
        XCTAssertEqual(titles(sidebar.model), ["Agent 3", "Agent 2", "Agent 1", "Agent 4"])
        try pin(["Agent 4"], sidebar.model)
        XCTAssertEqual(titles(sidebar.model), ["Agent 4", "Agent 3", "Agent 2", "Agent 1"])
    }

    // MARK: - Reordering

    func testDroppingAPinnedAgentBeforeAnotherReordersThem() throws {
        let sidebar = try SidebarHarness(spaces: 1, agents: 5, pinnedHeaders: false)
        let model = sidebar.model
        try pin(["Agent 3", "Agent 2", "Agent 1"], model)

        model.moveAgent(try entry("Agent 3", in: model), onto: try entry("Agent 1", in: model), placeAfter: false)

        XCTAssertEqual(titles(model), ["Agent 3", "Agent 1", "Agent 2", "Agent 4", "Agent 5"])
    }

    func testDroppingAfterAnotherPinnedAgentPutsItBehindThat() throws {
        let sidebar = try SidebarHarness(spaces: 1, agents: 4, pinnedHeaders: false)
        let model = sidebar.model
        try pin(["Agent 3", "Agent 2", "Agent 1"], model)

        model.moveAgent(try entry("Agent 1", in: model), onto: try entry("Agent 2", in: model), placeAfter: true)

        XCTAssertEqual(titles(model), ["Agent 2", "Agent 1", "Agent 3", "Agent 4"])
    }

    func testReorderingWorksAcrossSpaces() throws {
        let sidebar = try SidebarHarness(spaces: 2, agents: 3, pinnedHeaders: false, configureModel: { model in
            let device = try XCTUnwrap(model.devices.first)
            var state = model.session(device.id)
            // Agent 3 lives in the second space.
            state.agents[2] = try JSONDecoder().decode(AgentInfo.self, from: JSONSerialization.data(withJSONObject: [
                "agent": "claude", "name": "Agent 3", "workspace_id": "ws-1", "tab_id": "tab-2", "pane_id": "pane-2",
            ]))
            model.sessions[device.id] = state
        })
        let model = sidebar.model
        try pin(["Agent 3", "Agent 1"], model)
        XCTAssertEqual(titles(model).prefix(2), ["Agent 1", "Agent 3"])

        model.moveAgent(try entry("Agent 3", in: model), onto: try entry("Agent 1", in: model), placeAfter: false)

        XCTAssertEqual(titles(model).prefix(2), ["Agent 3", "Agent 1"])
    }

    func testTheOrderSurvivesARelaunch() throws {
        let defaults = try defaults()
        let first = try SidebarHarness(spaces: 1, agents: 4, pinnedHeaders: false, attentionDefaults: defaults)
        try pin(["Agent 3", "Agent 2", "Agent 1"], first.model)
        first.model.moveAgent(try entry("Agent 3", in: first.model), onto: try entry("Agent 1", in: first.model), placeAfter: false)

        let second = try SidebarHarness(spaces: 1, agents: 4, pinnedHeaders: false, attentionDefaults: defaults)

        XCTAssertEqual(titles(second.model), ["Agent 3", "Agent 1", "Agent 2", "Agent 4"])
    }

    func testPinsSavedBeforeOrderExistedKeepTheirOrderAndNewPinsGoOnTop() throws {
        let defaults = try defaults()
        // The old format: a bare list of ids, no order.
        let probe = try SidebarHarness(spaces: 1, agents: 4, pinnedHeaders: false, attentionDefaults: defaults)
        let ids = try ["Agent 2", "Agent 3"].map { try entry($0, in: probe.model).id }
        let legacy = try self.defaults()
        legacy.set(ids, forKey: AppModel.pinnedAgentsKey)

        let sidebar = try SidebarHarness(spaces: 1, agents: 4, pinnedHeaders: false, attentionDefaults: legacy)
        XCTAssertEqual(titles(sidebar.model), ["Agent 2", "Agent 3", "Agent 1", "Agent 4"])

        try pin(["Agent 4"], sidebar.model)
        XCTAssertEqual(titles(sidebar.model), ["Agent 4", "Agent 2", "Agent 3", "Agent 1"])
    }

    // MARK: - What a drop may not do

    func testPinnedAndUnpinnedAgentsDoNotTakeEachOthersPlace() throws {
        let sidebar = try SidebarHarness(spaces: 1, agents: 4, pinnedHeaders: false)
        let model = sidebar.model
        try pin(["Agent 3"], model)
        let before = titles(model)
        let pinned = try entry("Agent 3", in: model)
        let plain = try entry("Agent 2", in: model)

        XCTAssertFalse(model.canDropAgent(plain, onto: pinned))
        XCTAssertFalse(model.canDropAgent(pinned, onto: plain))
        model.moveAgent(plain, onto: pinned, placeAfter: false)
        model.moveAgent(pinned, onto: plain, placeAfter: true)

        XCTAssertEqual(titles(model), before)
        XCTAssertNil(model.actionError)
        XCTAssertTrue(model.isPinned(pinned))
        XCTAssertFalse(model.isPinned(plain))
    }

    func testPinnedAgentsCanBeDroppedOnEachOtherAndPlainOnesOnEachOther() throws {
        let sidebar = try SidebarHarness(spaces: 1, agents: 4, pinnedHeaders: false)
        let model = sidebar.model
        try pin(["Agent 1", "Agent 2"], model)

        XCTAssertTrue(model.canDropAgent(try entry("Agent 1", in: model), onto: try entry("Agent 2", in: model)))
        XCTAssertTrue(model.canDropAgent(try entry("Agent 3", in: model), onto: try entry("Agent 4", in: model)))
    }
}
