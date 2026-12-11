import AppKit
import Observation
import SwiftUI
import GhosttyTerminal

/// A pane drag in flight: the lifted source pane, plus the target pane and drop
/// zone currently under the pointer. Written by `PaneDragRearrange`, observed
/// by `TerminalPane` to dim the lifted source card.
struct PaneDragState: Equatable {
    var source: Session.ID
    var target: Session.ID?
    var zone: PaneDropZone?
}

/// Direct-manipulation pane rearrange: drag anywhere along a split card's
/// header (outside its trailing controls and the window's controls), or hold ⌘
/// and drag anywhere in a pane's body.
///
/// A compact floating pill (`PaneDragChipPanel`) tracks the cursor at window
/// level, and a child `NSPanel` (`PaneDropIndicatorPanel`) draws the concentric
/// rounded drop slot above live Metal terminal surfaces without needing a
/// continuous surface repaint timer. Release commits the tree edit with
/// `PaneMotion` animation; Esc cancels cleanly.
@MainActor
final class PaneDragRearrange {
    private weak var store: TermioStore?
    // Held for the app's lifetime; never removed.
    private var monitors: [Any] = []
    private var observers: [NSObjectProtocol] = []

    private struct PendingDrag {
        let source: Session.ID
        let originScreen: NSPoint
        let window: NSWindow
    }

    private var pending: PendingDrag?
    /// True from drag promotion (or cancellation) until mouse release, so the
    /// tail of a cancelled gesture stays swallowed rather than leaking into
    /// the terminal.
    private var dragging = false
    private var cancelled = false
    private var cursorPushed = false
    private weak var dragWindow: NSWindow?

    private let chipPanel = PaneDragChipPanel()
    private let indicatorPanel = PaneDropIndicatorPanel()

    /// Travel required before a press promotes to a drag, keeping short clicks
    /// on the header or ⌘-clicks clean.
    private static let dragThreshold: CGFloat = 4

