import XCTest
@testable import termio

/// Where work that runs on **this Mac** is filed once a workspace belongs to
/// exactly one machine.
///
/// Every machine has exactly one workspace, This Mac always among them, and
/// local work — a shell, a folder, an `ssh` PTY — is filed under This Mac.
@MainActor
final class WorkspaceDeviceTests: XCTestCase {
    private func makeStore(workspaces: [Workspace], current: Workspace) -> TermioStore {
        let defaults = UserDefaults(suiteName: "workspace-device-\(UUID().uuidString)")
            ?? UserDefaults.standard
        let store = TermioStore(workspaces: workspaces, settings: AppSettings(defaults: defaults))
        store.currentWorkspaceID = current.id
        return store
    }

    /// A workspace states its machine outright, so an absent alias stops having to
    /// mean both "this Mac" and "the user made it". Nothing is stored differently —
    /// this reads the field that was always there.
    func testAWorkspaceNamesItsMachine() {
        XCTAssertEqual(Workspace(name: "Sessions").device, .thisMac)
        XCTAssertEqual(Workspace(name: "ukvps", deviceAlias: "ukvps").device,
                       .ssh(alias: "ukvps"))
        XCTAssertNil(WorkspaceDevice.thisMac.alias, "this Mac has no alias to reach it by")
    }

    /// A local shell or a local folder opened while a box's workspace is current
    /// lands on this Mac, not over there — the workspace would otherwise claim work
    /// that machine knows nothing about.
    func testLocalWorkGoesToAWorkspaceOnThisMac() {
        let home = Workspace(name: "Sessions")
        let ukvps = Workspace(name: "ukvps", deviceAlias: "ukvps")
        let store = makeStore(workspaces: [home, ukvps], current: ukvps)

        XCTAssertEqual(store.workspaceForThisMac.id, home.id)
    }

    /// Two workspaces on this Mac become one section: the first keeps its id.
    func testTwoWorkspacesOnThisMacBecomeOne() {
        let home = Workspace(name: "Sessions")
        let other = Workspace(name: "Side")
        let store = makeStore(workspaces: [home, other], current: other)

        XCTAssertEqual(store.workspaces.map(\.id), [home.id])
        XCTAssertEqual(store.workspaceForThisMac.id, home.id)
    }

    /// A tree with only a box's workspace still gets one for this Mac, so local
    /// work never lands in the box's section.
    func testAStoreWithOnlyABoxStillHasThisMac() {
        let ukvps = Workspace(name: "ukvps", deviceAlias: "ukvps")
        let store = makeStore(workspaces: [ukvps], current: ukvps)

        XCTAssertTrue(store.workspaceForThisMac.device.isThisMac)
        XCTAssertNotEqual(store.workspaceForThisMac.id, ukvps.id)
    }

    /// Two workspaces on one box — a user's named one that adopted the box, and
    /// the box's own — fold into the first. Its projects stay, and a session the
    /// `termiod` CLI or the phone starts over there lands in the same section.
    func testTwoWorkspacesOnOneBoxBecomeOne() {
        let named = Workspace(name: "Work")
        let fallback = Workspace(name: "ukvps", deviceAlias: "ukvps")
        var checkout = Project(
            workspaceID: named.id, name: "api", path: "/srv/api", branch: "—", sessions: [])
        checkout.legacyDevice = KnownDevice(alias: "ukvps", deviceID: nil)

        let (workspaces, projects) = WorkspaceMigration.reconcile(
            workspaces: [named, fallback], projects: [checkout])
        XCTAssertEqual(workspaces.filter { $0.deviceAlias == "ukvps" }.map(\.id), [named.id])
        XCTAssertEqual(projects.first?.workspaceID, named.id)

        let store = makeStore(workspaces: workspaces, current: named)
        XCTAssertEqual(store.deviceWorkspace(for: "ukvps"), named.id)
        XCTAssertEqual(store.workspaces.count, 2, "This Mac and the box, nothing minted")
    }

    // MARK: - Where a plain `ssh` shell is filed

    /// An `ssh` shell is a PTY on this Mac, so it is filed under This Mac whatever
    /// the selection is on, and nothing is minted for the box it reaches. The row
    /// names the box, which is what its section cannot say.
    func testAnSSHShellIsFiledUnderThisMac() {
        let home = Workspace(name: "Sessions")
        let ukvps = Workspace(name: "ukvps", deviceAlias: "ukvps")
        let store = makeStore(workspaces: [home, ukvps], current: ukvps)

        store.addSSHSession(host: "oracal")

        XCTAssertEqual(store.workspaces.count, 2, "nothing is minted for the box it reaches")
        XCTAssertEqual(store.workspaces[0].looseSessions.first?.sshHost, "oracal")
        XCTAssertEqual(store.workspaces[0].looseSessions.first?.title, "oracal")
        XCTAssertTrue(store.workspaces[1].looseSessions.isEmpty)
    }
}

