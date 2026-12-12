import AppKit
import SwiftUI
import TermioShared

/// A session dragged over a sidebar row. The row's top and bottom thirds ask
/// `sessionRowDropAnswer` whether the gap moves there, a group is joined there, or
/// the pointer is resting on the row; resting for `groupDwell` stacks onto it and
/// groups the two. The gap is always where a release lands (`sidebarOrder` draws it).
///
/// Thirds rather than quarters because a session row is short: at the row heights
/// the interface padding produces, a quarter band is a few points tall.
///
/// A `DropDelegate` rather than a `dropDestination`, for the reason the panes' one
/// is: only `dropUpdated` carries the pointer, and `isTargeted:` is a Bool.
private struct SessionRowDropDelegate: DropDelegate {
    let session: Session.ID
    /// Which appearance of the session this is, for the floating copy to stack onto.
    let place: UUID
    let height: CGFloat
    let store: TermioStore

    /// Every row takes a dragged session, including one from another project:
    /// refused there, the drop fell through to the sidebar's own target and
    /// committed the gap left in the drag's own list. Over such a row the preview is
    /// withdrawn instead (`track`), so a release there changes nothing.
    func validateDrop(info: DropInfo) -> Bool {
        store.resolveDraggedSession() != nil
    }

    func dropEntered(info: DropInfo) {
        store.resolveDraggedSession()
        track(info)
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        track(info)
        return DropProposal(operation: .move)
    }

    /// Leaving a row keeps the gap where it is: the pointer is crossing into the
    /// next row, and snapping the rows back between the two would make them jitter.
    /// A hold that has not armed ends; one that has stays, because arming moves the
    /// gap under the pointer and so moves the pointer off this row by itself.
    func dropExited(info: DropInfo) {
        if store.sessionGroupDwell?.row == session {
            store.cancelSessionGroupDwell(keepingTarget: true)
        }
        // Off its own slot, a snapped row lets go even where no other row reports in.
        if store.draggingSessionID == session { store.leaveOwnSlot() }
    }

    func performDrop(info: DropInfo) -> Bool {
        store.commitSessionRowDrop()
    }

    private func track(_ info: DropInfo) {
        guard let moved = store.draggingSessionID, height > 0 else { return }
        // Over the gap itself: nothing to move, and a group that armed stays armed.
        guard moved != session else {
            store.cancelSessionGroupDwell(keepingTarget: true)
            store.restOnOwnSlot()
            return
        }
        store.leaveOwnSlot()
        guard store.canReorder(moved, relativeTo: session) else {
            store.withdrawSessionRowPreview()
            return
        }
        let third = height / 3
        let edge: TermioStore.RowInsertion? = info.location.y < third ? .above
            : info.location.y > height - third ? .below : nil
        if let edge {
            let drop = TermioStore.SessionRowDrop(row: session, insert: edge)
            switch store.sessionRowDropAnswer(drop) {
            case .move:
                store.previewSessionRowDrop(drop)
                return
            case .join:
                store.previewSessionRowJoin(drop, place: place)
                return
            case .rest:
                break
            }
        }
        if store.canGroup(moved, with: session), !store.sharesSplitGroup(moved, session) {
            store.beginSessionGroupDwell(on: session, place: place)
        } else {
            // Resting on a row it cannot group with: any group armed elsewhere is off.
            store.cancelSessionGroupDwell()
        }
    }
}

/// The whole sidebar's drop target, behind the rows': what a session dragged over
/// anything that is not a session row answers to. It keeps the gap where the rows
/// last opened it, and a release there commits it.
struct SidebarListDropDelegate: DropDelegate {
    let store: TermioStore

    func validateDrop(info: DropInfo) -> Bool {
        store.resolveDraggedSession() != nil
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        store.leaveOwnSlot()
        return DropProposal(operation: .move)
    }

    func performDrop(info: DropInfo) -> Bool {
        store.commitSessionRowDrop()
    }
}