    init(store: TermioStore) {
        self.store = store
        // Local event monitors always run on the main thread; the signature
        // just omits `@MainActor` (see `TerminalContextMenu`).
        func monitor(_ mask: NSEvent.EventTypeMask,
                     _ handler: @escaping @MainActor (NSEvent) -> Bool) {
            let installed = NSEvent.addLocalMonitorForEvents(matching: mask) { event in
                nonisolated(unsafe) let event = event
                let consumed = MainActor.assumeIsolated { handler(event) }
                return consumed ? nil : event
            }
            if let installed { monitors.append(installed) }
        }
        monitor(.leftMouseDown) { [weak self] in self?.began($0) ?? false }
        monitor(.leftMouseDragged) { [weak self] in self?.moved($0) ?? false }
        monitor(.leftMouseUp) { [weak self] _ in self?.ended() ?? false }
        monitor(.keyDown) { [weak self] in self?.pressedKey($0) ?? false }
        monitor(.mouseMoved) { [weak self] event in
            self?.clearStrandedDropCue()
            self?.focusPaneUnderPointerIfNeeded(event)
            return false
        }
        // Cancel any in-flight drag if the window or app loses focus so floating
        // panels can never be stranded on screen.
        for name in [NSApplication.didResignActiveNotification, NSWindow.didResignKeyNotification] {
            let token = NotificationCenter.default.addObserver(
                forName: name, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.cancelIfActive() }
            }
            observers.append(token)
        }
    }

    /// Takes down a sidebar-drag cue that outlived its drag.
    ///
    /// SwiftUI's `DropDelegate` has no "drag session ended" hook, so a drag
    /// ending where neither exit nor drop fires would strand the highlight.
    /// Mouse-moved events resume as soon as the button releases.
    private func clearStrandedDropCue() {
        guard let store, NSEvent.pressedMouseButtons & 1 == 0,
              store.sessionDropTarget != nil || store.sessionRowDrop != nil
                  || store.sessionRowGroupTarget != nil || store.draggingSessionID != nil
        else { return }
        store.sessionDropTarget = nil
        withAnimation(TermioStore.rowReflow) { store.endSessionRowDrag() }
    }

    /// Moves focus to whichever split pane the pointer enters when Focus
    /// follows mouse is on. Suppressed during drags, pane motion, sheets,
    /// palettes, and over non-terminal panels.
    private func focusPaneUnderPointerIfNeeded(_ event: NSEvent) {
        guard let store, store.settings.focusFollowsMouse,
              store.splitRoot != nil, !store.isPaneZoomed,
              !(store.isDetailPresented && store.inspectorMaximized),
              !dragging, pending == nil,
              NSEvent.pressedMouseButtons == 0,
              store.paletteMode == nil,
              !GeometryDragTracker.shared.isActive,
              !PaneMotion.isActive,
              let window = event.window, window.isKeyWindow,
              window.attachedSheet == nil,
              MainWindowController.isMain(window)
        else { return }
        let point = event.locationInWindow
        if InspectorPanelHost.shared.contains(point, in: window, store: store) { return }
        let geometry = PaneCardGeometry.shared
        for id in store.visiblePaneIDs {
            guard let card = geometry.cardFrame(for: id, in: window),
                  card.contains(point) else { continue }
            if geometry.panelCovers(id), point.y < card.maxY - PaneCard.headerHeight { return }
            if store.selectedSessionID != id {
                store.selectedSessionID = id
            }
            return
        }
    }

    // MARK: - Drag lifecycle

    /// Arms a potential drag on a card's header run or on a ⌘-press in its body.
    /// Any press in a card also focuses it.
    private func began(_ event: NSEvent) -> Bool {
        if let store, let window = event.window, window.isKeyWindow,
           let tool = ToolTabAnchor.visibleTab(at: event.locationInWindow, in: window),
           store.selectedSessionID != tool {
            store.toolSelectedByClick = tool
            store.selectedSessionID = tool
        }
        guard let store, !dragging,
              let window = event.window,
              let hit = rearrangeablePane(under: event)
        else { return false }
        if store.selectedSessionID != hit.id { store.selectedSessionID = hit.id }

        // Double-clicks on the header stay with `WindowDragArea` (window zoom).
        guard event.clickCount == 1 else { return false }
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let headerPress = mods.isEmpty && isInHeaderDragRun(hit)
        let commandBodyPress = mods == .command && TerminalLinkState.hoveredURL == nil
        guard headerPress || commandBodyPress else { return false }

        pending = PendingDrag(
            source: hit.id,
            originScreen: NSEvent.mouseLocation,
            window: window
        )
        cancelled = false
        return true
    }

    private func moved(_ event: NSEvent) -> Bool {
        let screenPoint = NSEvent.mouseLocation
        if let pending, !dragging {
            let distance = hypot(screenPoint.x - pending.originScreen.x,
                                 screenPoint.y - pending.originScreen.y)
            guard distance >= Self.dragThreshold else { return true }
            startDrag(from: pending, at: screenPoint)
        }
        guard dragging else { return false }
        guard !cancelled, let store, var drag = store.paneDrag,
              let window = dragWindow, let contentView = window.contentView
        else { return true }

        chipPanel.move(to: screenPoint)

        let windowPoint = window.convertPoint(fromScreen: screenPoint)
        let hit = dropCandidate(at: windowPoint, in: contentView, window: window)
        drag.target = hit?.id
        drag.zone = hit.map { PaneDropZone.zone(at: $0.local, in: $0.card.size) }
        if store.paneDrag != drag {
            store.paneDrag = drag
        }

        if let hit, hit.id != drag.source, let zone = drag.zone {
            let contentInWindow = contentView.convert(contentView.bounds, to: nil)
            let topLeftCard = CGRect(
                x: hit.card.minX - contentInWindow.minX,
                y: contentInWindow.maxY - hit.card.maxY,
                width: hit.card.width,
                height: hit.card.height
            )
            let slot = zone.slotRect(in: topLeftCard, inset: PaneCard.dropSlotInset)
            indicatorPanel.show(rect: slot, zone: zone, in: window)
        } else {
            indicatorPanel.hide()
        }
        return true
    }

    private func startDrag(from pending: PendingDrag, at screenPoint: NSPoint) {
        guard let store, let session = store.session(pending.source) else {
            self.pending = nil
            return
        }
        self.pending = nil
        dragging = true
        cancelled = false
        dragWindow = pending.window
        store.paneDrag = PaneDragState(source: pending.source)
        indicatorPanel.attach(to: pending.window)
        chipPanel.show(session: session, store: store, at: screenPoint,
                       appearance: pending.window.effectiveAppearance)
        NSCursor.closedHand.push()
        cursorPushed = true
    }

    private func ended() -> Bool {
        if pending != nil, !dragging {
            pending = nil
            return true
        }
        guard dragging else { return false }
        let committedDrag = (!cancelled) ? store?.paneDrag : nil
        finish()
        if let store, let drag = committedDrag,
           let target = drag.target, let zone = drag.zone,
           target != drag.source {
            store.dropPane(drag.source, onto: target, zone: zone)
        }
        return true
    }

    /// Esc abandons an active drag while keeping `dragging` set until mouseUp
    /// so the tail of the gesture cannot leak into the terminal.
    private func pressedKey(_ event: NSEvent) -> Bool {
        guard dragging, !cancelled, event.keyCode == 53 else { return false }
        cancelled = true
        tearDownOverlays()
        popCursorIfNeeded()
        return true
    }

    private func cancelIfActive() {
        pending = nil
        guard dragging else { return }
        finish()
    }

    private func finish() {
        pending = nil
        dragging = false
        cancelled = false
        dragWindow = nil
        tearDownOverlays()
        popCursorIfNeeded()
    }

    private func tearDownOverlays() {
        store?.paneDrag = nil
        chipPanel.hide()
        indicatorPanel.detach()
    }

    private func popCursorIfNeeded() {
        guard cursorPushed else { return }
        NSCursor.pop()
        cursorPushed = false
    }

    // MARK: - Geometry

    /// A visible pane, its card frame in window coordinates (bottom-left origin),
    /// and the pointer in card-local top-left-origin coordinates.
    private struct PaneHit {
        let id: Session.ID
        let card: CGRect
        let local: CGPoint
        var size: CGSize { card.size }
    }

    /// Header area that starts a drag: past the traffic lights and the navigator toggle, and
    /// before the card's trailing action buttons.
    private func isInHeaderDragRun(_ hit: PaneHit) -> Bool {
        guard hit.local.y >= 0, hit.local.y <= min(hit.size.height, PaneCard.headerHeight) else {
            return false
        }
        let geometry = PaneCardGeometry.shared
        let start = geometry.controlsClearance(hit.id)
        let fallbackEnd = max(start, hit.size.width - 48)
        let end = geometry.controlsMinX(hit.id) ?? fallbackEnd
        // A Files tab holding one file puts its list toggle in the icon slot and the file's
        // name and controls in the header: only the title and the run between them drag.
        if let run = geometry.liftedRun(hit.id) {
            let titleStart = PaneCard.iconSlotEnd(clearance: start)
            let titleEnd = geometry.titleMaxX(hit.id) ?? titleStart
            let onTitle = hit.local.x >= titleStart && hit.local.x < titleEnd
            return onTitle || run.contains(hit.local.x)
        }
        return hit.local.x >= start && hit.local.x < end
    }

    /// The pane under `event`, when a rearrange is meaningful: an active split
    /// on screen, not zoomed, no maximized inspector, in the key main window.
    private func rearrangeablePane(under event: NSEvent) -> PaneHit? {
        guard let store, store.splitRoot != nil, !store.isPaneZoomed,
              !(store.isDetailPresented && store.inspectorMaximized),
              let window = event.window, window.isKeyWindow,
              MainWindowController.isMain(window),
              let contentView = window.contentView
        else { return nil }
        return exactCardHit(at: event.locationInWindow, in: contentView, window: window)
    }

    /// Exact hit for mouse-down: ignores presses covered by an open inspector panel.
    private func exactCardHit(at point: NSPoint, in contentView: NSView,
                              window: NSWindow) -> PaneHit? {
        guard let store else { return nil }
        if InspectorPanelHost.shared.contains(point, in: window, store: store) { return nil }
        let geometry = PaneCardGeometry.shared
        for (id, card) in visibleCardFrames(in: contentView, window: window) {
            guard card.contains(point) else { continue }
            if geometry.panelCovers(id), point.y < card.maxY - PaneCard.headerHeight { return nil }
            let local = CGPoint(x: point.x - card.minX, y: card.maxY - point.y)
            return PaneHit(id: id, card: card, local: local)
        }
        return nil
    }

    /// Target pane during an active drag. Checks exact card frames first, then
    /// falls back to the nearest card inside the split bounds so crossing a
    /// divider gap never flickers the drop indicator off.
    private func dropCandidate(at point: NSPoint, in contentView: NSView,
                               window: NSWindow) -> PaneHit? {
        let cards = visibleCardFrames(in: contentView, window: window)
        guard !cards.isEmpty else { return nil }

        for (id, card) in cards where card.contains(point) {
            let local = CGPoint(x: point.x - card.minX, y: card.maxY - point.y)
            return PaneHit(id: id, card: card, local: local)
        }

        // Only snap across internal divider gaps; outside the split area (e.g.
        // sidebar or off-window) returns nil so the indicator hides cleanly.
        let groupBounds = cards.reduce(CGRect.null) { $0.union($1.card) }
        guard groupBounds.contains(point) else { return nil }

        var nearest: (id: Session.ID, card: CGRect, distSq: CGFloat)?
        for (id, card) in cards {
            let dx = max(card.minX - point.x, 0, point.x - card.maxX)
            let dy = max(card.minY - point.y, 0, point.y - card.maxY)
            let distSq = dx * dx + dy * dy
            if nearest.map({ distSq < $0.distSq }) ?? true {
                nearest = (id, card, distSq)
            }
        }
        guard let hit = nearest else { return nil }
        let clampedX = min(max(point.x - hit.card.minX, 0), hit.card.width)
        let clampedY = min(max(hit.card.maxY - point.y, 0), hit.card.height)
        return PaneHit(id: hit.id, card: hit.card, local: CGPoint(x: clampedX, y: clampedY))
    }

    private func visibleCardFrames(in contentView: NSView,
                                   window: NSWindow) -> [(id: Session.ID, card: CGRect)] {
        guard let store else { return [] }
        let geometry = PaneCardGeometry.shared
        let border = PaneCard.borderWidth
        var result: [(Session.ID, CGRect)] = []
        var seen = Set<Session.ID>()
        for (view, id) in surfaces(in: contentView) {
            guard view.window === window,
                  store.visiblePaneIDs.contains(id),
                  seen.insert(id).inserted else { continue }
            let surface = view.convert(view.bounds, to: nil)
            let card = geometry.cardFrame(for: id, in: window)
                ?? CGRect(x: surface.minX - border, y: surface.minY - border,
                          width: surface.width + 2 * border,
                          height: surface.height + PaneCard.headerHeight + border)
            result.append((id, card))
        }
        return result
    }

    /// Every pane surface under `root` with its session: embedded Ghostty
    /// surfaces, termiod stream views, and tool tab anchors.
    private func surfaces(in root: NSView) -> [(view: NSView, id: Session.ID)] {
        var found: [(view: NSView, id: Session.ID)] = []
        var stack: [NSView] = [root]
        while let view = stack.popLast() {
            if let stream = view as? TermiodStreamView, let id = stream.sessionID {
                found.append((stream, id))
            } else if let terminal = view as? TerminalView, let id = sessionID(for: terminal) {
                found.append((terminal, id))
            }
            stack.append(contentsOf: view.subviews)
        }
        found += ToolTabAnchor.anchors(in: root.window)
        return found
    }

    private func sessionID(for view: TerminalView) -> Session.ID? {
        store?.surfaces.first { $0.value.controller === view.controller }?.key
    }
}

