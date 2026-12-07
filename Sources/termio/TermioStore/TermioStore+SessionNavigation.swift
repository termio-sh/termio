import Foundation

/// One block of the Session menu's roster: the rows under a single header.
struct SessionGroup {
    /// Which tier of the sidebar this block comes from. The menu draws a divider
    /// wherever the tier changes, so a host's loose sessions and its projects read
    /// apart the way they do in the column.
    enum Tier {
        case loose, project
    }

    /// The project's name, or `nil` for a host's loose sessions.
    let project: String?
    /// The machine the block is on, as its sidebar section names it.
    let host: String
    let tier: Tier
    let sessions: [Session]

    /// The block's header. The host is named on a loose block always, and on a
    /// project only when `namesHost` is set: with one machine it says nothing.
    func header(namesHost: Bool) -> String {
        guard let project else { return host }
        return namesHost ? "\(host) — \(project)" : project
    }
}

/// Menu-bar session navigation: the Session menu's live roster and the ⌘⇧]/⌘⇧[
/// cycling verbs. Both read the same flattened order, so the menu's list and
/// what "next" means always agree.
extension TermioStore {
    /// Every session in the app, grouped the way the sidebar groups it: for each
    /// host, its loose sessions, then its projects in sidebar order. Blocks with
    /// no sessions are skipped — the menu is a jump list, not a browser.
    var sidebarSessionGroups: [SessionGroup] {
        var groups: [SessionGroup] = []
        for workspace in orderedWorkspaces {
            let host = workspace.device.displayName
            if !workspace.looseSessions.isEmpty {
                groups.append(SessionGroup(project: nil, host: host, tier: .loose,
                                           sessions: workspace.looseSessions))
            }
            for project in projects(inWorkspace: workspace.id) where !project.sessions.isEmpty {
                groups.append(SessionGroup(project: project.name, host: host, tier: .project,
                                           sessions: project.sessions))
            }
        }
        return groups
    }

    /// Selects the session `offset` steps away in the flattened sidebar order,
    /// wrapping at both ends — tab cycling for sessions. With nothing selected
    /// (the welcome page) it lands on the first/last session instead.
    func selectAdjacentSession(_ offset: Int) {
        let sessions = sidebarSessionGroups.flatMap(\.sessions)
        guard !sessions.isEmpty else { return }
        let target: Session?
        if let current = selectedSessionID,
           let index = sessions.firstIndex(where: { $0.id == current }) {
            let count = sessions.count
            target = sessions[((index + offset) % count + count) % count]
        } else {
            target = offset >= 0 ? sessions.first : sessions.last
        }
        guard let target, target.id != selectedSessionID else { return }
        selectedSessionID = target.id
        markSeen(target.id)
    }
}
