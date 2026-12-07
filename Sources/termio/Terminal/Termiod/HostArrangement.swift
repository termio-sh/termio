import Foundation
import TermioShared

/// A split group as this app wants a host to hold it: each leaf a session, by
/// the name or id the host knows it by.
indirect enum WantedTree: Equatable, Sendable {
    case session(String)
    case split(id: String, direction: String, ratio: Double, pinned: Bool,
               before: WantedTree, after: WantedTree)

    var sessions: [String] {
        switch self {
        case .session(let session): return [session]
        case let .split(_, _, _, _, before, after): return before.sessions + after.sessions
        }
    }

    /// The same tree with each leaf renamed by `rename`, or nil when a leaf has
    /// no new name.
    func renamed(_ rename: (String) -> String?) -> WantedTree? {
        switch self {
        case .session(let session):
            return rename(session).map(WantedTree.session)
        case let .split(id, direction, ratio, pinned, before, after):
            guard let before = before.renamed(rename), let after = after.renamed(rename) else { return nil }
            return .split(id: id, direction: direction, ratio: ratio, pinned: pinned,
                          before: before, after: after)
        }
    }
}

/// A session as a push names it: the daemon id its row recorded, and its name.
struct ArrangedLeaf: Equatable, Sendable {
    let id: String?
    let name: String

    /// Resolves a leaf key to a live session's id. A name two live sessions
    /// share names neither, and then a recorded id is no better: it was
    /// recorded by that same name. A name never stands for another session's id.
    static func resolver(
        _ leaves: [String: ArrangedLeaf], live: [Termiod.SessionInformation]
    ) -> (String) -> String? {
        let running = live.filter(\.alive)
        let ids = Set(running.map(\.id))
        var byName: [String: [String]] = [:]
        for session in running where !session.name.isEmpty { byName[session.name, default: []].append(session.id) }
        return { key in
            guard let leaf = leaves[key] else { return nil }
            let holders = byName[leaf.name] ?? []
            guard holders.count <= 1 else { return nil }
            // A recorded id that is not running is that session ended: never
            // stand another session in for it.
            if let id = leaf.id { return ids.contains(id) ? id : nil }
            // The session that has this name, before one whose id merely reads the same.
            if let holder = holders.first { return holder }
            return ids.contains(leaf.name) ? leaf.name : nil
        }
    }
}

/// One change to a host's arrangement.
enum ArrangeStep: Equatable, Sendable {
    /// `pane_move`: beside `anchor`, or into a group of its own when nil.
    case move(pane: String, anchor: String?)
    case arrange(group: String, root: Termiod.Arrangement, focused: String, zoomed: String?)
}

/// What it takes to make a host's groups match this app's split groups.
///
/// Only the groups this app holds are pushed: a session it shows alone is
/// taken out of any group the host has it in, and each split group is gathered
/// into the group of its first session and given its shape. Left as it is until
/// a later push: a group with a session the host does not show yet, one whose
/// panes the host has in different projects (gathering them would move a
/// session between projects), one whose host group holds a pane of a kind this
/// build does not know, and one whose host group this plan itself creates.
enum HostArrangement {
    struct Plan: Equatable {
        var steps: [ArrangeStep]
        /// Whether every wanted group could be planned.
        var complete: Bool
    }

    static func steps(wanted: [WantedTree], alone: [String], in view: Termiod.HostView) -> [ArrangeStep] {
        plan(wanted: wanted, alone: alone, in: view).steps
    }

    static func plan(wanted: [WantedTree], alone: [String], in view: Termiod.HostView) -> Plan {
        var model = Model(view)
        var steps: [ArrangeStep] = []
        var complete = true
        let alonePanes = Set(alone.compactMap { model.paneOf[$0] })
        for tree in wanted {
            let panes = tree.sessions.compactMap { model.paneOf[$0] }
            // Waiting on the host: a session it does not show yet, or a group
            // this plan created and the host has not named. A later push can do it.
            guard panes.count == tree.sessions.count, let anchor = panes.first,
                  let group = model.groupOf[anchor], !group.hasPrefix(Model.createdPrefix)
            else {
                complete = false
                continue
            }
            // Never pushed, by any later push either: two leaves for one pane, a
            // group across projects, or a host group with a pane this build
            // cannot name. Planned as done, so nothing retries it.
            guard Set(panes).count == panes.count, !model.opaque.contains(group),
                  Set(panes.compactMap { model.projectOf[$0] }).count == 1,
                  let root = tree.renamed({ model.paneOf[$0] }).map({ arrangement($0, model) })
            else { continue }
            // Panes this push says nothing about stay where they are: they may be
            // another client's group. The anchor leaves it instead, and the next
            // push gathers the rest once the host has named its new group.
            let foreign = (model.members[group] ?? []).filter { !panes.contains($0) }
            if !foreign.allSatisfy(alonePanes.contains) {
                steps.append(.move(pane: anchor, anchor: nil))
                model.moveAlone(anchor)
                complete = false
                continue
            }
            var moved = false
            for pane in foreign {
                steps.append(.move(pane: pane, anchor: nil))
                model.moveAlone(pane)
                moved = true
            }
            for pane in panes.dropFirst() where model.groupOf[pane] != group {
                steps.append(.move(pane: pane, anchor: anchor))
                model.move(pane, into: group)
                moved = true
            }
            guard moved || model.shape[group] != root else { continue }
            let focused = model.focused[group].flatMap { panes.contains($0) ? $0 : nil } ?? anchor
            let zoomed = model.zoomed[group].flatMap { $0 == focused ? $0 : nil }
            steps.append(.arrange(group: group, root: root, focused: focused, zoomed: zoomed))
            model.shape[group] = root
        }
        for session in alone {
            guard let pane = model.paneOf[session], let group = model.groupOf[pane],
                  (model.members[group]?.count ?? 0) > 1
            else { continue }
            steps.append(.move(pane: pane, anchor: nil))
            model.moveAlone(pane)
        }
        return Plan(steps: steps, complete: complete)
    }

