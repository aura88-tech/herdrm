import XCTest
import HerdrKit
@testable import herdrm

/// Right-clicking an agent pins it: pinned agents list first in the Agents
/// section, marked with a pin, and ⌘K lists agents by how recently they were
/// active.
@MainActor
final class AgentPinningUIUXTests: XCTestCase {
    private let pin = String(localized: "Pin Agent")
    private let unpin = String(localized: "Unpin Agent")

    private func agentTitles(_ model: AppModel) -> [String] {
        model.agentSectionRows.compactMap { $0.agent?.title }
    }

    // MARK: - Menu

    func testAgentMenuOffersPinAtTheTop() throws {
        let sidebar = try SidebarHarness(spaces: 1, agents: 3, pinnedHeaders: false)
        let items = try sidebar.agentMenu("Agent 2")

        XCTAssertEqual(items.first, pin, "\(items)")
        XCTAssertFalse(items.contains(unpin), "\(items)")
    }

    func testPinnedAgentMenuOffersUnpinInstead() throws {
        let sidebar = try SidebarHarness(spaces: 1, agents: 3, pinnedHeaders: false)
        try sidebar.chooseFromAgentMenu("Agent 2", pin)

        let items = try sidebar.agentMenu("Agent 2")

        XCTAssertEqual(items.first, unpin, "\(items)")
        XCTAssertFalse(items.contains(pin), "\(items)")
    }

    // MARK: - Order and mark

    func testPinnedAgentMovesToTheTopAndTheRestKeepTheirOrder() throws {
        let sidebar = try SidebarHarness(spaces: 1, agents: 4, pinnedHeaders: false)
        XCTAssertEqual(agentTitles(sidebar.model), ["Agent 1", "Agent 2", "Agent 3", "Agent 4"])

        try sidebar.chooseFromAgentMenu("Agent 3", pin)

        XCTAssertEqual(agentTitles(sidebar.model), ["Agent 3", "Agent 1", "Agent 2", "Agent 4"])
    }

    /// A new pin goes below the ones already pinned (see AgentPinOrderTests for dragging them).
    func testSeveralPinnedAgentsStayInTheOrderTheyWerePinnedAboveTheRest() throws {
        let sidebar = try SidebarHarness(spaces: 1, agents: 4, pinnedHeaders: false)
        try sidebar.chooseFromAgentMenu("Agent 4", pin)
        try sidebar.chooseFromAgentMenu("Agent 2", pin)

        XCTAssertEqual(agentTitles(sidebar.model), ["Agent 4", "Agent 2", "Agent 1", "Agent 3"])
    }

    func testUnpinningPutsTheAgentBackInPlace() throws {
        let sidebar = try SidebarHarness(spaces: 1, agents: 3, pinnedHeaders: false)
        try sidebar.chooseFromAgentMenu("Agent 3", pin)
        try sidebar.chooseFromAgentMenu("Agent 3", unpin)

        XCTAssertEqual(agentTitles(sidebar.model), ["Agent 1", "Agent 2", "Agent 3"])
    }

    func testPinnedRowSaysPinnedToVoiceOverAndOthersDoNot() throws {
        let sidebar = try SidebarHarness(spaces: 1, agents: 3, pinnedHeaders: false)
        try sidebar.chooseFromAgentMenu("Agent 2", pin)

        XCTAssertTrue(try sidebar.paneRowLabel("Agent 2").contains(String(localized: "Pinned")))
        XCTAssertFalse(try sidebar.paneRowLabel("Agent 1").contains(String(localized: "Pinned")))
    }

    func testPinsHoldAcrossSpacesAndAreGlobal() throws {
        let sidebar = try SidebarHarness(spaces: 2, agents: 3, pinnedHeaders: false)
        try sidebar.chooseFromAgentMenu("Agent 3", pin)

        // Narrowing to the agent's space keeps it first there; another space
        // hides it without losing the pin.
        sidebar.model.selectSpace(sidebar.model.visibleSpaces[0].ref)
        XCTAssertEqual(agentTitles(sidebar.model).first, "Agent 3")
        sidebar.model.selectSpace(sidebar.model.visibleSpaces[1].ref)
        XCTAssertTrue(agentTitles(sidebar.model).isEmpty)
        sidebar.model.selectSpace(nil)
        XCTAssertEqual(agentTitles(sidebar.model).first, "Agent 3")
    }

    // MARK: - Persistence