// MARK: - Floating drag chip

/// Floating borderless `NSPanel` carrying the dragged pane's compact pill chip
/// (icon + title). Lives above all windows so it tracks the cursor smoothly
/// without clipping at pane boundaries or capturing Metal screenshots.
@MainActor
private final class PaneDragChipPanel {
    private var panel: NSPanel?

    func show(session: Session, store: TermioStore, at screenPoint: NSPoint, appearance: NSAppearance) {
        hide()
        let hosting = NSHostingView(rootView: PaneDragChipView(session: session, store: store))
        hosting.appearance = appearance
        let size = hosting.fittingSize
        guard size.width > 0, size.height > 0 else { return }
        hosting.frame = CGRect(origin: .zero, size: size)

        let origin = NSPoint(x: screenPoint.x - size.width / 2,
                             y: screenPoint.y - size.height / 2)
        let panel = NSPanel(
            contentRect: CGRect(origin: origin, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.appearance = appearance
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        panel.isReleasedWhenClosed = false
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .transient]
        panel.contentView = hosting
        panel.orderFront(nil)
        panel.invalidateShadow()
        self.panel = panel
    }

    func move(to screenPoint: NSPoint) {
        guard let panel else { return }
        let size = panel.frame.size
        panel.setFrameOrigin(NSPoint(x: screenPoint.x - size.width / 2,
                                     y: screenPoint.y - size.height / 2))
    }

    func hide() {
        guard let panel else { return }
        panel.orderOut(nil)
        panel.contentView = nil
        panel.close()
        self.panel = nil
    }
}

private struct PaneDragChipView: View {
    let session: Session
    @ObservedObject var store: TermioStore
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 7) {
            PaneCardIcon(session: session, store: store)
                .frame(width: 14)
            Text(PaneCard.chipTitle(for: session, store: store))
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: 220, alignment: .leading)
        }
        .padding(.horizontal, 12)
        .frame(height: 30)
        .background(.regularMaterial, in: Capsule())
        .overlay {
            Capsule()
                .strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0.16 : 0.12), lineWidth: 0.5)
        }
        .fixedSize()
    }
}

