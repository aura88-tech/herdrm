import XCTest
@testable import HerdrKit

/// Dragging pinned agents reorders a list of ids kept on this Mac. A group is the
/// pinned ids of one tab (an agent and what is split off it), which move together.
final class PinnedOrderTests: XCTestCase {
    private func moved(_ group: [String], onto target: [String], after: Bool, in order: [String]) -> [String]? {
        PinnedOrder.moving(group, onto: target, placeAfter: after, in: order)
    }

    func testDroppingBeforeATargetPutsTheGroupInFrontOfIt() {
        XCTAssertEqual(moved(["c"], onto: ["a"], after: false, in: ["a", "b", "c"]), ["c", "a", "b"])
    }

    func testDroppingAfterATargetPutsTheGroupBehindIt() {
        XCTAssertEqual(moved(["a"], onto: ["b"], after: true, in: ["a", "b", "c"]), ["b", "a", "c"])
        XCTAssertEqual(moved(["a"], onto: ["c"], after: true, in: ["a", "b", "c"]), ["b", "c", "a"])
    }

    func testAGroupMovesAsOneBlock() {
        XCTAssertEqual(moved(["b", "c"], onto: ["a"], after: false, in: ["a", "b", "c", "d"]), ["b", "c", "a", "d"])
        XCTAssertEqual(moved(["a"], onto: ["c", "d"], after: true, in: ["a", "b", "c", "d"]), ["b", "c", "d", "a"])
        XCTAssertEqual(moved(["a"], onto: ["c", "d"], after: false, in: ["a", "b", "c", "d"]), ["b", "a", "c", "d"])
    }

    func testDroppingInPlaceChangesNothing() {
        XCTAssertEqual(moved(["b"], onto: ["c"], after: false, in: ["a", "b", "c"]), ["a", "b", "c"])
        XCTAssertEqual(moved(["b"], onto: ["a"], after: true, in: ["a", "b", "c"]), ["a", "b", "c"])
    }

    func testIdsOutsideTheMovedPartKeepTheirPlaces() {
        // "x" is a pin whose agent is not on screen; it stays where it was relative to the others.
        XCTAssertEqual(moved(["c"], onto: ["a"], after: false, in: ["x", "a", "b", "c"]), ["x", "c", "a", "b"])
    }

    func testNothingHappensForUnknownOrOverlappingIds() {
        XCTAssertNil(moved([], onto: ["a"], after: false, in: ["a", "b"]))
        XCTAssertNil(moved(["a"], onto: [], after: false, in: ["a", "b"]))
        XCTAssertNil(moved(["z"], onto: ["a"], after: false, in: ["a", "b"]))
        XCTAssertNil(moved(["a"], onto: ["z"], after: false, in: ["a", "b"]))
        XCTAssertNil(moved(["a"], onto: ["a"], after: false, in: ["a", "b"]))
        XCTAssertNil(moved(["a", "b"], onto: ["b", "c"], after: false, in: ["a", "b", "c"]))
    }

    func testRankingPutsListedIdsFirstInListOrderAndUnlistedAfter() {
        let order = ["c", "a"]
        XCTAssertEqual(PinnedOrder.rank(of: "c", in: order), 0)
        XCTAssertEqual(PinnedOrder.rank(of: "a", in: order), 1)
        XCTAssertEqual(PinnedOrder.rank(of: "unlisted", in: order), Int.max)
    }
}