/// The two failures an adversarial review found in the first cut of the device
/// pass. Both are launch-2 or loose-session shaped, which is why the original
/// tests missed them.
final class WorkspaceDeviceRegressionTests: XCTestCase {
    private func checkout(_ name: String, in workspace: Workspace, on alias: String?) -> Project {
        var project = Project(
            workspaceID: workspace.id, name: name, path: "/srv/\(name)",
            branch: "—", sessions: [])
        project.legacyDevice = alias.map { KnownDevice(alias: $0, deviceID: nil) }
        return project
    }

    /// A user names a workspace after the box its checkouts live on. Launch 1
    /// stamps the alias; launch 2 must change nothing.
    func testAUserWorkspaceNamedAfterItsMachineSurvivesASecondLaunch() {
        let named = Workspace(name: "ukvps")
        let first = WorkspaceMigration.reconcile(
            workspaces: [named], projects: [checkout("api", in: named, on: "ukvps")])
        XCTAssertEqual(first.workspaces.first { $0.id == named.id }?.deviceAlias, "ukvps",
                       "launch 1 stamps the device")

        let second = WorkspaceMigration.reconcile(
            workspaces: first.workspaces, projects: first.projects)
        XCTAssertEqual(second.workspaces, first.workspaces, "and launch 2 must change nothing at all")
    }

    /// A workspace holding local shells and one remote checkout used to adopt the
    /// remote box, because only projects were consulted — leaving a one-workspace
    /// tree with nowhere on this Mac for local work to go.
    func testLocalLooseShellsKeepAWorkspaceOffARemoteBox() {
        let scope = Workspace(name: "Sessions", looseSessions: [Session(title: "Terminal 1")])
        let (workspaces, _) = WorkspaceMigration.reconcile(
            workspaces: [scope], projects: [checkout("api", in: scope, on: "ukvps")])

        XCTAssertNotNil(
            workspaces.first { $0.device.isThisMac },
            "a local shell is a claim on this Mac, so somewhere must still be local")
        let kept = workspaces.first { $0.id == scope.id }
        XCTAssertEqual(kept?.device, .thisMac, "the shells' own workspace stays local")
        XCTAssertEqual(kept?.looseSessions.count, 1, "and keeps them")
    }

    /// The same, for a loose shell that runs on a box: it claims that box, so a
    /// workspace holding only those does not end up on this Mac by default.
    func testARemoteLooseShellClaimsItsMachine() {
        var shell = Session(title: "Terminal 1")
        shell.termiodRemoteHost = "ukvps"
        let scope = Workspace(name: "Sessions", looseSessions: [shell])

        let (workspaces, _) = WorkspaceMigration.reconcile(workspaces: [scope], projects: [])
        XCTAssertEqual(workspaces.first { $0.id == scope.id }?.device, .ssh(alias: "ukvps"))
    }

    /// A plain `ssh` shell claims neither end. It is a local PTY holding a
    /// connection open, filed wherever the user opened it, so counting it for the
    /// far box handed the user's own scope to that machine on the next launch.
    func testAPlainSSHShellLeavesItsWorkspaceWhereItIs() {
        var shell = Session(title: "oracal")
        shell.sshHost = "oracal"
        let scope = Workspace(name: "Sessions", looseSessions: [shell])

        let (workspaces, _) = WorkspaceMigration.reconcile(workspaces: [scope], projects: [])
        XCTAssertEqual(workspaces.count, 1, "and no half splits off for the box")
        XCTAssertEqual(workspaces[0].device, .thisMac, "the scope the user named stays theirs")
        XCTAssertEqual(workspaces[0].looseSessions.count, 1)
    }

    /// And the mirror: one filed under a box's own workspace must not split a
    /// phantom local half off it either.
    func testAPlainSSHShellLeavesAMachinesWorkspaceWhereItIs() {
        var shell = Session(title: "SSH Shell")
        shell.sshHost = "ukvps"
        let scope = Workspace(name: "ukvps", looseSessions: [shell], deviceAlias: "ukvps")

        let (workspaces, _) = WorkspaceMigration.reconcile(workspaces: [scope], projects: [])
        XCTAssertEqual(workspaces.filter { $0.id == scope.id }.map(\.device), [.ssh(alias: "ukvps")])
        XCTAssertEqual(workspaces.filter { !$0.device.isThisMac }.count, 1, "no half splits off")
    }
}
