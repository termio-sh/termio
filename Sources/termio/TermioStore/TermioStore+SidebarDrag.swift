import AppKit
import Foundation
import SwiftUI

/// The sidebar-only state of a session row drag (`TermioStore.sidebarDrag`). The sidebar's
/// views observe it beside the store; nothing else in the window does.
@MainActor
final class SidebarDragState: ObservableObject {
    @Published var rowDrop: TermioStore.SessionRowDrop?
    @Published var groupTarget: Session.ID?
    @Published var arming: Session.ID?
    @Published var settling: Session.ID?
    /// The dragged row has rested on its own slot: the floating copy snaps into it, the
    /// answer to a hold that has no other row to group with.
    @Published var snapped = false
    /// The group target came from a gap opened between two of its rows, not from a hold:
    /// the row joins where the gap is, and the floating copy follows the pointer rather
    /// than stacking onto a row.
    @Published var joinsInPlace = false
    /// The project whose section is being dragged, and the gap it would land in.
    @Published var movingProject: Project.ID?
    @Published var projectDrop: TermioStore.ProjectDrop?
    /// What the section in your hand looked like when it was picked up, for the card the
    /// sidebar draws under the pointer (`SidebarDragOverlay`).
    @Published var liftedSection: LiftedSection?
    /// Where in the lifted card the pointer holds it, from the card's top. Set when the header
    /// lifts and kept through the settle; not published, because the card redraws every frame.
    var liftedGrab: CGFloat?
    /// The section just dropped, while its card eases into the slot it landed in. Its rows
    /// stay hidden until the card arrives, as Rex settles a dropped session.
    @Published var settlingProject: Project.ID?
    /// A section drag is running or just ended: the header's tap must not fold it.
    var suppressesHeaderTap = false

    struct LiftedSection {
        /// The header's frame in the window when the drag began.
        let header: CGRect
        /// The rows shown under the header, in order; none for a folded section.
        let rows: [Session.ID]
        /// The rows' content inset, which the header shares.
        let leading: CGFloat
    }
}

/// Where the sidebar's project sections are on screen, for a section drag to
/// find its gap. One per sidebar, so two windows never mix their frames. Not
/// observed: it changes on every scroll, and only the drop delegate reads it.
@MainActor
final class ProjectDropGeometry {
    /// Keyed by the header on screen, not the project: pinning moves a project's
    /// header between sections, and the old one may leave after the new one arrives.
    var headers: [UUID: (project: Project.ID, frame: CGRect)] = [:]
    var list: CGRect = .zero
    /// The projects the sidebar draws now, which a filter narrows. A header scrolled out of
    /// view has no frame but is still shown.
    var shown: Set<Project.ID> = []

    func frame(of project: Project.ID) -> CGRect? {
        headers.values.first { $0.project == project }?.frame
    }
}

extension TermioStore {
    /// `sessions` as the sidebar draws them: in the order a drop would leave them,
    /// while a dragged row is over one of them.
    func sidebarOrder(_ sessions: [Session]) -> [Session] {
        guard let moved = draggingSessionID, let drop = sessionRowDrop else { return sessions }
        return droppedOrder(sessions, moved: moved, drop: drop)
    }

    private func droppedOrder(_ sessions: [Session], moved: Session.ID, drop: SessionRowDrop) -> [Session] {
        droppedOrder(sessions, moved: moved, drop: drop, joining: sessionRowGroupTarget)
    }

    private func droppedOrder(_ sessions: [Session], moved: Session.ID, drop: SessionRowDrop,
                              joining target: Session.ID?) -> [Session] {
        var groups = splitGroups.map(\.leafIDs)
        // An armed group already counts the dragged row as the target's, as "Group with"
        // will: gathered as its old group's member, it would preview at that group's end.
        if let target {
            groups = groups.map { $0.filter { $0 != moved } }
            if let index = groups.firstIndex(where: { $0.contains(target) }) {
                groups[index].append(moved)
            } else {
                groups.append([target, moved])
            }
        }
        // A reorder carries the whole group the row stands for, as `reorderSession`
        // commits it; joining another group takes the row alone.
        let block = target == nil ? Set(splitGroups.first { $0.contains(moved) }?.leafIDs ?? []) : []
        let edge = atGroupEdge(drop)
        return committedRowDrop(sessions, moved: moved, beside: edge.row, insert: edge.insert,
                                groups: groups, block: block)
    }