    func testPinsSurviveRelaunch() throws {
        let suite = "AgentPinningUIUXTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let first = try SidebarHarness(spaces: 1, agents: 3, pinnedHeaders: false, attentionDefaults: defaults)
        try first.chooseFromAgentMenu("Agent 3", pin)

        let second = try SidebarHarness(spaces: 1, agents: 3, pinnedHeaders: false, attentionDefaults: defaults)
        XCTAssertEqual(agentTitles(second.model), ["Agent 3", "Agent 1", "Agent 2"])
    }

    // MARK: - ⌘K recency

    func testSearchListsTheMostRecentlyActiveAgentFirst() throws {
        let sidebar = try SidebarHarness(spaces: 1, agents: 3, pinnedHeaders: false)
        let model = sidebar.model
        let entries = model.devices.flatMap { device in
            model.session(device.id).agents.map { model.agentEntry(device: device, agent: $0) }
        }
        XCTAssertEqual(model.agentsByRecency(entries).map(\.title), ["Agent 1", "Agent 2", "Agent 3"])

        model.recordActivity(on: entries[2], at: Date(timeIntervalSince1970: 100))
        XCTAssertEqual(model.agentsByRecency(entries).map(\.title), ["Agent 3", "Agent 1", "Agent 2"])

        model.recordActivity(on: entries[1], at: Date(timeIntervalSince1970: 200))
        XCTAssertEqual(model.agentsByRecency(entries).map(\.title), ["Agent 2", "Agent 3", "Agent 1"])
    }

    func testSearchOrderIgnoresUrgencyNow() throws {
        let sidebar = try SidebarHarness(spaces: 1, agents: 2, pinnedHeaders: false)
        let model = sidebar.model
        let device = try XCTUnwrap(model.devices.first)
        let agents = model.session(device.id).agents
        let entries = agents.map { model.agentEntry(device: device, agent: $0) }

        model.recordActivity(on: entries[0], at: Date(timeIntervalSince1970: 300))
        // Agent 2 starts needing input, but Agent 1 was active more recently.
        var state = model.session(device.id)
        state.agents[1] = state.agents[1].updatingStatus(.blocked)
        model.sessions[device.id] = state
        let refreshed = model.session(device.id).agents.map { model.agentEntry(device: device, agent: $0) }

        XCTAssertEqual(model.agentsByRecency(refreshed).map(\.title).first, "Agent 1")
    }

    // MARK: - Scrolling to the pinned agent

    func testPinningAskForTheAgentToBeRevealedAndUnpinningDoesNot() throws {
        let sidebar = try SidebarHarness(spaces: 1, agents: 3, pinnedHeaders: false)
        let model = sidebar.model
        let device = try XCTUnwrap(model.devices.first)
        let entry = try XCTUnwrap(model.session(device.id).agents.last.map { model.agentEntry(device: device, agent: $0) })
        XCTAssertNil(model.pinReveal)

        model.togglePin(entry)
        XCTAssertEqual(model.pinReveal?.ref, entry.ref)
        let first = try XCTUnwrap(model.pinReveal)

        model.togglePin(entry)   // unpin
        XCTAssertEqual(model.pinReveal, first, "unpinning asks for nothing")

        model.togglePin(entry)   // pin again
        XCTAssertGreaterThan(try XCTUnwrap(model.pinReveal).generation, first.generation)
    }

    /// What the menu's Pin / Unpin item calls.
    private func togglePin(_ title: String, in sidebar: SidebarHarness) throws {
        let model = sidebar.model
        let device = try XCTUnwrap(model.devices.first)
        let agent = try XCTUnwrap(model.session(device.id).agents.first { $0.title(tabLabel: nil) == title })
        model.togglePin(model.agentEntry(device: device, agent: agent))
        sidebar.settleSidebar()
    }

    func testPinningAnAgentFromTheBottomScrollsTheListToItsNewPlace() throws {
        let sidebar = try SidebarHarness(spaces: 1, agents: 14, pinnedHeaders: false)
        sidebar.scroll(.bottom)
        let bottom = sidebar.scrollOffset
        XCTAssertGreaterThan(bottom, 100, "the list must be long enough to scroll")

        try togglePin("Agent 13", in: sidebar)

        XCTAssertLessThan(sidebar.scrollOffset, bottom - 50, "the pinned agent moved to the top; the list followed")
    }

    func testUnpinningDoesNotScrollTheList() throws {
        let sidebar = try SidebarHarness(spaces: 1, agents: 14, pinnedHeaders: false)
        sidebar.scroll(.bottom)
        try togglePin("Agent 13", in: sidebar)
        sidebar.scroll(.offset(60))
        let before = sidebar.scrollOffset

        try togglePin("Agent 13", in: sidebar)

        XCTAssertEqual(sidebar.scrollOffset, before, accuracy: 1)
    }
}
