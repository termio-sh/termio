@testable import TermioMobile
import TermioShared
import XCTest

/// A project with nothing running reaches this phone through the host's view,
/// the `view:host` resource, because no session exists to derive it from. The
/// wire the phone used before sent every project the Mac knew; this is what
/// lets the Session Protocol show the same list.
///
/// The frames below are the daemon's own JSON (`termiod/src/protocol.rs`), run
/// through the real decode.
final class TermiodHostViewRosterTests: XCTestCase {
    private func makeBackend() -> TermiodBackend {
        guard let url = URL(string: "ws://127.0.0.1:9/ws") else {
            fatalError("a literal URL that does not parse")
        }
        return TermiodBackend(endpoint: DeviceEndpoint(url: url), sessionID: nil)
    }

    private func handshake(_ backend: TermiodBackend, caps: String) throws {
        let payload = Data(
            ("{\"op\":\"hello_ok\",\"host_id\":\"h_1\",\"host\":\"vps\","
                + "\"client_id\":\"c_1\",\"proto\":1,\"caps\":[\(caps)],"
                + "\"home\":\"/root\"}").utf8)
        guard case .helloOk(let hello) = try Termiod.decodeControl(payload) else {
            return XCTFail("a hello_ok decoded as something else")
        }
        backend.handshakeLanded(hello)
    }

    private func viewChanged(revision: UInt64, projects: [(path: String, label: String)]) throws
        -> Termiod.IncomingEvent
    {
        let rows = projects.enumerated().map { index, project in
            "{\"id\":\"p\(index)\",\"path\":\"\(project.path)\",\"label\":\"\(project.label)\"}"
        }
        return try Termiod.decodeEvent(Data(
            ("{\"ev\":\"view_changed\",\"resource\":\"view:host\",\"seq\":\(revision),"
                + "\"view\":{\"revision\":\(revision),\"projects\":[\(rows.joined(separator: ","))],"
                + "\"loose\":[],\"seeded\":true,\"seed\":\"s1\"}}").utf8))
    }

    private func drawnProjects(_ backend: TermiodBackend) -> [String] {
        var names: [String] = []
        backend.onRoster = { roster in names = roster.projects.map(\.name) }
        backend.forcePublishForTests()
        backend.onRoster = nil
        return names
    }

    func testAProjectWithNothingRunningIsDrawnFromTheView() throws {
        let backend = makeBackend()
        try handshake(backend, caps: "\"events\",\"resources\",\"view\"")
        XCTAssertEqual(drawnProjects(backend), [])

        backend.receive(try viewChanged(revision: 3, projects: [(path: "/srv/empty", label: "Empty")]))
        XCTAssertEqual(drawnProjects(backend), ["Empty"])
    }

    /// Every batch is the whole view, so the only one to refuse is older than
    /// the one held.
    func testAnOlderRevisionDoesNotReplaceANewerOne() throws {
        let backend = makeBackend()
        try handshake(backend, caps: "\"events\",\"resources\",\"view\"")
        backend.receive(try viewChanged(revision: 5, projects: [(path: "/srv/new", label: "New")]))
        backend.receive(try viewChanged(revision: 4, projects: [(path: "/srv/old", label: "Old")]))
        XCTAssertEqual(drawnProjects(backend), ["New"])
    }

    /// A reconnect may land on a host that has stopped keeping a view, and the
    /// projects of the previous connection are not that host's.
    func testAHandshakeWithoutTheViewDropsTheOneHeld() throws {
        let backend = makeBackend()
        try handshake(backend, caps: "\"events\",\"resources\",\"view\"")
        backend.receive(try viewChanged(revision: 3, projects: [(path: "/srv/empty", label: "Empty")]))
        try handshake(backend, caps: "\"events\",\"resources\"")
        XCTAssertEqual(drawnProjects(backend), [])
    }
}