// MARK: - Child-window drop slot overlay

@MainActor @Observable
private final class PaneDropIndicatorModel {
    var rect: CGRect = .zero
    var zone: PaneDropZone?
    var isVisible = false
}

/// Child `NSPanel` pinned above the main window's content area that draws the
/// animated drop-slot highlight. Living in a child window keeps the highlight
/// cleanly above Metal terminal surfaces without a repaint pump.
@MainActor
private final class PaneDropIndicatorPanel {
    private var panel: NSPanel?
    private weak var parentWindow: NSWindow?
    private let model = PaneDropIndicatorModel()

    func attach(to window: NSWindow) {
        detach()
        guard let contentView = window.contentView else { return }
        let contentInWindow = contentView.convert(contentView.bounds, to: nil)
        let screenRect = window.convertToScreen(contentInWindow)

        model.rect = .zero
        model.zone = nil
        model.isVisible = false

        let hosting = NSHostingView(rootView: PaneDropIndicatorOverlay(model: model))
        hosting.appearance = window.effectiveAppearance
        hosting.frame = CGRect(origin: .zero, size: screenRect.size)
        hosting.autoresizingMask = [.width, .height]

        let panel = NSPanel(
            contentRect: screenRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.appearance = window.effectiveAppearance
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .transient]
        panel.contentView = hosting

        window.addChildWindow(panel, ordered: .above)
        panel.orderFront(nil)
        self.panel = panel
        self.parentWindow = window
    }

