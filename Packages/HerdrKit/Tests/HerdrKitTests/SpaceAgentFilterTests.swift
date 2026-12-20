import XCTest
@testable import HerdrKit

/// The phone's quick filter: what is typed narrows the spaces to those with a
/// matching agent (or a matching name); when one space is left the agents show.
final class SpaceAgentFilterTests: XCTestCase {
    private func space(_ id: String, _ label: String) -> WorkspaceInfo {
        let json = #"{"workspace_id":"\#(id)","number":1,"label":"\#(label)"}"#
        return try! JSONDecoder().decode(WorkspaceInfo.self, from: Data(json.utf8))
    }

    private func agent(_ pane: String, in workspace: String, name: String) -> AgentInfo {
        let json = """
        {"agent":"claude","name":"\(name)","agent_status":"idle","workspace_id":"\(workspace)",
         "tab_id":"\(workspace):t\(pane)","pane_id":"\(pane)"}
        """
        return try! JSONDecoder().decode(AgentInfo.self, from: Data(json.utf8))
    }

    private lazy var spaces = [space("w1", "lab"), space("w2", "sqortex"), space("w3", "personal")]
    private lazy var agents = [
        agent("w1:p1", in: "w1", name: "fabric-ai"),
        agent("w1:p2", in: "w1", name: "knowledge-discovery"),
        agent("w2:p1", in: "w2", name: "pbit-sim"),
        agent("w3:p1", in: "w3", name: "fabric-notes"),
    ]

    private func filter(_ query: String) -> SpaceAgentFilter.Result {
        SpaceAgentFilter.apply(
            query: query, spaces: spaces, agents: agents,
            title: { $0.name ?? $0.paneID }
        )
    }

    func testAnEmptyQueryChangesNothing() {
        for query in ["", "   ", "\n"] {
            let result = filter(query)
            XCTAssertFalse(result.isFiltering)
            XCTAssertEqual(result.spaces.map(\.workspaceID), ["w1", "w2", "w3"])
            XCTAssertNil(result.onlySpace)
        }
    }

    func testSpacesKeepOnlyThoseWithAMatchingAgent() {
        let result = filter("fabric")
        XCTAssertTrue(result.isFiltering)
        XCTAssertEqual(result.spaces.map(\.workspaceID), ["w1", "w3"])
        XCTAssertEqual(result.agents.map(\.paneID), ["w1:p1", "w3:p1"])
        XCTAssertNil(result.onlySpace)
    }

    func testOneSpaceLeftShowsItsMatchingAgents() {
        let result = filter("pbit")
        XCTAssertEqual(result.onlySpace?.workspaceID, "w2")
        XCTAssertEqual(result.agents.map(\.paneID), ["w2:p1"])
    }

    func testASpaceNameKeepsTheSpaceAndAllItsAgents() {
        let result = filter("lab")
        XCTAssertEqual(result.spaces.map(\.workspaceID), ["w1"])
        XCTAssertEqual(result.onlySpace?.workspaceID, "w1")
        XCTAssertEqual(result.agents.map(\.paneID), ["w1:p1", "w1:p2"])
    }

    func testASpaceNameAndAnAgentNameInOtherSpacesBothCount() {
        // "ab" is in the space "lab" and in "fabric-notes" of "personal".
        let result = filter("ab")
        XCTAssertEqual(result.spaces.map(\.workspaceID), ["w1", "w3"])
        // All of lab's agents (the space matched), only the match in personal.
        XCTAssertEqual(result.agents.map(\.paneID), ["w1:p1", "w1:p2", "w3:p1"])
    }

    func testNothingMatching() {
        let result = filter("zzz")
        XCTAssertTrue(result.isFiltering)
        XCTAssertTrue(result.spaces.isEmpty)
        XCTAssertTrue(result.agents.isEmpty)
        XCTAssertNil(result.onlySpace)
    }

    func testMatchingIgnoresCaseAndSeparators() {
        XCTAssertEqual(filter("KNOWLEDGE discovery").onlySpace?.workspaceID, "w1")
        XCTAssertEqual(filter("pbit_sim").onlySpace?.workspaceID, "w2")
    }

    func testTheTitleIsWhatIsMatched() {
        // The list shows the title, so that is what a user types.
        let result = SpaceAgentFilter.apply(
            query: "renamed", spaces: spaces, agents: agents,
            title: { $0.paneID == "w2:p1" ? "renamed tab" : "x" }
        )
        XCTAssertEqual(result.onlySpace?.workspaceID, "w2")
    }

    func testAnAgentInAnUnknownSpaceIsIgnored() {
        let stray = agent("w9:p1", in: "w9", name: "fabric-stray")
        let result = SpaceAgentFilter.apply(
            query: "stray", spaces: spaces, agents: agents + [stray],
            title: { $0.name ?? $0.paneID }
        )
        XCTAssertTrue(result.spaces.isEmpty)
    }
}
