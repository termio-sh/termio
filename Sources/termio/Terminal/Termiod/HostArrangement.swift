import Foundation
import TermioShared

/// A split group as this app wants a host to hold it: each leaf a session, by
/// the name or id the host knows it by.
indirect enum WantedTree: Equatable {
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

/// One change to a host's arrangement.
enum ArrangeStep: Equatable {
    /// `pane_move`: beside `anchor`, or into a group of its own when nil.
    case move(pane: String, anchor: String?)
    case arrange(group: String, root: Termiod.Arrangement, focused: String, zoomed: String?)
}

/// What it takes to make a host's groups match this app's split groups.
///
/// Only the groups this app holds are pushed: a session it shows alone is
/// taken out of any group the host has it in, and each split group is gathered
/// into the group of its first session and given its shape. A session the
/// host does not show yet, or a group holding a pane of a kind this build does
/// not know, is left as it is until the next push.
enum HostArrangement {
    static func steps(wanted: [WantedTree], alone: [String], in view: Termiod.HostView) -> [ArrangeStep] {
        var model = Model(view)
        var steps: [ArrangeStep] = []
        for tree in wanted {
            let panes = tree.sessions.compactMap { model.paneOf[$0] }
            guard panes.count == tree.sessions.count, let anchor = panes.first,
                  let group = model.groupOf[anchor], !model.opaque.contains(group),
                  let root = tree.renamed({ model.paneOf[$0] }).map(arrangement)
            else { continue }
            var moved = false
            for pane in panes.dropFirst() where model.groupOf[pane] != group {
                steps.append(.move(pane: pane, anchor: anchor))
                model.move(pane, into: group)
                moved = true
            }
            for pane in model.members[group] ?? [] where !panes.contains(pane) {
                steps.append(.move(pane: pane, anchor: nil))
                model.moveAlone(pane)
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
        return steps
    }

    private static func arrangement(_ tree: WantedTree) -> Termiod.Arrangement {
        switch tree {
        case .session(let pane):
            return .pane(pane)
        case let .split(id, direction, ratio, pinned, before, after):
            return .split(id: id, direction: direction, ratio: ratio, pinned: pinned,
                          before: arrangement(before), after: arrangement(after))
        }
    }

    /// The host's groups as the steps change them.
    private struct Model {
        var paneOf: [String: String] = [:]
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
            for group in view.projects.flatMap(\.groups) + view.loose {
                var panes: [String] = []
                let shape = Self.walk(group.root, into: &panes, paneOf: &paneOf)
                for pane in panes { groupOf[pane] = group.id }
                members[group.id] = panes
                focused[group.id] = group.focused
                zoomed[group.id] = group.zoomed
                self.shape[group.id] = shape
                if shape == nil { opaque.insert(group.id) }
            }
        }

        private static func walk(_ node: Termiod.HostView.Node, into panes: inout [String],
                                 paneOf: inout [String: String]) -> Termiod.Arrangement? {
            switch node {
            case .pane(let pane):
                panes.append(pane.id)
                if let session = pane.session { paneOf[session] = pane.id }
                return .pane(pane.id)
            case .split(let split):
                let before = walk(split.before, into: &panes, paneOf: &paneOf)
                let after = walk(split.after, into: &panes, paneOf: &paneOf)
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
            let group = "new:\(created)"
            groupOf[pane] = group
            members[group] = [pane]
            focused[group] = pane
            shape[group] = .pane(pane)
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