    /// Moves the gap the dragged row would land in, animated so the rows between
    /// slide over rather than jump. Published only on a change: the drop delegate
    /// calls this at pointer rate.
    func previewSessionRowDrop(_ drop: SessionRowDrop) {
        cancelSessionGroupDwell()
        guard sessionRowDrop != drop else { return }
        withAnimation(Self.rowReflow) { sessionRowDrop = drop }
    }

    /// Over a row the dragged one cannot land beside, another project's: the
    /// rows close back up and any group lets go, so a release there leaves everything as it was.
    func withdrawSessionRowPreview() {
        cancelSessionGroupDwell()
        leaveOwnSlot()
        guard sessionRowDrop != nil else { return }
        withAnimation(Self.rowReflow) { sessionRowDrop = nil }
    }

    /// Opens the gap between two rows of a group the dragged row is not in: it joins the
    /// group right there, and the bracket grows around the gap. No hold, because the
    /// position already says which group and where.
    func previewSessionRowJoin(_ drop: SessionRowDrop, place: UUID) {
        sessionGroupDwell?.work.cancel()
        sessionGroupDwell = nil
        if sessionGroupArming != nil { sessionGroupArming = nil }
        guard !(sidebarDrag.joinsInPlace && sessionRowGroupTarget == drop.row && sessionRowDrop == drop)
        else { return }
        sessionGroupTargetPlace = place
        withAnimation(Self.rowReflow) {
            sessionRowGroupTarget = drop.row
            sidebarDrag.joinsInPlace = true
            sessionRowDrop = drop
        }
    }

