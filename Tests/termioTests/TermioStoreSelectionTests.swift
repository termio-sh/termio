import XCTest

@testable import termio

/// Selecting a session is the store's busiest write: every sidebar click, every
/// deep link and every ⌘⇧] lands in `selectedSessionID`'s `didSet`, which then
/// acknowledges the arriving session's "your turn" cue. These cover that
/// acknowledgement — the half of it a window isn't needed to see.
///
/// The path was untestable until `AppChannel.isTermioAppBundle` learned to tell
/// termio's own bundle from any bundle at all: under `xctest` the old predicate
/// said yes, `markSeen` reached `UNUserNotificationCenter`, and the whole run
/// died on `SIGABRT`.
@MainActor
final class TermioStoreSelectionTests: XCTestCase {
    private var directory: URL!
    private var defaults: UserDefaults!
    private var suiteName: String!

    override func setUp() async throws {
        try await super.setUp()
        directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("store-selection-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        suiteName = "store-selection-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
        defaults.removePersistentDomain(forName: suiteName)
        try await super.tearDown()
    }

    /// Both settings layers are handed scratch storage: a test must not rewrite
    /// the settings file or the defaults domain of the termio the user is running.
    private func makeStore(sessions: [Session]) -> TermioStore {
        var workspace = Workspace(name: "Default")
        workspace.looseSessions = sessions
        let settings = AppSettings(
            defaults: defaults,
            settingsStore: SettingsStore(
                defaults: defaults,
                fileURL: directory.appendingPathComponent("settings.json"),
                domainName: suiteName))
        return TermioStore(workspaces: [workspace], settings: settings)
    }

    /// A finished agent's dot is dismissed by looking at it: "ready for you" has
    /// been read the moment its session is on screen.
    func testSelectingAFinishedSessionClearsItsCue() {
        let watched = Session(title: "Terminal 1", agent: .terminal)
        let finished = Session(title: "Terminal 2", agent: .claudeCode)
        let store = makeStore(sessions: [watched, finished])
        store.setStatus(.done, for: finished.id)

        store.selectedSessionID = finished.id

        XCTAssertEqual(store.status(for: finished.id), .idle)
    }

    /// A blocked agent's dot is not: reading a permission prompt is not answering
    /// it, so only the agent proceeding clears one.
    func testSelectingABlockedSessionKeepsItsCue() {
        let watched = Session(title: "Terminal 1", agent: .terminal)
        let blocked = Session(title: "Terminal 2", agent: .claudeCode)
        let store = makeStore(sessions: [watched, blocked])
        store.setStatus(.needsAttention, for: blocked.id)
        store.blockingAttention.insert(blocked.id)

        store.selectedSessionID = blocked.id

        XCTAssertEqual(store.status(for: blocked.id), .needsAttention)
    }

    /// Which sessions have a screen in front of them, which is what a surface
    /// declares to the daemon as its viewport when it is made. Surfaces are
    /// made lazily on first render, so this is usually "yes" — but the phone
    /// and `termio tab send` both make one for a session no pane is
    /// showing, and that one has no viewport to declare
    /// (`docs/design/20260901-pty-size-is-not-the-write-token.md` §5.1).
    func testOnlyTheSessionsAPaneIsShowingHaveAScreen() {
        let shown = Session(title: "Terminal 1")
        let grouped = Session(title: "Terminal 2")
        let elsewhere = Session(title: "Terminal 3")
        let store = makeStore(sessions: [shown, grouped, elsewhere])
        store.selectedSessionID = shown.id

        XCTAssertTrue(store.isPaneOnScreen(shown.id))
        XCTAssertFalse(store.isPaneOnScreen(elsewhere.id))

        // Grouping puts both halves on screen, selected or not.
        store.dropSession(grouped.id, onto: shown.id, zone: .right)
        XCTAssertTrue(store.isPaneOnScreen(shown.id))
        XCTAssertTrue(store.isPaneOnScreen(grouped.id))
        XCTAssertFalse(store.isPaneOnScreen(elsewhere.id))

        // Zooming one takes the others off it — they keep their frames and are
        // drawn at zero opacity, which is not a screen anyone is looking at.
        store.selectedSessionID = grouped.id
        store.isPaneZoomed = true
        XCTAssertTrue(store.isPaneOnScreen(grouped.id))
        XCTAssertFalse(store.isPaneOnScreen(shown.id))
    }

    func testPaneGestureStateDoesNotInvalidateStoreObservers() {
        let first = Session(title: "Terminal 1")
        let second = Session(title: "Terminal 2")
        let store = makeStore(sessions: [first, second])
        var storeChanges = 0
        let token = store.objectWillChange.sink { storeChanges += 1 }
        defer { token.cancel() }

        store.paneDrag = PaneDragState(source: first.id, target: second.id, zone: .right)
        store.paneDrag = nil
        store.draggingSessionID = first.id
        store.sessionDropTarget = SessionDropTarget(pane: second.id, zone: .right)
        store.sessionDropTarget = nil
        store.draggingSessionID = nil

        XCTAssertEqual(storeChanges, 0, "transient pane/drag state must not broadcast TermioStore.objectWillChange")
    }

    func testStreamAppearanceAndThemeCachesTrackSettings() {
        let session = Session(title: "Terminal 1")
        let store = makeStore(sessions: [session])

        let firstAppearance = store.streamAppearance()
        XCTAssertEqual(store.streamAppearance(), firstAppearance)

        store.settings.fontSize = Double(firstAppearance.fontSize) + 2
        let updatedAppearance = store.streamAppearance()
        XCTAssertEqual(updatedAppearance.fontSize, firstAppearance.fontSize + 2)

        let darkTheme = store.streamTheme(dark: true)
        XCTAssertEqual(store.streamTheme(dark: true), darkTheme)
        store.settings.cursorBlink.toggle()
        XCTAssertNotEqual(store.streamTheme(dark: true)?.cursorBlink, darkTheme?.cursorBlink)
    }

    func testSessionControlResolvesLooseHomeTabsByLegacyEnvDaemonIdCwdAndDaemonLink() async throws {
        var caller = Session(title: "Claude Code", agent: .claudeCode)
        caller.termiodDaemonID = "bcb2cd4d"
        var sibling = Session(title: "Terminal 1", agent: .terminal)
        let adoptedUUID = UUID()
        sibling.termiodSessionName = adoptedUUID.uuidString
        sibling.termiodDaemonID = "366d22d6"
        let store = makeStore(sessions: [caller, sibling])
        store.settings.sessionControlEnabled = true

        func send(_ json: [String: Any]) async throws -> [String: Any] {
            let data = try JSONSerialization.data(withJSONObject: json)
            let request = try JSONDecoder().decode(ControlRequest.self, from: data)
            let reply = await store.handleSessionControl(request)
            return try XCTUnwrap(JSONSerialization.jsonObject(with: reply) as? [String: Any])
        }

        // 1. Legacy TERMIO_SESSION raw UUID resolves loose scope.
        let byUUID = try await send([
            "op": "list", "format": "json",
            "caller_session": caller.id.uuidString, "caller_cwd": "/tmp",
        ])
        XCTAssertEqual(byUUID["ok"] as? Bool, true)
        XCTAssertEqual((byUUID["sessions"] as? [[String: Any]])?.count, 2)

        // 2. TERMIOD_SESSION_ID hex id resolves loose scope.
        let byDaemonID = try await send([
            "op": "list", "format": "json",
            "caller_session": "bcb2cd4d", "caller_cwd": "/tmp",
        ])
        XCTAssertEqual(byDaemonID["ok"] as? Bool, true)

        // 3. Plain shell directly in $HOME resolves this Mac's loose scope.
        let byHomeCwd = try await send([
            "op": "list", "format": "json",
            "caller_session": "", "caller_cwd": TermioStore.looseTerminalRoot,
        ])
        XCTAssertEqual(byHomeCwd["ok"] as? Bool, true)

        // 4. Closing a loose tab by the link `termio tab ls --all` prints
        //    (encoded from `termiodSessionName`) succeeds and removes the row.
        let daemonLink = "\(AppChannel.urlScheme):\(TabID.encode(adoptedUUID))"
        let closed = try await send([
            "op": "close", "format": "json",
            "caller_session": "", "caller_cwd": TermioStore.looseTerminalRoot,
            "target": daemonLink,
        ])
        XCTAssertEqual(closed["ok"] as? Bool, true)
        XCTAssertNil(store.session(sibling.id))
    }
}
