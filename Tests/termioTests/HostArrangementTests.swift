import XCTest
import TermioShared
@testable import termio

/// `HostArrangement.steps`: the fewest host changes that make a host's groups
/// match this app's split groups.
final class HostArrangementTests: XCTestCase {
    private func view(_ loose: String) throws -> Termiod.HostView {
        let json = #"{"revision": 1, "seeded": true, "projects": [], "loose": \#(loose)}"#
        return try JSONDecoder().decode(Termiod.HostView.self, from: Data(json.utf8))
    }

    private func pane(_ id: String, _ session: String) -> String {
        #"{"pane": {"id": "\#(id)", "kind": "terminal", "session": "\#(session)"}}"#
    }

    private func group(_ id: String, _ root: String, focused: String) -> String {
        #"{"id": "\#(id)", "root": \#(root), "focused": "\#(focused)"}"#
    }

    private let rightHalf = WantedTree.split(
        id: "split:1", direction: "right", ratio: 0.5, pinned: false,
        before: .session("a"), after: .session("b"))

    func testTwoLoneSessionsAreGatheredAndShaped() throws {
        let host = try view("[\(group("g1", pane("p1", "a"), focused: "p1")), \(group("g2", pane("p2", "b"), focused: "p2"))]")
        let steps = HostArrangement.steps(wanted: [rightHalf], alone: [], in: host)
        XCTAssertEqual(steps, [
            .move(pane: "p2", anchor: "p1"),
            .arrange(group: "g1",
                     root: .split(id: "split:1", direction: "right", ratio: 0.5, pinned: false,
                                  before: .pane(id: "p1", kind: "terminal", session: "a"), after: .pane(id: "p2", kind: "terminal", session: "b")),
                     focused: "p2", zoomed: nil),
        ])
    }

    func testAGroupThatAlreadyMatchesNeedsNothing() throws {
        let split = #"{"split": {"id": "split:1", "direction": "right", "ratio": 0.5, "before": \#(pane("p1", "a")), "after": \#(pane("p2", "b"))}}"#
        let host = try view("[\(group("g1", split, focused: "p1"))]")
        XCTAssertEqual(HostArrangement.steps(wanted: [rightHalf], alone: [], in: host), [])
    }

    func testADraggedDividerIsArrangedWithoutMoves() throws {
        let split = #"{"split": {"id": "split:1", "direction": "right", "ratio": 0.5, "before": \#(pane("p1", "a")), "after": \#(pane("p2", "b"))}}"#
        let host = try view("[\(group("g1", split, focused: "p1"))]")
        let dragged = WantedTree.split(id: "split:1", direction: "right", ratio: 0.7, pinned: true,
                                       before: .session("a"), after: .session("b"))
        XCTAssertEqual(HostArrangement.steps(wanted: [dragged], alone: [], in: host), [
            .arrange(group: "g1",
                     root: .split(id: "split:1", direction: "right", ratio: 0.7, pinned: true,
                                  before: .pane(id: "p1", kind: "terminal", session: "a"), after: .pane(id: "p2", kind: "terminal", session: "b")),
                     focused: "p1", zoomed: nil),
        ])
    }

    func testAnUngroupedSessionLeavesItsHostGroup() throws {
        let split = #"{"split": {"direction": "right", "ratio": 0.5, "before": \#(pane("p1", "a")), "after": \#(pane("p2", "b"))}}"#
        let host = try view("[\(group("g1", split, focused: "p1"))]")
        XCTAssertEqual(HostArrangement.steps(wanted: [], alone: ["a", "b"], in: host),
                       [.move(pane: "p1", anchor: nil)])
    }

