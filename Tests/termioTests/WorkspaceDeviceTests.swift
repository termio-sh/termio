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

    /// Two workspaces on one box fold into the first. Its projects stay, and a
    /// session the CLI or the phone starts over there lands in the same section.
    func testTwoWorkspacesOnOneBoxBecomeOne() {
        let named = Workspace(name: "Work", deviceAlias: "ukvps")
        let fallback = Workspace(name: "ukvps", deviceAlias: "ukvps")
        let checkout = Project(
            workspaceID: named.id, name: "api", path: "/srv/api", branch: "—", sessions: [])

        let (workspaces, projects) = TermioStore.reconcileWorkspaces(
            [named, fallback], projects: [checkout])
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

    func testAPlainSSHShellLeavesItsWorkspaceWhereItIs() {
        var shell = Session(title: "oracal")
        shell.sshHost = "oracal"
        let scope = Workspace(name: "Sessions", looseSessions: [shell])

        let (workspaces, _) = TermioStore.reconcileWorkspaces([scope], projects: [])
        XCTAssertEqual(workspaces.count, 1, "and no half splits off for the box")
        XCTAssertEqual(workspaces[0].device, .thisMac, "the scope the user named stays theirs")
        XCTAssertEqual(workspaces[0].looseSessions.count, 1)
    }

    func testAPlainSSHShellLeavesAMachinesWorkspaceWhereItIs() {
        var shell = Session(title: "SSH Shell")
        shell.sshHost = "ukvps"
        let scope = Workspace(name: "ukvps", looseSessions: [shell], deviceAlias: "ukvps")

        let (workspaces, _) = TermioStore.reconcileWorkspaces([scope], projects: [])
        XCTAssertEqual(workspaces.filter { $0.id == scope.id }.map(\.device), [.ssh(alias: "ukvps")])
        XCTAssertEqual(workspaces.filter { !$0.device.isThisMac }.count, 1, "no half splits off")
    }
}