/// A project header picked up to move its whole section, as Rex lifts a session's
/// header with its rows. The section itself moves into the gap while the drag runs
/// (`TermioStore.sidebarProjects`), so the drop's result is on screen before the drop.
///
/// The header follows the mouse itself, as Rex's does: past a few points of movement
/// the section lifts, and every mouse event after that moves the gap. An AppKit drag
/// session (`.onDrag`) is what this replaced. Inside the List's table view it started
/// late and reported the pointer only through drop delegates, so the section felt
/// stuck to the column.
struct ProjectHeaderDrag: ViewModifier {
    @EnvironmentObject var store: TermioStore
    @EnvironmentObject private var sidebarDrag: SidebarDragState
    let project: Project
    let geometry: ProjectDropGeometry
    /// The rows shown under the header, which the lifted card carries.
    let rows: [Session.ID]
    let leading: CGFloat
    @State private var place = UUID()
    @State private var tracker = ProjectDragTracker()
    /// True from the first movement of a gesture until it ends, so one press lifts once:
    /// a drag cancelled with Escape does not start again while the button is still held.
    @GestureState private var liftedThisPress = false

    func body(content: Content) -> some View {
        content
            // Simultaneous with the header's tap, which folds the section: a drag marks
            // itself so the tap that ends it does not fold (`suppressesHeaderTap`).
            .simultaneousGesture(
                DragGesture(minimumDistance: 3, coordinateSpace: .global)
                    .updating($liftedThisPress) { value, lifted, _ in
                        guard !lifted else { return }
                        lifted = true
                        lift(from: value.startLocation, at: value.location)
                    }
            )
            .onGeometryChange(for: CGRect.self) { proxy in
                proxy.frame(in: .global)
            } action: { frame in
                geometry.headers[place] = (project.id, frame)
            }
            .onDisappear { geometry.headers[place] = nil }
    }

    /// The gesture only notices the drag start. The rest of the drag runs off the window's
    /// mouse events, because the header's row moves through the List as the gap moves and
    /// SwiftUI may drop a gesture whose row it re-lays out.
    private func lift(from press: CGPoint, at start: CGPoint) {
        guard !tracker.isTracking else { return }
        store.beginProjectDrag(project.id)
        sidebarDrag.suppressesHeaderTap = true
        if let header = geometry.headers[place]?.frame {
            sidebarDrag.liftedSection = .init(header: header, rows: rows, leading: leading)
            // Taken once, from where the button went down: the card stays where it was
            // grabbed however fast the pointer moves before the card is first drawn.
            sidebarDrag.liftedGrab = press.y - header.minY
        }
        let store = store
        let sidebarDrag = sidebarDrag
        let geometry = geometry
        // Over the cards, or above or below the column, a release moves nothing.
        func inColumn(_ pointer: CGPoint) -> Bool { geometry.list.contains(pointer) }
        func move(to pointer: CGPoint) {
            guard sidebarDrag.movingProject != nil else { return }
            guard inColumn(pointer) else {
                store.withdrawProjectDrop()
                return
            }
            let grab = sidebarDrag.liftedGrab ?? 0
            // The lowest thing drawn, row or header: with every section folded there are no rows,
            // and the list's bottom would make the last section reach the foot of the column.
            // Never past this column, as the row frames come from every window.
            let contentBottom = min((store.sessionRowFrames.values.map(\.maxY)
                + geometry.headers.values.map(\.frame.maxY)).max() ?? geometry.list.maxY,
                                    geometry.list.maxY)
            store.previewProjectDrop(cardTop: pointer.y - grab, headers: geometry, contentBottom: contentBottom)
        }
        tracker.start(at: start, moved: move, ended: { pointer in
            if let pointer, inColumn(pointer) {
                _ = store.commitProjectDrop()
            } else {
                withAnimation(TermioStore.rowReflow) { store.endProjectDrag() }
            }
        }, released: {
            // The mouse-up still reaches the header after the monitor, and its tap would fold it.
            DispatchQueue.main.async { sidebarDrag.suppressesHeaderTap = false }
        })
        move(to: start)
    }
}