    func show(rect: CGRect, zone: PaneDropZone, in window: NSWindow) {
        guard let panel, let contentView = window.contentView else { return }
        let contentInWindow = contentView.convert(contentView.bounds, to: nil)
        let screenRect = window.convertToScreen(contentInWindow)
        if panel.frame != screenRect {
            panel.setFrame(screenRect, display: false)
        }
        if !model.isVisible {
            // Snap to the initial slot before fading in so it never glides from (0, 0).
            var snap = Transaction()
            snap.disablesAnimations = true
            withTransaction(snap) {
                model.rect = rect
                model.zone = zone
            }
            withAnimation(PaneDropSlotStyle.motion) {
                model.isVisible = true
            }
        } else {
            withAnimation(PaneDropSlotStyle.motion) {
                model.rect = rect
                model.zone = zone
            }
        }
    }

    func hide() {
        guard model.isVisible else { return }
        withAnimation(PaneDropSlotStyle.motion) {
            model.isVisible = false
        }
    }

    func detach() {
        if let panel, let parentWindow {
            parentWindow.removeChildWindow(panel)
        }
        if let panel {
            panel.orderOut(nil)
            panel.contentView = nil
            panel.close()
        }
        panel = nil
        parentWindow = nil
        model.isVisible = false
        model.zone = nil
        model.rect = .zero
    }
}

