import XCTest
@testable import termio

/// Where a project is filed, now that each machine has one workspace and the
/// workspace is what says which machine a checkout is on.
@MainActor
final class WorkspaceProjectFilingTests: XCTestCase {
    private func makeStore(workspaces: [Workspace], projects: [Project]) -> TermioStore {
        let defaults = UserDefaults(suiteName: "workspace-filing-\(UUID().uuidString)")
            ?? UserDefaults.standard
        return TermioStore(
            workspaces: workspaces, projects: projects,
            settings: AppSettings(defaults: defaults))
    }

    private func project(_ name: String, in workspace: Workspace) -> Project {
        Project(workspaceID: workspace.id, name: name, path: "/code/\(name)",
                branch: "main", sessions: [])
    }

    // MARK: - One section per machine

    /// The sidebar draws This Mac first, then each other machine by name.
    func testThisMacComesFirstThenMachinesByName() {
        let ukvps = Workspace(name: "ukvps", deviceAlias: "ukvps")
        let devbox = Workspace(name: "devbox", deviceAlias: "devbox")
        let local = Workspace(name: "Sessions")
        let store = makeStore(workspaces: [ukvps, devbox, local], projects: [])

        XCTAssertEqual(store.orderedWorkspaces.map(\.deviceAlias), [nil, "devbox", "ukvps"])
    }

    /// Two workspaces a user named on one machine fold into one section. The
    /// first keeps its id, its projects stay, and the second's projects follow.
    func testWorkspacesOnOneMachineMergeIntoOne() {
        let work = Workspace(name: "Work", looseSessions: [Session(title: "Terminal 1")])
        let side = Workspace(name: "Side", looseSessions: [Session(title: "Terminal 2")])
        let api = project("api", in: work)
        let web = project("web", in: side)

        let (workspaces, projects) = TermioStore.reconcileWorkspaces(
            [work, side], projects: [api, web])

        XCTAssertEqual(workspaces.map(\.id), [work.id])
        XCTAssertEqual(workspaces.first?.looseSessions.map(\.title), ["Terminal 1", "Terminal 2"])
        XCTAssertEqual(projects.map(\.workspaceID), [work.id, work.id])
    }

    /// A tree with only a box's workspace still gets one for This Mac, so a local
    /// shell always has a section to land in.
    func testThisMacAlwaysHasAWorkspace() {
        let ukvps = Workspace(name: "ukvps", deviceAlias: "ukvps")

        let (workspaces, _) = TermioStore.reconcileWorkspaces([ukvps], projects: [])

        XCTAssertEqual(workspaces.map(\.device), [.thisMac, .ssh(alias: "ukvps")])
    }

    /// One alias that recorded two different machines is two machines: the
    /// workspaces stay apart rather than filing one box's projects on the other.
    func testOneAliasWithTwoRecordedDevicesStaysApart() {
        let before = Workspace(name: "vps", deviceAlias: "vps", deviceID: "h_aaaa")
        let after = Workspace(name: "vps", deviceAlias: "vps", deviceID: "h_bbbb")

        let (workspaces, _) = TermioStore.reconcileWorkspaces([before, after], projects: [])

        XCTAssertEqual(Set(workspaces.compactMap(\.deviceID)), ["h_aaaa", "h_bbbb"])
    }

    /// A plain `ssh` shell an older build filed under a box is a PTY on this Mac,
    /// so the load moves it to This Mac's section.
    func testAPlainSSHShellFiledUnderABoxMovesToThisMac() {
        var shell = Session(title: "vps")
        shell.sshHost = "vps"
        var durable = Session(title: "Terminal 1")
        durable.termiodRemoteHost = "vps"
        let box = Workspace(name: "vps", looseSessions: [shell, durable], deviceAlias: "vps")

        let (workspaces, _) = TermioStore.reconcileWorkspaces([box], projects: [])

        XCTAssertEqual(workspaces.first { $0.device.isThisMac }?.looseSessions.map(\.id), [shell.id])
        XCTAssertEqual(workspaces.first { $0.id == box.id }?.looseSessions.map(\.id), [durable.id])
    }

    /// An orphan project in a tree that has only a box's workspace is filed on
    /// This Mac, not on the box.
    func testAnOrphanLandsOnThisMacWhenOnlyABoxExists() {
        let box = Workspace(name: "vps", deviceAlias: "vps")
        let orphan = Project(workspaceID: UUID(), name: "termio", path: "/code/termio",
                             branch: "main", sessions: [])

        let (workspaces, projects) = TermioStore.reconcileWorkspaces([box], projects: [orphan])

        let home = workspaces.first { $0.device.isThisMac }
        XCTAssertNotNil(home)
        XCTAssertEqual(projects.first?.workspaceID, home?.id)
    }

    /// With nothing selected, the verbs with no row of their own land on This Mac,
    /// not on the machine the last selection was on.
    func testClearingTheSelectionReturnsToThisMac() {
        var remote = Session(title: "Terminal 1")
        remote.termiodRemoteHost = "vps"
        let box = Workspace(name: "vps", looseSessions: [remote], deviceAlias: "vps")
        let store = makeStore(workspaces: [Workspace(name: "Sessions"), box], projects: [])

        store.selectedSessionID = remote.id
        XCTAssertEqual(store.currentWorkspace.deviceAlias, "vps")
        store.selectedSessionID = nil

        XCTAssertTrue(store.currentWorkspace.device.isThisMac)
    }