    /// Starts the hold that groups the dragged session with `row`. Resting anywhere
    /// else cancels it, so a pointer passing through never groups. When it runs, the
    /// gap sits next to `row` on the side the drag came from and the bracket joins the
    /// two (`SidebarView.splitLinkMarks`): the drop's result is on screen before the drop.
    func beginSessionGroupDwell(on row: Session.ID, place: UUID) {
        // The same session shown twice: the hold follows the appearance under the pointer.
        if sessionRowGroupTarget == row {
            sessionGroupTargetPlace = place
            return
        }
        guard sessionGroupDwell?.row != row else { return }
        cancelSessionGroupDwell()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.sessionGroupDwell?.row == row else { return }
            self.sessionGroupDwell = nil
            self.sessionGroupArming = nil
            self.sessionGroupTargetPlace = place
            self.sidebarDrag.joinsInPlace = false
            // It joins on the side it came from: the gap is already there, so the target
            // holds still and nothing jumps past it.
            let side = self.sideOfDraggedRow(relativeTo: row)
            withAnimation(Self.rowReflow) {
                self.sessionRowGroupTarget = row
                self.sessionRowDrop = SessionRowDrop(row: row, insert: side)
            }
        }
        sessionGroupDwell = (row, place, work)
        sessionGroupArming = row
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.groupDwell, execute: work)
    }

    /// The pointer rests on the dragged row's own slot, where a release lands it as drawn.
    /// After the same hold a group takes, the floating copy snaps into the slot: a hold
    /// always gets an answer, and here the answer is "it lands here".
    func restOnOwnSlot() {
        guard sessionRowGroupTarget == nil, !sidebarDrag.snapped, slotRest == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.slotRest != nil else { return }
            self.slotRest = nil
            withAnimation(Self.rowReflow) { self.sidebarDrag.snapped = true }
        }
        slotRest = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.groupDwell, execute: work)
    }

    /// The pointer left the slot: the copy lets go and follows it again.
    func leaveOwnSlot() {
        slotRest?.cancel()
        slotRest = nil
        if sidebarDrag.snapped {
            withAnimation(Self.rowReflow) { sidebarDrag.snapped = false }
        }
    }

    /// Ends a hold. `keepingTarget` leaves one that already armed: once the gap has
    /// moved under the target, the pointer rests on the gap, and that is still the
    /// hold the user meant.
    func cancelSessionGroupDwell(keepingTarget: Bool = false) {
        sessionGroupDwell?.work.cancel()
        sessionGroupDwell = nil
        if sessionGroupArming != nil { sessionGroupArming = nil }
        if !keepingTarget, sessionRowGroupTarget != nil {
            sessionRowGroupTarget = nil
            sidebarDrag.joinsInPlace = false
        }
    }

    /// Commits a release over the sidebar's rows: the group it was held for, else
    /// the gap it was drawn in. A release on its own slot with neither is still a
    /// drop that succeeded, so the drag image does not slide back to where the row
    /// already is.
    /// A gap beside a split group's row, moved to the group's outer edge: the sidebar
    /// draws the group as one row, whichever member it shows, so above it means above
    /// its first member and below it means below its last.
    func atGroupEdge(_ drop: SessionRowDrop) -> SessionRowDrop {
        guard let group = splitGroups.first(where: { $0.contains(drop.row) }),
              let slot = locate(drop.row) else { return drop }
        let members = roster(at: slot).filter { group.contains($0.id) }
        guard let edge = drop.insert == .above ? members.first : members.last else { return drop }
        return SessionRowDrop(row: edge.id, insert: drop.insert)
    }

    func commitSessionRowDrop() -> Bool {
        let moved = resolveDraggedSession()
        let group = sessionRowGroupTarget
        let gap = sessionRowDrop
        endSessionRowDrag()
        guard let moved else { return false }
        if let group {
            groupSession(moved, with: group, slot: gap?.insert == .above ? .first : .second)
        } else if let gap {
            let edge = atGroupEdge(gap)
            reorderSession(moved, relativeTo: edge.row, insert: edge.insert)
        }
        // The sidebar's floating copy eases into the slot; the row shows when it lands.
        sessionRowSettling = moved
        return true
    }

    /// Clears every trace of a row drag. One transaction with the commit before
    /// it, so the rows the preview drew and the roster the drop wrote are the same
    /// frame, and nothing moves on release.
    func endSessionRowDrag() {
        strandedSessionDragCheck?.cancel()
        strandedSessionDragCheck = nil
        slotRest?.cancel()
        slotRest = nil
        sidebarDrag.snapped = false
        sidebarDrag.joinsInPlace = false
        sessionGroupDwell?.work.cancel()
        sessionGroupDwell = nil
        sessionGroupArming = nil
        sessionRowGroupTarget = nil
        sessionRowDrop = nil
        draggingSessionID = nil
    }

    /// Called each frame the sidebar draws a dragged row. A drag released where nothing
    /// takes it, outside the window say, calls no drop delegate and sends this window no
    /// mouse-moved event to clean up after it, so the row would stay hidden. Once the
    /// button has been up a beat with the drag still open, nothing is coming: end it.
    func noticeSessionDragFrame() {
        guard draggingSessionID != nil, strandedSessionDragCheck == nil,
              NSEvent.pressedMouseButtons & 1 == 0 else { return }
        let check = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.strandedSessionDragCheck = nil
            guard self.draggingSessionID != nil, NSEvent.pressedMouseButtons & 1 == 0 else { return }
            withAnimation(Self.rowReflow) { self.endSessionRowDrag() }
        }
        strandedSessionDragCheck = check
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: check)
    }

    /// The gap a dragged project section would land in: before `before`, or after
    /// the last section of its kind on its machine.
    struct ProjectDrop: Equatable {
        let before: Project.ID?
    }

    /// The machine's projects as the sidebar draws them: in the order a drop
    /// would leave them, while a section is dragged.
    func sidebarProjects(inWorkspace id: Workspace.ID) -> [Project] {
        guard let moved = sidebarDrag.movingProject, let drop = sidebarDrag.projectDrop,
              let order = projectsMoving(moved, before: drop.before) else { return projects(inWorkspace: id) }
        return Self.sidebarArrangement(order, inWorkspace: id)
    }

    func beginProjectDrag(_ id: Project.ID) {
        endSessionRowDrag()
        sidebarDrag.projectDrop = nil
        // A section picked up while the last one still settles: that one is home already.
        sidebarDrag.settlingProject = nil
        sidebarDrag.movingProject = id
    }

    /// Moves the gap to the slot nearest the lifted card's top edge, as Rex does. The pointer
    /// alone is not enough: it sits wherever the card was grabbed, so a tall card could cover
    /// most of the next section before the pointer reached that section's header.
    ///
    /// Each slot is measured as if the dragged section were out of the list: the sections
    /// below the gap are moved up by its height. So a slot stays where it is while the
    /// sections move around the gap, and the gap does not jump back and forth.
    func previewProjectDrop(cardTop: CGFloat, headers: ProjectDropGeometry, contentBottom: CGFloat) {
        guard let moved = sidebarDrag.movingProject,
              let project = projects.first(where: { $0.id == moved }) else { return }
        // A header the List scrolled away has no frame. The drag moves nothing on screen up
        // past the top, so the lifted one can only have gone below the bottom: every section
        // shown sits above its gap.
        let own = headers.frame(of: moved) ?? CGRect(x: 0, y: CGFloat.greatestFiniteMagnitude / 4, width: 0, height: 0)
        // Every header on screen, top to bottom: a section runs from its header to the next.
        let tops = headers.headers.values.map(\.frame.minY).sorted()
        func bottom(of frame: CGRect) -> CGFloat {
            tops.first { $0 > frame.minY + 0.5 } ?? max(contentBottom, frame.maxY)
        }
        let gapHeight = bottom(of: own) - own.minY
        let all = projects(inWorkspace: project.workspaceID)
        let peers = all.filter { $0.id != moved }
        // The section's own place is the slot under the shown section it sits under now. A
        // release there moves nothing, so a section a filter hides keeps its place too.
        let homeAbove = all.firstIndex { $0.id == moved }
            .flatMap { index in all[..<index].last { headers.shown.contains($0.id) }?.id }
        // (slot top with the dragged section out, the drop there: nil for its own place)
        var slots: [(top: CGFloat, drop: ProjectDrop?)] = []
        var lastShown: (id: Project.ID, bottom: CGFloat)?
        // The shown section just above a slot, whether or not it is scrolled into view.
        var above: Project.ID?
        func slot(_ top: CGFloat, before next: Project.ID?, under above: Project.ID?) {
            slots.append((top, above == homeAbove ? nil : ProjectDrop(before: next)))
        }
        for peer in peers {
            defer { if headers.shown.contains(peer.id) { above = peer.id } }
            guard let frame = headers.frame(of: peer.id) else { continue }
            let shift = frame.minY > own.minY ? gapHeight : 0
            slot(frame.minY - shift, before: peer.id, under: above)
            lastShown = (peer.id, bottom(of: frame) - shift)
        }
        guard let last = lastShown else { return }
        // After the last section on screen: before the next project, or at the end.
        let index = peers.firstIndex { $0.id == last.id } ?? peers.endIndex
        slot(last.bottom, before: peers.dropFirst(index + 1).first?.id, under: last.id)
        guard let nearest = slots.min(by: { abs($0.top - cardTop) < abs($1.top - cardTop) }) else { return }
        let drop = nearest.drop
        guard sidebarDrag.projectDrop != drop else { return }
        withAnimation(Self.rowReflow) { sidebarDrag.projectDrop = drop }
    }

    /// Off the sidebar: the sections close back up, so a release elsewhere moves nothing.
    func withdrawProjectDrop() {
        guard sidebarDrag.projectDrop != nil else { return }
        withAnimation(Self.rowReflow) { sidebarDrag.projectDrop = nil }
    }

    /// Lands the dragged section in its gap. One transaction with the end of the
    /// drag, so the order the preview drew and the order written are the same frame.
    func commitProjectDrop() -> Bool {
        guard let moved = sidebarDrag.movingProject else { return false }
        let drop = sidebarDrag.projectDrop
        // Kept for the card: it eases from under the pointer into the slot (`SidebarDragOverlay`).
        let section = sidebarDrag.liftedSection
        let grab = sidebarDrag.liftedGrab
        endProjectDrag()
        if let drop { moveProject(moved, before: drop.before) }
        if let section {
            sidebarDrag.liftedSection = section
            sidebarDrag.liftedGrab = grab
            sidebarDrag.settlingProject = moved
        }
        return true
    }

    func endProjectDrag() {
        sidebarDrag.projectDrop = nil
        sidebarDrag.movingProject = nil
        sidebarDrag.liftedSection = nil
        sidebarDrag.liftedGrab = nil
    }

    /// How fast rows make room for a dragged one, driven by Animation style.
    static var rowReflow: Animation? { PaneMotion.reflow }
    /// How long a dragged row has to rest on another before a release groups them.
    static let groupDwell: TimeInterval = 0.3

    /// Which side of `target` the dragged row's gap is on in the order drawn now.
    private func sideOfDraggedRow(relativeTo target: Session.ID) -> RowInsertion {
        guard let moved = draggingSessionID, let slot = locate(moved) else { return .below }
        let rows = roster(at: slot)
        let drawn = sessionRowDrop.map { droppedOrder(rows, moved: moved, drop: $0) } ?? rows
        guard let from = drawn.firstIndex(where: { $0.id == moved }),
              let to = drawn.firstIndex(where: { $0.id == target }) else { return .below }
        return from < to ? .above : .below
    }

    /// What the edge of a row answers to a dragged row.
    enum RowDropAnswer {
        /// Nothing to move: the pointer is resting on the row, which may group.
        case rest
        /// The gap moves there.
        case move
        /// The gap opens there, inside a group the dragged row joins (`previewSessionRowJoin`).
        case join
    }

    /// What `candidate` would do. The edge of a row in a group the dragged row is not in
    /// joins that group there, at its outer edges as well as between its rows: a row
    /// brought against a group is meant to join it. The same slot outside the group is
    /// reached from the neighbouring row, so the row under the pointer decides. Elsewhere a
    /// gap that would not move anything is a row the pointer is resting on, not one it is
    /// passing: the target holds still until the pointer crosses into its far third, as a
    /// tab swaps only past the middle.
    func sessionRowDropAnswer(_ drop: SessionRowDrop) -> RowDropAnswer {
        guard let moved = draggingSessionID, let slot = locate(moved) else { return .rest }
        let candidate = atGroupEdge(drop)
        // A split group is one row in the sidebar, so a gap at its edge is a gap between
        // rows, never a place inside a group: joining one is the hold gesture alone.
        let rows = roster(at: slot).filter { $0.id == moved || canReorder(moved, relativeTo: $0.id) }
        let plain = droppedOrder(rows, moved: moved, drop: candidate, joining: nil)
        // The edge of what moves, which is the whole group the row stands for.
        let block = Set(splitGroups.first { $0.contains(moved) }?.leafIDs ?? []).union([moved])
        // And the edge of the row it lands beside, which may be a group too.
        let targetBlock = Set(splitGroups.first { $0.contains(candidate.row) }?.leafIDs ?? [])
            .union([candidate.row])
        guard let first = plain.firstIndex(where: { block.contains($0.id) }),
              let last = plain.lastIndex(where: { block.contains($0.id) }),
              let top = plain.firstIndex(where: { targetBlock.contains($0.id) }),
              let bottom = plain.lastIndex(where: { targetBlock.contains($0.id) }),
              candidate.insert == .above ? last == top - 1 : first == bottom + 1
        else {
            return .rest
        }
        let now = sessionRowDrop.map { droppedOrder(rows, moved: moved, drop: $0) } ?? rows
        return plain.map(\.id) != now.map(\.id) ? .move : .rest
    }
}