/// Follows the mouse for a section drag from the window's own events, in SwiftUI's global
/// space, until the button comes up.
///
/// The monitor holds the tracker, not the view: a window closed mid-drag still ends the
/// drag on the mouse-up. A mouse-up a nested tracking loop swallows (a menu, say) never
/// reaches the monitor, so a timer ends the drag once the button has been up for two ticks.
@MainActor
final class ProjectDragTracker {
    private var monitor: Any?
    private var watch: Timer?
    private var ended: ((CGPoint?) -> Void)?
    private var released: (() -> Void)?
    var isTracking: Bool { monitor != nil }

    /// `start` is the pointer in global space when the drag began. Later positions are
    /// that point moved by the mouse's travel in the window, which keeps them in the same
    /// space as the header frames without converting between AppKit and SwiftUI.
    ///
    /// `ended` runs once: on the mouse-up with where it happened, or with nil when the drag
    /// was cancelled. `released` runs when the button is up, after `ended`.
    func start(at start: CGPoint, moved: @escaping (CGPoint) -> Void,
               ended: @escaping (CGPoint?) -> Void, released: @escaping () -> Void) {
        finish(at: nil)
        guard let event = NSApp.currentEvent, let window = event.window else {
            ended(nil)
            released()
            return
        }
        let origin = event.locationInWindow
        self.ended = ended
        self.released = released
        func global(_ event: NSEvent) -> CGPoint {
            CGPoint(x: start.x + event.locationInWindow.x - origin.x,
                    y: start.y - (event.locationInWindow.y - origin.y))
        }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDragged, .leftMouseUp, .leftMouseDown, .keyDown]) {
            event in
            switch event.type {
            case .leftMouseDragged where event.window === window:
                if self.ended != nil { moved(global(event)) }
                return event
            case .leftMouseUp:
                guard event.window === window else {
                    self.finish(at: nil)
                    return event
                }
                // The drop lands in the gap on screen; moving it now would reflow the slots
                // under a pointer that did not move.
                self.finish(at: global(event))
                return event
            case .leftMouseDown:
                // A new press while this one runs: its mouse-up went to a nested tracking
                // loop, which a local monitor never sees. That drag is over.
                self.finish(at: nil)
                return event
            case .keyDown where event.keyCode == 53 && self.ended != nil:
                // Escape puts the section back; the press still runs until the mouse-up.
                self.end(at: nil)
                return nil
            default:
                return event
            }
        }
        var upTicks = 0
        watch = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { _ in
            MainActor.assumeIsolated {
                upTicks = NSEvent.pressedMouseButtons & 1 == 0 ? upTicks + 1 : 0
                if upTicks >= 2 { self.finish(at: nil) }
            }
        }
    }

    private func end(at pointer: CGPoint?) {
        let ended = self.ended
        self.ended = nil
        ended?(pointer)
    }

    private func finish(at pointer: CGPoint?) {
        end(at: pointer)
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        watch?.invalidate()
        watch = nil
        let released = self.released
        self.released = nil
        released?()
    }
}

/// The drag and drop a session row carries: lift the whole row to reorder or
/// group it, and accept another row landing on it.
///
/// A modifier rather than a stretch of `SessionRow`'s chain because a row has two
/// bodies — the live one and `EndedSessionRow` — and only the live one used to
/// carry this. A session the device buried still holds its slot in the roster and
/// still opens when clicked, so it stayed reorderable in the context menu while
/// silently refusing every drag: the gesture went missing with the view swap, which
/// nobody decided. One modifier is what keeps the two bodies from drifting again.
struct SessionRowDragAndDrop: ViewModifier {
    @EnvironmentObject var store: TermioStore
    let session: Session
    /// The row content's leading inset, handed to the floating copy of the row.
    let leading: CGFloat
    /// Measured, not assumed: the drop zones are fractions of the row, and row
    /// height follows the interface row padding.
    @State private var rowHeight: CGFloat = 0
    /// This row on screen, the key `sessionRowFrames` files it under.
    @State private var place = UUID()