    /// A launch that ended on a box with nothing to show opens on This Mac, so ⌘T
    /// and ⌘O do not reach for a machine nothing on screen is on.
    func testALaunchOnAnEmptyBoxOpensOnThisMac() {
        let box = Workspace(name: "vps", deviceAlias: "vps")
        let defaults = UserDefaults(suiteName: "workspace-filing-\(UUID().uuidString)")
            ?? UserDefaults.standard
        let settings = AppSettings(defaults: defaults)
        settings.currentWorkspaceID = box.id

        let store = TermioStore(workspaces: [Workspace(name: "Sessions"), box], settings: settings)

        XCTAssertTrue(store.currentWorkspace.device.isThisMac)
    }

    // MARK: - What a checkout that names no machine means

    /// A checkout filed in a box's workspace and recording no machine of its own
    /// is on that box. Reading its silence as "this Mac" — which is what it meant
    /// in a file written before the hierarchy — would tear every remote checkout
    /// off its workspace.
    func testACheckoutThatRecordsNoMachineIsOnItsWorkspacesMachine() {
        let ukvps = Workspace(name: "ukvps", deviceAlias: "ukvps")
        let api = project("api", in: ukvps)

        let (workspaces, projects) = TermioStore.reconcileWorkspaces(
            [ukvps], projects: [api])

        XCTAssertEqual(workspaces.filter { $0.deviceAlias == "ukvps" }.count, 1,
                       "nothing to split: the checkout claims nothing")
        XCTAssertEqual(workspaces.first { $0.id == ukvps.id }?.device, .ssh(alias: "ukvps"))
        XCTAssertEqual(projects.first?.workspaceID, ukvps.id)
    }

    // MARK: - Project order

    /// Projects keep the order they were added in; never A→Z.
    func testProjectsKeepTheirOrder() {
        let local = Workspace(name: "Sessions")
        let store = makeStore(workspaces: [local], projects: [
            project("mango", in: local), project("apple", in: local), project("zeta", in: local),
        ])
        XCTAssertEqual(store.projects(inWorkspace: local.id).map(\.name), ["mango", "apple", "zeta"])
    }

    /// A drag moves a project before another on its machine, or to the end of it,
    /// and never beside a project on another machine.
    func testMoveProjectStaysOnItsMachine() {
        let local = Workspace(name: "Sessions")
        let box = Workspace(name: "box", deviceAlias: "box")
        let a = project("a", in: local), b = project("b", in: local), c = project("c", in: local)
        let remote = project("r", in: box)
        let store = makeStore(workspaces: [local, box], projects: [a, b, remote, c])

        store.moveProject(c.id, before: a.id)
        XCTAssertEqual(store.projects(inWorkspace: local.id).map(\.name), ["c", "a", "b"])
        store.moveProject(c.id, before: nil)
        XCTAssertEqual(store.projects(inWorkspace: local.id).map(\.name), ["a", "b", "c"])
        store.moveProject(a.id, before: remote.id)
        XCTAssertEqual(store.projects(inWorkspace: local.id).map(\.name), ["a", "b", "c"],
                       "a project on another machine is no gap")
        XCTAssertEqual(store.projects(inWorkspace: box.id).map(\.name), ["r"])
    }

    // MARK: - Chats are gone

    /// Older builds started loose agents ("chats") in `~/.termio/chats`. They load
    /// as shells, so a relaunch never starts an agent at `$HOME`; a shell the user
    /// turned into an agent by running one keeps its agent and its resume pin.
    func testSavedChatsLoadAsShells() throws {
        let chatRoot = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".termio/chats").path
        let json = """
        {"id": "A0000000-0000-0000-0000-000000000001", "name": "Tabs",
         "terminals": [
           {"id": "70000000-0000-0000-0000-000000000001", "title": "Claude Code",
            "agent": "claudeCode", "createdAt": 0, "resumeID": "merged-chat",
            "spawnDirectory": "\(chatRoot)"},
           {"id": "70000000-0000-0000-0000-000000000002", "title": "Claude Code",
            "agent": "claudeCode", "createdAt": 0, "resumeID": "promoted"}
         ],
         "chats": [
           {"id": "71000000-0000-0000-0000-000000000001", "title": "Codex",
            "agent": "codex", "createdAt": 0, "resumeID": "old-chat"}
         ]}
        """
        let workspace = try JSONDecoder().decode(Workspace.self, from: Data(json.utf8))
        XCTAssertEqual(workspace.looseSessions.map(\.agent), [.terminal, .claudeCode, .terminal])
        XCTAssertEqual(workspace.looseSessions.map(\.resumeID), [nil, "promoted", nil])
        XCTAssertEqual(workspace.looseSessions.map(\.spawnDirectory), [nil, nil, nil])
    }
}
