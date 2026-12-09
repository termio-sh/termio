import AppKit
import Foundation
import SwiftUI

/// Where a session sits in the tree: inside a project's roster, or inside a
/// workspace's own loose list.
///
/// Indices go stale the moment anything is inserted or removed — resolve a slot
/// immediately before using it, never across a mutation.
enum SessionSlot: Hashable {
    case project(project: Int, session: Int)
    case loose(workspace: Int, session: Int)

    /// The session's index inside whichever array holds it. The sidebar's reorder
    /// and the split-pane insert both need it without caring which array it is.
    var sessionIndex: Int {
        switch self {
        case .project(_, let session), .loose(_, let session):
            return session
        }
    }

    /// The same slot pointing at a different row of the same array.
    func atSession(_ index: Int) -> SessionSlot {
        switch self {
        case .project(let owner, _): return .project(project: owner, session: index)
        case .loose(let owner, _): return .loose(workspace: owner, session: index)
        }
    }

    /// Whether two slots address the same array — the test behind "can these two
    /// rows be reordered against each other".
    func sharesRoster(with other: SessionSlot) -> Bool {
        switch (self, other) {
        case let (.project(a, _), .project(b, _)): return a == b
        case let (.loose(a, _), .loose(b, _)): return a == b
        default: return false
        }
    }
}

/// Every session's slot, keyed by id, so `locate(_:)` is one dictionary read
/// instead of a walk of the whole tree.
///
/// The sidebar asks where a session lives several times per row per render —
/// the title, the right-click menu, the tombstone check. A walk made that cost
/// rows × sessions.
///
/// Precedence matches the walk it replaces: a workspace's loose sessions, then
/// the projects, first match wins. A value type holding no reference to the
/// store, so its agreement with the walk is testable on its own — see
/// `SessionSlotIndexTests`.
struct SessionSlotIndex {
    private var slots: [Session.ID: SessionSlot] = [:]

    init() {}

    init(workspaces: [Workspace], projects: [Project]) {
        for (w, workspace) in workspaces.enumerated() {
            for (s, session) in workspace.looseSessions.enumerated() where slots[session.id] == nil {
                slots[session.id] = .loose(workspace: w, session: s)
            }
        }
        for (p, project) in projects.enumerated() {
            for (s, session) in project.sessions.enumerated() where slots[session.id] == nil {
                slots[session.id] = .project(project: p, session: s)
            }
        }
    }

    subscript(id: Session.ID) -> SessionSlot? { slots[id] }

    /// The ids the tree holds. Callers that want the live set (the runtime map's
    /// reconcile) read this rather than flattening `allSessions`, which would copy
    /// every session to answer a question about ids.
    var sessionIDs: Dictionary<Session.ID, SessionSlot>.Keys { slots.keys }
}

extension TermioStore {
    // MARK: - Reading the roster

    /// Every session in the tree: each workspace's loose sessions, plus every
    /// project's own. The order is the one the sidebar draws, workspace by
    /// workspace, so a caller that flattens it gets something stable.
    var allSessions: [Session] {
        var sessions: [Session] = []
        for workspace in workspaces {
            sessions.append(contentsOf: workspace.looseSessions)
        }
        for project in projects { sessions.append(contentsOf: project.sessions) }
        return sessions
    }

    /// Where `id` lives, or `nil` when nothing holds it. Read straight out of
    /// `sessionSlots`, which every change to the tree rebuilds before anything
    /// else runs, so the slot this returns is the one the last mutation produced.
    func locate(_ id: Session.ID) -> SessionSlot? {
        sessionSlots[id]
    }

    subscript(slot: SessionSlot) -> Session {
        get {
            switch slot {
            case let .project(p, s): return projects[p].sessions[s]
            case let .loose(w, s): return workspaces[w].looseSessions[s]
            }
        }
        set {
            switch slot {
            case let .project(p, s): projects[p].sessions[s] = newValue
            case let .loose(w, s): workspaces[w].looseSessions[s] = newValue
            }
        }
    }

    /// The array the slot indexes — the session's siblings, itself included.
    func roster(at slot: SessionSlot) -> [Session] {
        switch slot {
        case let .project(p, _): return projects[p].sessions
        case let .loose(w, _): return workspaces[w].looseSessions
        }
    }

    func setRoster(_ sessions: [Session], at slot: SessionSlot) {
        switch slot {
        case let .project(p, _): projects[p].sessions = sessions
        case let .loose(w, _): workspaces[w].looseSessions = sessions
        }
    }