    func body(content: Content) -> some View {
        content
            .contentShape(Rectangle())
            // Drag the whole row to reorder it within its bucket (no handle). Uses
            // `.onDrag` (AppKit's drag session) rather than `.draggable` (SwiftUI's): a
            // SwiftUI drag settles its preview over ~0.3s on release, while an AppKit drag
            // image just vanishes on a successful drop — so the row moves crisply. The
            // drag only carries the session id; nothing reorders until the drop commits
            // it (see the drop below). It starts at all only because selection rides a
            // *simultaneous* tap (in the row) — an exclusive `.onTapGesture` kills the drag.
            .onDrag {
                // A section drag released elsewhere a moment ago may not have been
                // noticed yet; this drag is a row's.
                store.endProjectDrag()
                store.sessionDragLeading = leading
                store.sessionDragSource = place
                store.draggingSessionID = session.id
                // The payload is the session's canonical deep link, not a private
                // token: a drag carries plain text, so any text target — a terminal,
                // an editor, a text field — will accept it. Shipping the link means a
                // stray drop pastes something that works (`termio:tab_…`,
                // what `termio tab` takes) instead of leaking an internal id.
                // A pane recognises one of these rows by parsing that link back off the
                // drag pasteboard (see `TermioStore.resolveDraggedSession`), so plain
                // text is the whole payload: SwiftUI rebuilds the item provider on the
                // receiving side, and a private type registered here would not survive
                // the trip.
                return NSItemProvider(object: store.sessionLink(for: session) as NSString)
            } preview: {
                // Nothing: the system draws a drag image at its own scale, translucent and
                // blurred, so the row in your hand is drawn by the sidebar instead
                // (`SidebarDragOverlay`), at the row's own size and in its glass. Over the
                // cards the pane's drop wash is what says where it lands.
                Color.clear.frame(width: 1, height: 1)
            }
            // A row answers a dragged session two ways: its far third moves the gap past
            // it, and resting on the rest of it groups the two (`SessionRowDropDelegate`).
            // One gesture does both without a modifier.
            //
            // The height comes off the row itself because the zones are fractions of it;
            // rows grow with the interface row padding, so a fixed band would drift.
            //
            // `onGeometryChange`, not a `GeometryReader` background: the reader wrote
            // the row height from `onAppear`/`onChange` *inside* the layout pass, and a
            // column of rows mounting at once turned that into reentrant NSTableView
            // layout — AppKit warns, and a cold switch into a large workspace spent
            // seconds re-laying the List (docs/bug/main-thread-beachball-sidebar-layout.md).
            // `onGeometryChange` delivers the same height with the write deferred out
            // of the update.
            .onGeometryChange(for: CGRect.self) { proxy in
                proxy.frame(in: .global)
            } action: { frame in
                // A row's window frame changes every frame the rows slide; its height does not,
                // and an unchanged write would still re-render the row.
                if rowHeight != frame.height { rowHeight = frame.height }
                store.sessionRowFrames[place] = frame
            }
            .onDisappear { store.sessionRowFrames[place] = nil }
            .onDrop(of: [.text], delegate: SessionRowDropDelegate(
                session: session.id, place: place, height: rowHeight, store: store))
    }
}

/// The row in your hand, drawn over the sidebar: the row's own size, icon and title on the
/// selection's glass, following the pointer up and down the column 1:1. On a drop it eases
/// into the slot the rows made for it, and the real row shows once it lands.
///
/// Drawn here rather than as the system drag image, which macOS scales down, fades and blurs.
/// It reads the pointer each frame of the drag (`TimelineView`) rather than through the store,
/// because a store write at pointer rate redraws every view observing it.
struct SidebarDragOverlay: View {
    @EnvironmentObject var store: TermioStore
    @EnvironmentObject var settings: AppSettings
    @EnvironmentObject private var sidebarDrag: SidebarDragState
    /// Where the sidebar's project headers are, for a dropped section to find its slot.
    let projectGeometry: ProjectDropGeometry
    @State private var pointer = PointerAnchor.Box()
    @State private var frame: CGRect = .zero
    /// Where a dropped section's card eases to, in the overlay's space.
    @State private var sectionSettleTop: CGFloat?
    /// Where a settling row eases to, in the overlay's space; set once the slot is laid out.
    @State private var settleTop: CGFloat?