/// `rows` with `moved` taken out and put back on the `insert` side of `beside`: the order a
/// drop there would leave. Unchanged when either row is not in `rows`, as when the dragged row
/// is over another roster.
/// `block` names the rows that move with `moved`: the members of a split group, which the
/// sidebar draws as one row. Empty, `moved` moves alone.
func previewingRowDrop(_ rows: [Session], moved: Session.ID, beside target: Session.ID,
                       insert: TermioStore.RowInsertion, block: Set<Session.ID> = []) -> [Session] {
    let members = block.union([moved])
    guard !members.contains(target), rows.contains(where: { $0.id == moved }) else { return rows }
    var result = rows
    let carried = result.filter { members.contains($0.id) }
    result.removeAll { members.contains($0.id) }
    guard let index = result.firstIndex(where: { $0.id == target }) else { return rows }
    result.insert(contentsOf: carried, at: insert == .above ? index : index + 1)
    return result
}

/// The order a drop between rows commits: the gap (`previewingRowDrop`), then the split groups
/// gathered back into runs the way `reorderSession` gathers them, so a gap drawn inside a group
/// shows where the row really lands.
func committedRowDrop(_ rows: [Session], moved: Session.ID, beside target: Session.ID,
                      insert: TermioStore.RowInsertion, groups: [[Session.ID]],
                      block: Set<Session.ID> = []) -> [Session] {
    let previewed = previewingRowDrop(rows, moved: moved, beside: target, insert: insert, block: block)
    let gathered = gatheringSplitRuns(previewed.map(\.id), groups: groups)
    let byID = Dictionary(previewed.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    return gathered.compactMap { byID[$0] }
}