    func testAPaneTheMacDoesNotGroupIsMovedOutOfAWantedGroup() throws {
        let three = #"{"split": {"direction": "right", "ratio": 0.33, "before": \#(pane("p1", "a")), "after": {"split": {"direction": "right", "ratio": 0.5, "before": \#(pane("p2", "b")), "after": \#(pane("p3", "c"))}}}}"#
        let host = try view("[\(group("g1", three, focused: "p3"))]")
        let steps = HostArrangement.steps(wanted: [rightHalf], alone: ["c"], in: host)
        XCTAssertEqual(steps.first, .move(pane: "p3", anchor: nil))
        XCTAssertEqual(steps.count, 2)
        guard case let .arrange(group, _, focused, _) = steps[1] else {
            return XCTFail("the group is shaped after the move")
        }
        XCTAssertEqual(group, "g1")
        XCTAssertEqual(focused, "p1", "the focused pane left, so focus goes to the first")
    }

    func testASessionTheHostDoesNotShowYetIsLeftForTheNextPush() throws {
        let host = try view("[\(group("g1", pane("p1", "a"), focused: "p1"))]")
        XCTAssertEqual(HostArrangement.steps(wanted: [rightHalf], alone: [], in: host), [])
    }

    func testAGroupWithAPaneOfAnUnknownKindIsNotReshapedBlind() throws {
        let split = #"{"split": {"direction": "right", "ratio": 0.5, "before": \#(pane("p1", "a")), "after": {"tile": {}}}}"#
        let host = try view("[\(group("g1", split, focused: "p1")), \(group("g2", pane("p2", "b"), focused: "p2"))]")
        XCTAssertEqual(HostArrangement.steps(wanted: [rightHalf], alone: [], in: host), [])
    }

    func testTheArrangementEncodesAsTheHostReadsIt() throws {
        let root = Termiod.Arrangement.split(id: nil, direction: "down", ratio: 0.25, pinned: true,
                                             before: .pane(id: "p1", kind: "terminal", session: "a"), after: .pane(id: "p2", kind: "terminal", session: "b"))
        let data = try Termiod.groupArrangePayload(
            group: "g1", root: root, focused: "p1", zoomed: nil, revision: 41, seq: 7)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(object["op"] as? String, "group_arrange")
        XCTAssertNil(object["zoomed"])
        XCTAssertEqual(object["revision"] as? Int, 41)
        let split = try XCTUnwrap((object["root"] as? [String: Any])?["split"] as? [String: Any])
        XCTAssertEqual(split["direction"] as? String, "down")
        XCTAssertEqual(split["pinned"] as? Bool, true)
        XCTAssertNil(split["id"])
        let before = try XCTUnwrap((split["before"] as? [String: Any])?["pane"] as? [String: Any])
        XCTAssertEqual(before["id"] as? String, "p1")
        XCTAssertEqual(before["kind"] as? String, "terminal")

        let alone = try XCTUnwrap(JSONSerialization.jsonObject(
            with: Termiod.paneMovePayload(pane: "p2", anchor: nil)) as? [String: Any])
        XCTAssertEqual(alone["to"] as? String, "new_group")
        XCTAssertNil(alone["anchor"])
    }