    /// The held row's card where a release will put it: next in the target's stack, straight
    /// up behind the target's front card (`TabIconStack`). Only its band is drawn, so it reads
    /// as behind the card it is over.
    private func joiningBand(_ icon: TabIconTile, onto target: Session.ID?) -> some View {
        let members = target.flatMap { id in store.splitGroups.first { $0.leafIDs.contains(id) } }?.leafIDs.count ?? 1
        let depth = min(members, TabIconStack.depthScale.count - 1)
        let scale = TabIconStack.depthScale[depth]
        let band = TabIconStack.depthRise[depth] - TabIconStack.depthRise[depth - 1]
        // The front card is centred in the 20pt slot, so its top is this far below the slot's.
        let frontTop = (TabIconStack.tile - TabIconStack.cardHeight) / 2
        return icon.card(height: TabIconStack.cardHeight * scale, showsGlyph: false)
            .frame(width: TabIconStack.tile * scale, height: band, alignment: .top)
            .clipped()
            .frame(width: TabIconStack.tile, height: TabIconStack.tile, alignment: .top)
            .offset(y: frontTop - TabIconStack.depthRise[depth])
    }

    var body: some View {
        let lifted = store.draggingSessionID ?? sidebarDrag.settling
        ZStack(alignment: .topLeading) {
            PointerAnchor(box: pointer)
            if let lifted, let session = store.session(lifted) {
                TimelineView(.animation(paused: store.draggingSessionID == nil)) { _ in
                    let _ = store.noticeSessionDragFrame()
                    floatingRow(session)
                }
            }
            if let moving = sidebarDrag.movingProject ?? sidebarDrag.settlingProject,
               let section = sidebarDrag.liftedSection,
               let project = store.projects.first(where: { $0.id == moving }) {
                TimelineView(.animation) { _ in
                    floatingSection(project, section)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .allowsHitTesting(false)
        .onGeometryChange(for: CGRect.self) { proxy in
            proxy.frame(in: .global)
        } action: { newFrame in
            frame = newFrame
        }
        // A drag of the same row later takes its own grab, not this one's.
        .onChange(of: lifted == nil) { _, ended in
            if ended { pointer.release() }
        }
        // Held through the settle: a grab taken afresh would put the card back where the
        // drag began for the frame before the settle starts.
        .onChange(of: sidebarDrag.movingProject == nil && sidebarDrag.settlingProject == nil) { _, ended in
            if ended { pointer.release() }
        }
        .onChange(of: sidebarDrag.settlingProject) { _, settling in
            guard let settling else {
                sectionSettleTop = nil
                return
            }
            // The next turn: the sections moved with the drop, and the header's frame is
            // written once they have laid out.
            DispatchQueue.main.async {
                let finish = {
                    guard sidebarDrag.settlingProject == settling else { return }
                    sidebarDrag.settlingProject = nil
                    sidebarDrag.liftedSection = nil
                    sidebarDrag.liftedGrab = nil
                }
                guard let slot = projectGeometry.frame(of: settling) else {
                    finish()
                    return
                }
                withAnimation(TermioStore.rowReflow) {
                    sectionSettleTop = slot.minY - frame.minY
                } completion: {
                    finish()
                }
            }
        }
        .onChange(of: sidebarDrag.settling) { _, settling in
            guard let settling else {
                settleTop = nil
                return
            }
            // The next turn: the roster changed with the drop, and the slot's frame is
            // written when the rows have laid out.
            DispatchQueue.main.async {
                guard let source = store.sessionDragSource, let slot = store.sessionRowFrames[source] else {
                    sidebarDrag.settling = nil
                    return
                }
                withAnimation(TermioStore.rowReflow) {
                    settleTop = slot.minY - frame.minY
                } completion: {
                    if sidebarDrag.settling == settling { sidebarDrag.settling = nil }
                }
            }
        }
    }

    /// Out of the column, over the cards or past its top or bottom, a group armed or a snap
    /// made in the sidebar is off: a card is advertising its own drop, and the bracket and
    /// stacked icon would contradict it. No drop delegate says the pointer left the column,
    /// so the frame that draws the row does. Deferred: this runs while the view draws.
    private func leaveGroupOutsideColumn(_ location: CGPoint) {
        guard !(0...frame.width).contains(location.x) || !(0...frame.height).contains(location.y),
              sidebarDrag.groupTarget != nil || sidebarDrag.arming != nil
                || sidebarDrag.snapped || store.slotRest != nil
        else { return }
        DispatchQueue.main.async {
            store.cancelSessionGroupDwell()
            store.leaveOwnSlot()
        }
    }

    /// The row a hold stacks the dragged row onto, while one is arming or armed. A group
    /// joined through a gap between its rows stacks onto nothing: the gap is the place.
    private var stackedPlace: UUID? {
        if sidebarDrag.arming != nil { return store.sessionGroupDwell?.place }
        guard sidebarDrag.groupTarget != nil, !sidebarDrag.joinsInPlace else { return nil }
        return store.sessionGroupTargetPlace
    }

    /// A stack holds only while the pointer rests on its target. Moving off it, up or down,
    /// lets the row go back to following the pointer; without this, a target with no row
    /// past it (the last in a list) left nothing to report the move, and the row stayed stuck.
    private func leaveGroupOffTarget(_ location: CGPoint) {
        guard let place = stackedPlace, let target = store.sessionRowFrames[place] else { return }
        let y = location.y + frame.minY
        guard y < target.minY || y > target.maxY else { return }
        DispatchQueue.main.async { store.cancelSessionGroupDwell() }
    }

    /// The project section in your hand, as Rex lifts it: the header and every row under it
    /// on one rounded card of glass, following the pointer up and down the column while the
    /// other sections make the gap it would land in.
    @ViewBuilder
    private func floatingSection(_ project: Project, _ section: SidebarDragState.LiftedSection) -> some View {
        if let location = pointer.location() {
            let header = section.header.offsetBy(dx: -frame.minX, dy: -frame.minY)
            let rowHeight = Self.rowPitch(store.sessionRowFrames.values) ?? header.height
            let height = header.height + rowHeight * CGFloat(section.rows.count) + Self.sectionCardInset
            // The header takes the grab when it lifts and keeps it through the settle.
            let grab = sidebarDrag.liftedGrab ?? location.y - header.minY
            let settling = sidebarDrag.settlingProject == project.id
            let top = sectionSettleTop
                ?? min(max(location.y - grab, 0), max(frame.height - height, 0))
            VStack(alignment: .leading, spacing: 0) {
                Text(project.name)
                    .font(settings.interfaceHeaderFont)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .frame(height: header.height)
                ForEach(section.rows, id: \.self) { id in
                    if let session = store.session(id) {
                        HStack(spacing: 6) {
                            TabIconTile(session: session, agent: store.effectiveAgent(for: session),
                                        foreground: store.foregroundCommand(for: session.id), size: 20)
                                .frame(width: TabIconStack.tile, height: TabIconStack.tile)
                            Text(store.displayTitle(for: session))
                                .font(settings.interfaceFont)
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                        .frame(height: rowHeight)
                    }
                }
            }
            .padding(.leading, section.leading)
            .padding(.trailing, 12)
            .padding(.bottom, Self.sectionCardInset)
            .frame(width: frame.width - 2 * Self.sectionCardMargin, height: height, alignment: .topLeading)
            .clipped()
            .background {
                let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
                shape.fill(.regularMaterial)
                    .overlay(shape.strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.8))
                    .shadow(color: .black.opacity(0.25), radius: 12, y: 4)
            }
            .offset(x: Self.sectionCardMargin, y: top)
            .opacity(settling || (0...frame.width).contains(location.x) ? 1 : 0)
        }
    }

    /// The distance from one row's top to the next row's top in the list. A row's own frame
    /// is shorter than that, because the list puts a gap between rows, so a card laid out by
    /// frame height packed its rows tighter than the list it was lifted from.
    private static func rowPitch(_ frames: some Collection<CGRect>) -> CGFloat? {
        let tops = frames.map(\.minY).sorted()
        return zip(tops, tops.dropFirst()).map { $1 - $0 }.filter { $0 > 1 }.min()
    }

    /// How far the lifted section's card sits in from the column's edges, and the room it
    /// keeps under its last row.
    private static let sectionCardMargin: CGFloat = 6
    private static let sectionCardInset: CGFloat = 6

    @ViewBuilder
    private func floatingRow(_ session: Session) -> some View {
        if let source = store.sessionDragSource, let slot = store.sessionRowFrames[source],
           let location = pointer.location() {
            let row = slot.offsetBy(dx: -frame.minX, dy: -frame.minY)
            let grab = pointer.grab(for: session.id, default: location.y - row.minY)
            let _ = leaveGroupOutsideColumn(location)
            let _ = leaveGroupOffTarget(location)
            // Resting on a row it could group with, the dragged row stacks onto it: the
            // title goes, and its icon fans onto the target's the way a split group's
            // tiles fan in its tab (`TabIconStack`), so the target stays readable and
            // the stack is the group a release will make.
            let joining = store.draggingSessionID == nil ? nil : stackedPlace
            let target = joining.flatMap { store.sessionRowFrames[$0] }?
                .offsetBy(dx: -frame.minX, dy: -frame.minY)
            let stacked = target != nil
            // Resting on its own slot, it snaps in (`restOnOwnSlot`).
            let snapped = sidebarDrag.snapped && store.draggingSessionID != nil
            let top = settleTop ?? target?.minY ?? (snapped ? row.minY : nil)
                ?? min(max(location.y - grab, 0), max(frame.height - row.height, 0))
            // Out over the cards nothing is in the column to draw; the pane's wash takes over.
            let inColumn = sidebarDrag.settling != nil || stacked
                || (0...frame.width).contains(location.x)
            ZStack(alignment: .leading) {
                SelectionGlass(shape: Capsule(style: .continuous))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .frame(width: frame.width, height: row.height)
                    .opacity(stacked ? 0 : 1)
                HStack(spacing: 6) {
                    let icon = TabIconTile(session: session, agent: store.effectiveAgent(for: session),
                                           foreground: store.foregroundCommand(for: session.id), size: 20)
                    Group {
                        if stacked {
                            joiningBand(icon, onto: joining)
                        } else {
                            icon
                        }
                    }
                    .frame(width: TabIconStack.tile, height: TabIconStack.tile)
                    .offset(x: stacked ? (target?.minX ?? row.minX) - row.minX : 0)
                    Text(store.displayTitle(for: session))
                        .font(settings.interfaceFont)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .opacity(stacked ? 0 : 1)
                    Spacer(minLength: 0)
                }
                .padding(.leading, store.sessionDragLeading)
                .frame(width: row.width, height: row.height)
                .offset(x: row.minX)
            }
            .offset(y: top)
            .opacity(inColumn ? 1 : 0)
            .animation(TermioStore.rowReflow, value: stacked)
            .animation(TermioStore.rowReflow, value: snapped)
        }
    }
}

/// The pointer, in the sidebar overlay's own space, read from AppKit: a drag holds the mouse
/// in AppKit's drag loop, where no SwiftUI gesture sees it move.
private struct PointerAnchor: NSViewRepresentable {
    @MainActor
    final class Box {
        fileprivate weak var view: NSView?
        /// Where in the row the pointer took it, fixed for the drag so the row does not
        /// jump to centre itself under the pointer.
        private var held: (id: Session.ID, grab: CGFloat)?
        func location() -> CGPoint? {
            guard let view, let window = view.window else { return nil }
            let point = view.convert(window.convertPoint(fromScreen: NSEvent.mouseLocation), from: nil)
            return CGPoint(x: point.x, y: view.isFlipped ? point.y : view.bounds.height - point.y)
        }

        func grab(for id: Session.ID, default fresh: CGFloat) -> CGFloat {
            if let held, held.id == id { return held.grab }
            held = (id, fresh)
            return fresh
        }

        func release() { held = nil }
    }

    let box: Box

    func makeNSView(context: Context) -> NSView {
        let view = PassThroughView()
        box.view = view
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        box.view = nsView
    }

    /// Never the hit view: a drop over the column belongs to the rows under it.
    private final class PassThroughView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}
