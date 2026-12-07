import TermioShared
import XCTest
@testable import termio

/// What the phone is told about where a checkout lives.
///
/// The roster used to be every workspace's projects poured into one list, so a
/// checkout on a Linux box and one on this Mac reached the phone looking
/// identical. Each container now names its workspace and that workspace's
/// machine — the middle two levels of Device → Workspace → Project → Session,
/// which the flat list had been dropping.
@MainActor
final class CompanionRosterWorkspaceTests: XCTestCase {
    private func makeStore(workspaces: [Workspace], projects: [Project]) -> TermioStore {
        let defaults = UserDefaults(suiteName: "companion-roster-\(UUID().uuidString)")
            ?? UserDefaults.standard
        return TermioStore(
            workspaces: workspaces, projects: projects,
            settings: AppSettings(defaults: defaults))
    }

    private func project(_ name: String, in workspace: Workspace) -> Project {
        Project(
            workspaceID: workspace.id, name: name, path: "/tmp/\(name)",
            branch: "main", sessions: [])
    }

    func testEveryContainerNamesItsWorkspaceAndMachine() {
        let home = Workspace(name: "Sessions", looseSessions: [Session(title: "Terminal 1")])
        let box = Workspace(name: "ukvps", deviceAlias: "ukvps")
        let store = makeStore(
            workspaces: [home, box],
            projects: [project("termio", in: home), project("api", in: box)])

        let roster = store.companionRoster()

        XCTAssertEqual(
            roster.projects.map { [$0.name, $0.workspaceName, $0.deviceAlias ?? "—"] },
            [
                ["Terminals", "This Mac", "—"],
                ["termio", "This Mac", "—"],
                ["api", "ukvps", "ukvps"],
            ],
            "containers ride in machine order, each named for its machine"
        )
        XCTAssertEqual(
            roster.projects.map(\.workspaceID),
            [home.id.uuidString, home.id.uuidString, box.id.uuidString])
    }

    /// The Mac keeps one loose list; the wire still carries the two sections the
    /// phone draws, split by what each session runs, and named for the machine.
    func testLooseSessionsSplitIntoTheTwoWireSections() {
        let shell = Session(title: "Terminal 1")
        let agent = Session(title: "Codex", agent: .codex)
        let work = Workspace(name: "Work", looseSessions: [shell, agent])
        let store = makeStore(workspaces: [work, Workspace(name: "Personal")], projects: [])

        let roster = store.companionRoster()

        XCTAssertEqual(roster.projects.map(\.name), ["Terminals", "Chats"])
        XCTAssertEqual(roster.projects.map(\.workspaceName), ["This Mac", "This Mac"])
        XCTAssertEqual(roster.projects.map { $0.sessions.map(\.id) },
                       [[shell.id.uuidString], [agent.id.uuidString]])
    }

    /// A folder that is not a repo has no branch, and the sidebar's "—" is a glyph
    /// it draws in an empty column — never a branch name to hand another app.
    func testANonRepoReportsNoBranch() {
        let home = Workspace(name: "Sessions")
        var folder = project("notes", in: home)
        folder.branch = "—"
        let store = makeStore(workspaces: [home], projects: [folder])

        XCTAssertEqual(store.companionRoster().projects.first?.branch, "")
    }
}