    /// Edits a session in place wherever it lives. The one write path for
    /// "change this session", so no caller has to know which array holds it.
    func updateSession(_ id: Session.ID, deferredPersist: Bool = false, _ edit: (inout Session) -> Void) {
        guard let slot = locate(id) else { return }
        var session = self[slot]
        edit(&session)
        guard session != self[slot] else { return }
        if deferredPersist { deferNextTreePersist = true }
        self[slot] = session
        deferNextTreePersist = false
    }

    @discardableResult
    func removeSession(at slot: SessionSlot) -> Session {
        switch slot {
        case let .project(p, s): return projects[p].sessions.remove(at: s)
        case let .loose(w, s): return workspaces[w].looseSessions.remove(at: s)
        }
    }

    func insertSession(_ session: Session, at slot: SessionSlot) {
        switch slot {
        case let .project(p, s): projects[p].sessions.insert(session, at: s)
        case let .loose(w, s): workspaces[w].looseSessions.insert(session, at: s)
        }
    }

    /// Whether the session is one of a workspace's loose sessions. A loose session
    /// owns its own cwd, follows a `cd` in its sidebar label, and respawns where it
    /// was left; a project's session does none of that, because its place is the
    /// project.
    func isLooseTerminal(_ id: Session.ID) -> Bool {
        if case .loose? = locate(id) { return true }
        return false
    }

    /// The workspace a session belongs to: the one that owns it directly for a
    /// loose session, its project's owner otherwise.
    func workspace(for sessionID: Session.ID) -> Workspace? {
        guard let slot = locate(sessionID) else { return nil }
        switch slot {
        case let .loose(w, _): return workspaces[w]
        case let .project(p, _):
            let owner = projects[p].workspaceID
            return workspaces.first { $0.id == owner }
        }
    }

    // MARK: - The machine the selection is on

    /// The workspace of the machine the selection is on. Falls back to this Mac
    /// when the stored id names a workspace that is gone.
    var currentWorkspace: Workspace {
        workspaces.first { $0.id == currentWorkspaceID } ?? workspaceForThisMac
    }

    /// Whether the sidebar shows more than one machine, so a label that names a
    /// project also has to say which machine it is on.
    var hasMultipleWorkspaces: Bool { workspaces.count > 1 }

    /// This Mac's workspace, where everything that runs here is filed.
    /// `TermioStore.reconcileWorkspaces` guarantees there is one.
    var workspaceForThisMac: Workspace {
        workspaces.first { $0.device.isThisMac } ?? workspaces.first ?? Workspace(name: Workspace.defaultName)
    }

    /// The machines in the order the sidebar draws them: This Mac first, then
    /// each other machine by name.
    var orderedWorkspaces: [Workspace] {
        workspaces.filter(\.device.isThisMac)
            + workspaces.filter { !$0.device.isThisMac }
                .sorted { ($0.deviceAlias ?? "").localizedStandardCompare($1.deviceAlias ?? "") == .orderedAscending }
    }

    // MARK: - The machine a project is on

    /// The workspace a project is filed under, or `nil` for a project whose owner
    /// is gone. `TermioStore.reconcileWorkspaces` files every orphan under a real
    /// workspace on load, so this answers for everything in the tree.
    func workspace(owning project: Project) -> Workspace? {
        workspaces.first { $0.id == project.workspaceID }
    }

    /// The machine a project's checkout lives on: the machine of the workspace
    /// that owns it. A checkout records none of its own — a workspace belongs to
    /// exactly one machine and everything filed under it is on that machine — so
    /// this is the only reading of the question.
    ///
    /// `nil` means the owning workspace is missing and the machine is genuinely
    /// unknown. Do not read that as this Mac: this is the gate on touching local
    /// disk, and answering "here" for a checkout that may be on a box is how the
    /// wrong machine's files get read.
    func device(of project: Project) -> WorkspaceDevice? {
        workspace(owning: project)?.device
    }

    /// Whether a project's checkout is on another machine, so nothing may read its
    /// `path` off this Mac's disk. An unknown machine counts as another one, which
    /// is the safe direction for a gate.
    func isOnAnotherDevice(_ project: Project) -> Bool {
        device(of: project) != .thisMac
    }

    enum RemoteCheckoutReading: Equatable {
        case recorded(String)
        case workspacePath(String)

        var path: String {
            switch self {
            case .recorded(let path), .workspacePath(let path): path
            }
        }
    }

