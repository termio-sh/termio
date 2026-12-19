import XCTest
@testable import termio

/// Resume binds a relaunched session to the conversation the agent created, by
/// reading the agent's own session header. omp puts a title record on line 1 and
/// the header on line 2, so a reader that only takes line 1 finds no id and every
/// omp session silently relaunches blank.
final class AgentSessionStoreTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("AgentSessionStoreTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: root)
    }

    private func agent(id: String, idPath: String, cwdPath: String) throws -> AgentPreset {
        let json = """
        { "id": "\(id)", "name": "\(id)", "command": "\(id)",
          "resume": { "resume": "--resume {id}",
            "discover": { "root": "\(root.path)", "format": "jsonl",
                          "id": "\(idPath)", "cwd": "\(cwdPath)" } } }
        """
        let manifest = try JSONDecoder().decode(AgentManifest.self, from: Data(json.utf8))
        return try manifest.definition(directory: root, resourceBundle: .main)
    }

    private func write(_ lines: [String], to name: String) throws -> URL {
        let directory = root.appendingPathComponent("--project--", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(name)
        try (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private func codexAgent() throws -> AgentPreset {
        let url = try XCTUnwrap(Bundle.termioResources.url(
            forResource: "codex", withExtension: "json", subdirectory: "agents"))
        var manifest = try JSONDecoder().decode(AgentManifest.self, from: Data(contentsOf: url))
        guard case .spec(var fields) = manifest.resume else {
            throw AgentManifest.ManifestError.invalid("Codex requires a discovery descriptor")
        }
        var discover = try XCTUnwrap(fields.discover)
        discover.root = root.path
        fields.discover = discover
        manifest.resume = .spec(fields)
        return try manifest.definition(directory: root, resourceBundle: .termioResources)
    }

    private func rollout(_ id: String, fields: [String: Any], created: Date) throws -> URL {
        var payload = fields
        payload["id"] = id
        payload["cwd"] = root.path
        let data = try JSONSerialization.data(withJSONObject: ["type": "session_meta", "payload": payload])
        let url = try write([String(decoding: data, as: UTF8.self)], to: "\(id).jsonl")
        try FileManager.default.setAttributes([.creationDate: created], ofItemAtPath: url.path)
        return url
    }

    private func transcriptURL(_ path: String?) throws -> URL {
        URL(fileURLWithPath: try XCTUnwrap(path)).resolvingSymlinksInPath()
    }

    func testCodexRediscoverySkipsGuardianAndFollowsNewConversation() throws {
        let codex = try codexAgent()
        let launch = Date().addingTimeInterval(-60)
        let user = try rollout("user", fields: ["thread_source": "user", "source": "cli"], created: launch)
        _ = try rollout("review", fields: ["thread_source": "guardian_review"],
                        created: launch.addingTimeInterval(10))

        let current = try XCTUnwrap(AgentSessionStore.rediscover(agent: codex, directory: root.path, after: launch))
        XCTAssertEqual(current.id, "user")
        XCTAssertEqual(try transcriptURL(current.transcriptPath), user.resolvingSymlinksInPath())

        let next = try rollout("new", fields: ["source": ["subagent": NSNull()]],
                               created: launch.addingTimeInterval(20))
        let rotated = try XCTUnwrap(AgentSessionStore.rediscover(agent: codex, directory: root.path, after: launch))
        XCTAssertEqual(rotated.id, "new")
        XCTAssertEqual(try transcriptURL(rotated.transcriptPath), next.resolvingSymlinksInPath())
    }

    func testCodexExclusionsApplyOnlyToDiscovery() throws {
        let codex = try codexAgent()
        let launch = Date().addingTimeInterval(-60)
        let cases: [[String: Any]] = [
            ["thread_source": "guardian_review"],
            ["source": ["subagent": ["thread_spawn": ["parent_thread_id": "user"]]]],
        ]
        for fields in cases {
            let url = try rollout("review", fields: fields, created: launch)
            XCTAssertNil(AgentSessionStore.discover(agent: codex, directory: root.path, after: launch))
            XCTAssertNil(AgentSessionStore.discoverTranscript(agent: codex, directory: root.path, after: launch))
            XCTAssertNil(AgentSessionStore.rediscover(agent: codex, directory: root.path, after: launch))
            let transcript = AgentSessionStore.transcript(agent: codex, id: "review")
            XCTAssertEqual(try transcriptURL(transcript), url.resolvingSymlinksInPath())
            try FileManager.default.removeItem(at: url)
        }
    }

    func testHeaderAfterTitleRecordIsDiscovered() throws {
        let omp = try agent(id: "omp", idPath: "id", cwdPath: "cwd")
        let launchedAt = Date()
        let url = try write([
            #"{"type":"title","v":1,"title":"🔎 Add search","source":"auto","pad":"   "}"#,
            #"{"type":"session","version":3,"id":"01a14f8c-f45f-7000","cwd":"\#(root.path)"}"#,
            #"{"type":"message","role":"user"}"#,
        ], to: "2026-10-18T15-06-40-095Z_01a14f8c-f45f-7000.jsonl")

        XCTAssertEqual(
            AgentSessionStore.discover(agent: omp, directory: root.path, after: launchedAt),
            "01a14f8c-f45f-7000")
        let transcript = try XCTUnwrap(AgentSessionStore.transcript(agent: omp, id: "01a14f8c-f45f-7000"))
        XCTAssertEqual(
            URL(fileURLWithPath: transcript).resolvingSymlinksInPath().path,
            url.resolvingSymlinksInPath().path)
    }

    func testHeaderOnFirstLineStillDiscovered() throws {
        let codex = try agent(id: "codex", idPath: "payload.id", cwdPath: "payload.cwd")
        let launchedAt = Date()
        _ = try write([
            #"{"type":"session_meta","payload":{"id":"rollout-1","cwd":"\#(root.path)"}}"#,
        ], to: "rollout-1.jsonl")

        XCTAssertEqual(
            AgentSessionStore.discover(agent: codex, directory: root.path, after: launchedAt),
            "rollout-1")
    }
}
