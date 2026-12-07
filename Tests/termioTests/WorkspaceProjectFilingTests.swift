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

        let (workspaces, projects) = WorkspaceMigration.reconcile(
            workspaces: [work, side], projects: [api, web])

        XCTAssertEqual(workspaces.map(\.id), [work.id])
        XCTAssertEqual(workspaces.first?.looseSessions.map(\.title), ["Terminal 1", "Terminal 2"])
        XCTAssertEqual(projects.map(\.workspaceID), [work.id, work.id])
    }

    /// A tree with only a box's workspace still gets one for This Mac, so a local
    /// shell always has a section to land in.
    func testThisMacAlwaysHasAWorkspace() {
        let ukvps = Workspace(name: "ukvps", deviceAlias: "ukvps")

        let (workspaces, _) = WorkspaceMigration.reconcile(workspaces: [ukvps], projects: [])

        XCTAssertEqual(workspaces.map(\.device), [.thisMac, .ssh(alias: "ukvps")])
    }

    /// One alias that recorded two different machines is two machines: the
    /// workspaces stay apart rather than filing one box's projects on the other.
    func testOneAliasWithTwoRecordedDevicesStaysApart() {
        let before = Workspace(name: "vps", deviceAlias: "vps", deviceID: "h_aaaa")
        let after = Workspace(name: "vps", deviceAlias: "vps", deviceID: "h_bbbb")

        let (workspaces, _) = WorkspaceMigration.reconcile(workspaces: [before, after], projects: [])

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

        let (workspaces, _) = WorkspaceMigration.reconcile(workspaces: [box], projects: [])

        XCTAssertEqual(workspaces.first { $0.device.isThisMac }?.looseSessions.map(\.id), [shell.id])
        XCTAssertEqual(workspaces.first { $0.id == box.id }?.looseSessions.map(\.id), [durable.id])
    }

    /// An orphan project in a tree that has only a box's workspace is filed on
    /// This Mac, not on the box.
    func testAnOrphanLandsOnThisMacWhenOnlyABoxExists() {
        let box = Workspace(name: "vps", deviceAlias: "vps")
        let orphan = Project(workspaceID: UUID(), name: "termio", path: "/code/termio",
                             branch: "main", sessions: [])

        let (workspaces, projects) = WorkspaceMigration.reconcile(workspaces: [box], projects: [orphan])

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

        let (workspaces, projects) = WorkspaceMigration.reconcile(
            workspaces: [ukvps], projects: [api])

        XCTAssertEqual(workspaces.filter { $0.deviceAlias == "ukvps" }.count, 1,
                       "nothing to split: the checkout claims nothing")
        XCTAssertEqual(workspaces.first { $0.id == ukvps.id }?.device, .ssh(alias: "ukvps"))
        XCTAssertEqual(projects.first?.workspaceID, ukvps.id)
    }

    /// The launch after the upgrade. The first `reconcile` reads the machine each
    /// checkout recorded and files the tree by it; the save that follows drops
    /// those keys, because the workspace is where the machine lives now. The
    /// second launch must then leave the same tree alone — the round trip is what
    /// makes this a different input from the first pass.
    func testTheLaunchAfterAnUpgradeChangesNothing() throws {
        let scope = Workspace(name: "Work", looseSessions: [Session(title: "Terminal 1")])
        var remote = project("api", in: scope)
        remote.legacyDevice = KnownDevice(alias: "ukvps", deviceID: "h_aaaa")

        let upgraded = WorkspaceMigration.reconcile(
            workspaces: [scope], projects: [project("termio", in: scope), remote])
        XCTAssertEqual(upgraded.workspaces.count, 2, "the mixed workspace splits on the upgrade")

        // What the state file holds afterwards: `legacyDevice` is decoded, never
        // written, so the next launch decodes projects that name no machine.
        let saved = try JSONDecoder().decode(
            [Project].self, from: try JSONEncoder().encode(upgraded.projects))
        XCTAssertTrue(saved.allSatisfy { $0.legacyDevice == nil })

        let relaunched = WorkspaceMigration.reconcile(
            workspaces: upgraded.workspaces, projects: saved)

        XCTAssertEqual(relaunched.workspaces, upgraded.workspaces)
        XCTAssertEqual(relaunched.projects.map(\.workspaceID), saved.map(\.workspaceID))
    }
}