    /// Where a project's files sit on `device`: the checkout recorded for that
    /// machine, or — when the project is filed under an as-yet-unidentified
    /// workspace on it — the project's own `path`.
    ///
    /// The second reading is what keeps a machine that re-mints its `host_id` from
    /// orphaning every repo on it. A checkout is keyed by the identity that
    /// answered when it was recorded; a box that comes back with a different one
    /// (a reboot that wiped a pre-0.48 `host.id`, which lived in the runtime dir)
    /// no longer matches its own key, and the repo reads as "not on that machine
    /// yet" while sitting right there. A workspace states the same fact more
    /// durably only until the workspace has identified a device. An alias can be
    /// repointed, and an identity change cannot distinguish that from the same
    /// box returning, so the soft reading is valid only before that fact exists.
    func remoteCheckoutReading(for project: Project, on device: KnownDevice) -> RemoteCheckoutReading? {
        guard let alias = device.alias else { return nil }
        if let recorded = project.remoteCheckout(device: device.deviceID, alias: alias) {
            return .recorded(recorded)
        }
        guard let workspace = workspace(owning: project),
              workspace.deviceAlias == alias,
              workspace.deviceID == nil
        else { return nil }
        return .workspacePath(project.path)
    }

    func remoteCheckout(for project: Project, on device: KnownDevice) -> String? {
        remoteCheckoutReading(for: project, on: device)?.path
    }

    /// The project that already *is* the directory `path` on that machine — what
    /// "opening the same folder twice reopens the row you have" asks.
    ///
    /// The machine comes from the owning workspace, which is also what makes the
    /// match by device identity work: a box reached by a second alias tomorrow
    /// still resolves to the row that is already there.
    func checkout(at path: String, on alias: String, device deviceID: String?) -> Project? {
        projects.first { project in
            project.path == path
                && workspace(owning: project)?.isOn(alias: alias, device: deviceID) == true
        }
    }

    /// Where a checkout on `alias` is filed: that machine's workspace, created on
    /// first use. A checkout takes its machine from its workspace, so filing one
    /// that lives on a box anywhere else would let the panes read this Mac's disk
    /// for a directory that is over there.
    func workspace(forDevice alias: String, deviceID: String? = nil) -> Workspace.ID {
        deviceWorkspace(for: alias, deviceID: deviceID)
    }

    /// Follows a session onto its machine. Called from the selection's `didSet`,
    /// so it must not move the selection back.
    func enterWorkspace(of id: Session.ID) {
        guard let workspace = workspace(for: id), workspace.id != currentWorkspaceID else { return }
        currentWorkspaceID = workspace.id
        settings.currentWorkspaceID = workspace.id
    }

    /// The host a window's sidebar shows: the host of the tab that window shows, so a sidebar
    /// never names one machine beside another machine's terminal — in any window, not only the
    /// active one. With no tab, the host the switcher picked for that window, else This Mac.
    func shownHost(selection: Session.ID?, emptyHost: Workspace.ID?) -> Workspace {
        if let id = selection, let host = workspace(for: id) { return host }
        if let id = emptyHost, let host = workspaces.first(where: { $0.id == id }) { return host }
        return workspaceForThisMac
    }

    /// The host switcher's verb: selects the tab last left on `id`, else its first, and the
    /// sidebar follows. A host with no tabs is shown with nothing selected, so its projects
    /// stay reachable — to open a tab in, or to remove — even while the box is offline.
    func switchHost(to id: Workspace.ID, in window: WindowContext) {
        guard workspaces.contains(where: { $0.id == id }) else { return }
        // The host already on screen: keep the tab that is there.
        if let current = selectedSessionID, workspace(for: current)?.id == id { return }
        let tabs = sessions(inWorkspace: id)
        if let last = lastHostSelection[id], tabs.contains(where: { $0.id == last }) {
            window.emptyHostID = nil
            selectedSessionID = last
        } else if let first = tabs.first {
            window.emptyHostID = nil
            selectedSessionID = first.id
        } else {
            window.emptyHostID = id
            // The hidden cards stay mounted, so a file editor in one could keep taking keys.
            // The window that shows this host, not the key one: from the palette that is
            // the palette's panel, or no window at all while the panel closes.
            MainWindowController.all.first { $0.context === window }?.window.makeFirstResponder(nil)
            selectedSessionID = nil
            enterHostWithoutTab(id)
        }
    }

    /// With nothing selected, makes `id` (else This Mac) the machine the verbs and the device
    /// context land on. Runs after the selection's reset, which hands both to This Mac.
    func enterHostWithoutTab(_ id: Workspace.ID?) {
        let host = id.flatMap { id in workspaces.first { $0.id == id } } ?? workspaceForThisMac
        currentWorkspaceID = host.id
        settings.currentWorkspaceID = host.id
        enterDevice(alias: host.deviceAlias)
    }

    /// Whether a tab on host `id` is blocked on the person. The switcher marks such a host,
    /// so a tab that needs you is never hidden behind the machine you are not looking at.
    func hostNeedsYou(_ id: Workspace.ID) -> Bool {
        // Unsorted on purpose: the switcher asks this for every host on every render.
        let loose = workspaces.first { $0.id == id }?.looseSessions ?? []
        if loose.contains(where: { status(for: $0.id) == .needsAttention }) { return true }
        return projects.contains { project in
            project.workspaceID == id && project.sessions.contains { status(for: $0.id) == .needsAttention }
        }
    }