/// Shared visual tokens for the rounded drop-slot highlight used by both pane
/// rearrange (`PaneDropIndicatorOverlay`) and sidebar-to-pane drops (`PaneDropWash`).
enum PaneDropSlotStyle {
    /// Rex's fast ease-out curve for drop-slot glides (`cubic-bezier(0.2, 0.9, 0.3, 1.0)`, 160 ms).
    static var motion: Animation? {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return nil }
        return .timingCurve(0.2, 0.9, 0.3, 1.0, duration: 0.16)
    }

    static func fillColor(for scheme: ColorScheme) -> Color {
        Color.accentColor.opacity(scheme == .dark ? 0.22 : 0.16)
    }

    static func strokeColor(for scheme: ColorScheme) -> Color {
        Color.accentColor.opacity(scheme == .dark ? 0.90 : 0.85)
    }

    static let strokeWidth: CGFloat = 1.5
}

private struct PaneDropIndicatorOverlay: View {
    let model: PaneDropIndicatorModel
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: PaneCard.dropSlotCornerRadius, style: .continuous)
        ZStack(alignment: .topLeading) {
            Color.clear
            if model.rect.width > 0, model.rect.height > 0 {
                ZStack {
                    shape.fill(PaneDropSlotStyle.fillColor(for: colorScheme))
                    shape.strokeBorder(PaneDropSlotStyle.strokeColor(for: colorScheme),
                                       lineWidth: PaneDropSlotStyle.strokeWidth)
                    if model.zone == .center {
                        swapBadge
                            .transition(.opacity.combined(with: .scale(scale: 0.92)))
                    }
                }
                .frame(width: model.rect.width, height: model.rect.height)
                .position(x: model.rect.midX, y: model.rect.midY)
                .opacity(model.isVisible ? 1 : 0)
            }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }

    private var swapBadge: some View {
        HStack(spacing: 5) {
            Image(systemName: "arrow.left.arrow.right")
                .font(.system(size: 11, weight: .semibold))
            Text(localized("Swap"))
                .font(.system(size: 12, weight: .medium))
        }
        .foregroundStyle(.primary)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(.regularMaterial, in: Capsule())
        .overlay {
            Capsule()
                .strokeBorder(Color.accentColor.opacity(0.45), lineWidth: 0.75)
        }
        .shadow(color: .black.opacity(0.18), radius: 8, y: 2)
    }
}