    private static func arrangement(_ tree: WantedTree, _ model: Model) -> Termiod.Arrangement {
        switch tree {
        case .session(let pane):
            return .pane(id: pane, kind: model.kindOf[pane] ?? "terminal", session: model.sessionOf[pane])
        case let .split(id, direction, ratio, pinned, before, after):
            return .split(id: id, direction: direction, ratio: ratio, pinned: pinned,
                          before: arrangement(before, model), after: arrangement(after, model))
        }
    }

    /// The host's groups as the steps change them.
    private struct Model {
        static let createdPrefix = "new:"
        var paneOf: [String: String] = [:]
        var kindOf: [String: String] = [:]
        var sessionOf: [String: String] = [:]
        /// The project each pane's group is in, or "" for a loose one. Moves
        /// never change it: the planner only gathers panes from one project.
        var projectOf: [String: String] = [:]
        var groupOf: [String: String] = [:]
        var members: [String: [String]] = [:]
        var focused: [String: String] = [:]
        var zoomed: [String: String] = [:]
        /// Each group's shape, or nil once a step has changed it or when it
        /// holds a node this build cannot name.
        var shape: [String: Termiod.Arrangement] = [:]
        /// Groups holding a node this build cannot name. An arrangement of one
        /// would leave that node out, which the host refuses.
        var opaque: Set<String> = []
        var created = 0

        init(_ view: Termiod.HostView) {
            let homes = view.projects.flatMap { project in project.groups.map { ($0, project.id) } }
                + view.loose.map { ($0, "") }
            for (group, project) in homes {
                var panes: [String] = []
                let shape = Self.walk(group.root, into: &panes, model: &self)
                for pane in panes {
                    groupOf[pane] = group.id
                    projectOf[pane] = project
                }
                members[group.id] = panes
                focused[group.id] = group.focused
                zoomed[group.id] = group.zoomed
                self.shape[group.id] = shape
                if shape == nil { opaque.insert(group.id) }
            }
        }

        private static func walk(_ node: Termiod.HostView.Node, into panes: inout [String],
                                 model: inout Model) -> Termiod.Arrangement? {
            switch node {
            case .pane(let pane):
                panes.append(pane.id)
                model.kindOf[pane.id] = pane.kind
                if let session = pane.session {
                    model.paneOf[session] = pane.id
                    model.sessionOf[pane.id] = session
                }
                return .pane(id: pane.id, kind: pane.kind, session: pane.session)
            case .split(let split):
                let before = walk(split.before, into: &panes, model: &model)
                let after = walk(split.after, into: &panes, model: &model)
                guard let before, let after else { return nil }
                return .split(id: split.id, direction: split.direction, ratio: split.ratio,
                              pinned: split.pinned, before: before, after: after)
            case .unknown:
                return nil
            }
        }

        mutating func move(_ pane: String, into group: String) {
            leave(pane)
            groupOf[pane] = group
            members[group, default: []].append(pane)
            focused[group] = pane
            shape[group] = nil
        }

        mutating func moveAlone(_ pane: String) {
            leave(pane)
            created += 1
            let group = "\(Self.createdPrefix)\(created)"
            groupOf[pane] = group
            members[group] = [pane]
            focused[group] = pane
            shape[group] = .pane(id: pane, kind: kindOf[pane] ?? "terminal", session: sessionOf[pane])
        }

        private mutating func leave(_ pane: String) {
            guard let group = groupOf[pane] else { return }
            var remaining = members[group] ?? []
            remaining.removeAll { $0 == pane }
            if remaining.isEmpty {
                members[group] = nil
                focused[group] = nil
                zoomed[group] = nil
                shape[group] = nil
                return
            }
            members[group] = remaining
            if focused[group] == pane { focused[group] = remaining.first }
            if zoomed[group] == pane { zoomed[group] = nil }
            shape[group] = nil
        }
    }
}