    /// Every session filed under one workspace, in sidebar order.
    func sessions(inWorkspace id: Workspace.ID) -> [Session] {
        guard let workspace = workspaces.first(where: { $0.id == id }) else { return [] }
        return workspace.looseSessions + projects(inWorkspace: id).flatMap(\.sessions)
    }

    /// The workspace's projects in sidebar display order: pinned first, then the
    /// stored order, which is the order they were added in until a drag moves one
    /// (`moveProject`). On a host with a view, the host's order (`orderRows`).
    func projects(inWorkspace id: Workspace.ID) -> [Project] {
        Self.sidebarArrangement(projects, inWorkspace: id)
    }

    static func sidebarArrangement(_ projects: [Project], inWorkspace id: Workspace.ID) -> [Project] {
        let mine = projects.filter { $0.workspaceID == id }
        return mine.filter(\.pinned) + mine.filter { !$0.pinned }
    }

    /// Every project, machine by machine, in the order the sidebar draws them.
    var orderedProjects: [Project] { orderedWorkspaces.flatMap { projects(inWorkspace: $0.id) } }

    /// Closes every loose session of one host — its section menu's "Close Loose
    /// Tabs". Each session tears down the way Close Session does, so a
    /// termiod-backed one is killed in its daemon rather than detached.
    func closeLooseSessions(inWorkspace id: Workspace.ID) {
        guard let workspace = workspaces.first(where: { $0.id == id }) else { return }
        for session in workspace.looseSessions { closeSession(session.id) }
    }

    // MARK: - The machine's own workspace

    /// The workspace for `alias`, created on first use. Matched by alias, so two
    /// sessions on the same box always land together. The `termiod` CLI and the
    /// phone start sessions on a machine without saying where they belong, and
    /// those sessions have to be reachable somewhere.
    @discardableResult
    func deviceWorkspace(for alias: String, deviceID: String? = nil) -> Workspace.ID {
        if let index = workspaces.firstIndex(where: { $0.deviceAlias == alias }) {
            if let deviceID, workspaces[index].deviceID == nil { workspaces[index].deviceID = deviceID }
            return workspaces[index].id
        }
        let workspace = Workspace(name: alias, deviceAlias: alias, deviceID: deviceID)
        workspaces.append(workspace)
        return workspace.id
    }

    /// Guarantees every loaded tree has This Mac, files orphan projects under it,
    /// keeps one workspace per `(device, deviceID)`, and moves plain-SSH loose
    /// shells onto This Mac. Idempotent.
    nonisolated static func reconcileWorkspaces(
        _ workspaces: [Workspace], projects: [Project]
    ) -> (workspaces: [Workspace], projects: [Project]) {
        var result: [Workspace] = []
        var renamed: [Workspace.ID: Workspace.ID] = [:]
        for workspace in workspaces {
            let keeper = result.firstIndex { kept in
                kept.device == workspace.device
                    && (kept.deviceID == nil || workspace.deviceID == nil || kept.deviceID == workspace.deviceID)
            }
            guard let keeper else {
                result.append(workspace)
                continue
            }
            result[keeper].looseSessions.append(contentsOf: workspace.looseSessions)
            if result[keeper].deviceID == nil { result[keeper].deviceID = workspace.deviceID }
            renamed[workspace.id] = result[keeper].id
        }
        if !result.contains(where: { $0.device.isThisMac }) {
            result.insert(Workspace(name: Workspace.defaultName), at: 0)
        }
        func isPlainSSH(_ session: Session) -> Bool {
            session.sshHost != nil && session.termiodRemoteHost == nil
        }
        if let local = result.firstIndex(where: { $0.device.isThisMac }) {
            for index in result.indices where !result[index].device.isThisMac {
                let shells = result[index].looseSessions.filter(isPlainSSH)
                guard !shells.isEmpty else { continue }
                result[index].looseSessions.removeAll(where: isPlainSSH)
                result[local].looseSessions.append(contentsOf: shells)
            }
        }
        let fallbackID = (result.first { $0.device.isThisMac } ?? result[0]).id
        let known = Set(result.map(\.id))
        let reconciledProjects = projects.map { project -> Project in
            var project = project
            if let owner = renamed[project.workspaceID] {
                project.workspaceID = owner
            } else if !known.contains(project.workspaceID) {
                project.workspaceID = fallbackID
            }
            return project
        }
        return (result, reconciledProjects)
    }
}