    func testPanesTheHostHasInDifferentProjectsAreNotGathered() throws {
        let json = #"""
        {"revision": 1, "seeded": true,
         "projects": [{"id": "project:x", "path": "/x", "label": "x",
                       "groups": [{"id": "g1", "root": {"pane": {"id": "p1", "kind": "terminal", "session": "a"}}, "focused": "p1"}]}],
         "loose": [{"id": "g2", "root": {"pane": {"id": "p2", "kind": "terminal", "session": "b"}}, "focused": "p2"}]}
        """#
        let host = try JSONDecoder().decode(Termiod.HostView.self, from: Data(json.utf8))
        let plan = HostArrangement.plan(wanted: [rightHalf], alone: [], in: host)
        XCTAssertEqual(plan.steps, [])
        XCTAssertTrue(plan.complete, "no later push could gather them either, so nothing retries")
    }

    func testAGroupThisPlanCreatesWaitsForTheHostToNameIt() throws {
        let four = #"{"split": {"direction": "right", "ratio": 0.5, "before": {"split": {"direction": "right", "ratio": 0.5, "before": \#(pane("p1", "a")), "after": \#(pane("p2", "b"))}}, "after": {"split": {"direction": "right", "ratio": 0.5, "before": \#(pane("p3", "c")), "after": \#(pane("p4", "d"))}}}}"#
        let host = try view("[\(group("g1", four, focused: "p1"))]")
        let second = WantedTree.split(id: "split:2", direction: "down", ratio: 0.5, pinned: false,
                                      before: .session("c"), after: .session("d"))
        let plan = HostArrangement.plan(wanted: [rightHalf, second], alone: [], in: host)
        XCTAssertFalse(plan.complete, "c and d are gathered by the next push, once their group has an id")
        XCTAssertFalse(plan.steps.contains { step in
            if case let .arrange(group, _, _, _) = step { return group.hasPrefix("new:") }
            return false
        })
    }

    func testTwoLeavesForOnePaneArePlannedAsNothing() throws {
        let host = try view("[\(group("g1", pane("p1", "a"), focused: "p1"))]")
        let twice = WantedTree.split(id: "split:3", direction: "right", ratio: 0.5, pinned: false,
                                     before: .session("a"), after: .session("a"))
        XCTAssertEqual(HostArrangement.plan(wanted: [twice], alone: [], in: host).steps, [])
    }

    func testAnotherClientsGroupIsLeftWholeAndTheAnchorLeavesIt() throws {
        let three = #"{"split": {"direction": "right", "ratio": 0.5, "before": \#(pane("p1", "a")), "after": {"split": {"direction": "right", "ratio": 0.5, "before": \#(pane("p2", "b")), "after": \#(pane("p3", "c"))}}}}"#
        let host = try view("[\(group("g1", three, focused: "p1"))]")
        let plan = HostArrangement.plan(wanted: [rightHalf], alone: [], in: host)
        XCTAssertEqual(plan.steps, [.move(pane: "p1", anchor: nil)])
        XCTAssertFalse(plan.complete)
    }

    private func live(_ id: String, _ name: String) throws -> Termiod.SessionInformation {
        let json = #"{"id": "\#(id)", "name": "\#(name)", "pid": 1, "alive": true, "cwd": "/", "command": "sh", "status": "idle"}"#
        return try JSONDecoder().decode(Termiod.SessionInformation.self, from: Data(json.utf8))
    }

    func testASharedNameResolvesToNoSession() throws {
        let leaves = ["row": ArrangedLeaf(id: "s1", name: "build")]
        let resolve = ArrangedLeaf.resolver(leaves, live: [try live("s1", "build"), try live("s2", "build")])
        XCTAssertNil(resolve("row"), "the recorded id was recorded by that same shared name")
    }

    func testARecordedIdWinsAndANameBeatsALookalikeId() throws {
        let sessions = [try live("s1", "one"), try live("x", "other"), try live("s3", "x")]
        let resolve = ArrangedLeaf.resolver(
            ["a": ArrangedLeaf(id: "s1", name: "one"), "b": ArrangedLeaf(id: nil, name: "x")], live: sessions)
        XCTAssertEqual(resolve("a"), "s1")
        XCTAssertEqual(resolve("b"), "s3", "the session named x, not the one whose id is x")
    }

    @MainActor
    func testAToolTabIsLeftOutOfItsGroupsTree() {
        let terminal = UUID(), tool = UUID(), other = UUID()
        let inner = SplitNode.split(SplitBranch(direction: .vertical, ratio: 0.5,
                                                first: .leaf(terminal), second: .leaf(tool)))
        let root = SplitNode.split(SplitBranch(direction: .horizontal, ratio: 0.5,
                                               first: inner, second: .leaf(other)))
        let tree = TermioStore.wantedTree(root, skipping: [tool], name: { $0.uuidString })
        guard case let .split(_, direction, _, _, before, after)? = tree else {
            return XCTFail("the two terminals stay a split")
        }
        XCTAssertEqual(direction, "right")
        XCTAssertEqual(before, .session(terminal.uuidString))
        XCTAssertEqual(after, .session(other.uuidString))
        XCTAssertNil(TermioStore.wantedTree(.leaf(tool), skipping: [tool], name: { $0.uuidString }))
    }
}
