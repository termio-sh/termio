import SwiftUI

/// The body of a tool tab: a card in the split tree that shows a tool instead of a
/// terminal. Each tab owns its list and the file or diff it opened,
/// so two tabs never share a selection, and a tab keeps both while another card
/// has focus.
///
/// The list fills the card until something opens; then it narrows to a column and
/// the file or diff takes the rest, the way GitHub Desktop lays out Changes.
struct ToolTabView: View {
    @EnvironmentObject var store: TermioStore
    @EnvironmentObject var settings: AppSettings
    let session: Session
    let kind: ToolKind
    /// Whether the card is on screen. A hidden group's tabs stay mounted, and let
    /// their watches and git refreshes go until they are shown again.
    let isVisible: Bool
    /// The inactive-card fade, applied to the contents over an opaque background.
    var fade: Double = 1

    private var openFile: URL? { store.toolDetails[session.id]?.file }
    private var openDiff: GitDiffRequest? { store.toolDetails[session.id]?.diff }
    private var openIssue: IssueSummary? { store.toolDetails[session.id]?.issue }

    private func update(_ change: (inout ToolDetail) -> Void) {
        var detail = store.toolDetails[session.id] ?? ToolDetail()
        change(&detail)
        store.toolDetails[session.id] = detail
    }
    @AppStorage("toolTabListWidth") private var listWidth: Double = 280
    /// The top tile's share of the height when two files are split.
    @AppStorage("toolTabSplitFraction") private var splitFraction: Double = 0.5
    @State private var splitAnchor: Double?
    @State private var dragAnchor: Double?
    /// A drag of the list's edge past `collapseWidth`: the list hides when it ends.
    @State private var listCollapsing = false
    /// A drag from a hidden list's edge past `collapseWidth`: the list shows when it ends.
    @State private var listRevealing = false
    /// The tile under the pointer, which shows its ×.
    @State private var hoveredTile: URL?

    private static let minListWidth: CGFloat = 200
    private static let minDetailWidth: CGFloat = 280
    /// How narrow a drag must make the list before it snaps shut, as a sidebar does.
    private static let collapseWidth: CGFloat = 120

    private var checkout: Checkout? { store.checkout(forSession: session.id) }

    @Environment(\.readerZen) private var zen

    /// A zoomed reader hides the list too, without changing what the tab remembers.
    private var listHidden: Bool { zen || store.toolListHidden.contains(session.id) }

    private var listToggle: DetailToolList {
        let id = session.id
        return DetailToolList(isVisible: !listHidden) { [weak store] visible in
            guard let store else { return }
            Self.setList(visible: visible, in: id, store: store)
        }
    }

    /// Hides or shows tab `id`'s list. Shared by the glyph in a tile's header and the one in
    /// the card's header, which a single file lifts its header into.
    static func setList(visible: Bool, in id: Session.ID, store: TermioStore) {
        withAnimation(.easeOut(duration: 0.2)) {
            if visible { store.toolListHidden.remove(id) } else { store.toolListHidden.insert(id) }
        }
        // The list stays mounted under the file: keys sent to it would move its
        // selection and open files nobody sees.
        guard !visible else { return }
        releaseListFocus(in: id, store: store)
    }

    /// Hands the keyboard from a list that just went out of sight to the file on screen.
    static func releaseListFocus(in id: Session.ID, store: TermioStore) {
        let active = store.toolDetails[id]?.active
        DispatchQueue.main.async {
            if let active { TileClickWatcher.moveFocus(in: id, to: active, fromList: true) }
            // What moveFocus cannot place, such as the Changes list no tab records.
            TileClickWatcher.releaseCoveredFocus(in: id)
        }
    }

    var body: some View {
        GeometryReader { geometry in
            let detailOpen = openFile != nil || openDiff != nil || openIssue != nil
            // A hidden list gives the detail the whole card, the way a narrow card does,
            // and comes back by itself once the detail closes.
            let room = geometry.size.width >= Self.minListWidth + Self.minDetailWidth
            let fits = room && !listHidden
            let width = min(max(Self.minListWidth, CGFloat(listWidth)),
                            max(Self.minListWidth, geometry.size.width - Self.minDetailWidth))
            // The list stays mounted under a detail that covers it, so a narrow card
            // keeps the tree's open folders and scroll, as the panel does.
            ZStack(alignment: .topLeading) {
                list(beside: detailOpen && fits)
                    .frame(width: detailOpen && fits ? width : geometry.size.width)
                    .frame(maxHeight: .infinity)
                    .opacity(listCollapsing ? 0.4 : 1)
                    .allowsHitTesting(!detailOpen || fits)
                    .accessibilityHidden(detailOpen && !fits)
                if detailOpen {
                    HStack(spacing: 0) {
                        if fits { divider(shown: width, maxWidth: geometry.size.width - Self.minDetailWidth) }
                        detail(roomForTwoColumns: geometry.size.width - width >= 900)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(Color(nsColor: settings.terminalBackgroundColor))
                            .overlay(alignment: .leading) {
                                // A hidden list comes back the way it left: by its edge.
                                if room, listHidden, !zen {
                                    edgeHandle(maxWidth: geometry.size.width - Self.minDetailWidth)
                                }
                            }
                    }
                    .padding(.leading, fits ? width : 0)
                }
            }
            .opacity(fade)
        }
        .background(Color(nsColor: settings.terminalBackgroundColor))
        .background(ToolTabAnchor(sessionID: session.id,
                                  isSelected: store.selectedSessionID == session.id,
                                  isVisible: isVisible))
        .environment(\.gitDetail, kind == .changes ? gitDetail : nil)
        .environment(\.detailClose, close)
        .environment(\.detailShowsListToggle, false)
        // A zoomed reader keeps the list away; a switch that cannot bring it back is not shown.
        .environment(\.detailToolList, zen ? nil : listToggle)
        .environment(\.detailShowsClose, false)
        .environment(\.detailOwner, session.id)
        // Zen covers the list the way hiding it does, so the keyboard leaves it the same way.
        .onChange(of: zen) { _, zen in
            if zen { Self.releaseListFocus(in: session.id, store: store) }
        }
        .environment(\.detailTakesFind, store.selectedSessionID == session.id)
    }

    /// `beside`: the list shares the card with an open file, so its header row hides it.
    @ViewBuilder
    private func list(beside: Bool) -> some View {
        switch kind {
        case .files:
            FileBrowserView(onQuickLook: {}, onActivate: { open($0) },
                            tile: FilesTile(checkout: checkout, openFile: openFile,
                                            openRemote: { path, name, provider in
                                                store.openRemoteFile(inTool: session.id, path: path,
                                                                     name: name, provider: provider)
                                            },
                                            isShown: isVisible,
                                            hideList: beside ? { [weak store, id = session.id] in
                                                guard let store else { return }
                                                Self.setList(visible: false, in: id, store: store)
                                            } : nil))
                .environmentObject(store.toolBrowserState(for: session.id))
        case .search:
            search
        case .changes:
            changes
        case .issues:
            issues
        case .simulator:
            SimulatorPane()
        case .setup:
            // Drawn by `SetupTabView`, which `TerminalPane` mounts in place of this view.
            EmptyView()
        }
    }

    /// The same search the panel ran: the daemon that owns the checkout answers it,
    /// this Mac's or a device's. A hit opens beside the results, as a file does in Files.
    @ViewBuilder
    private var search: some View {
        if let checkout, let root = checkout.root {
            let provider = DeviceFileProvider(route: checkout.isOnAnotherDevice ? checkout.device.route : .local,
                                              root: root)
            FileSearchView(scope: checkout.isOnAnotherDevice
                               ? .device(provider, host: checkout.device.name, root: root)
                               : .thisMac(provider, URL(fileURLWithPath: root)),
                           onDismiss: {},
                           mayTakeFocus: { [weak store, id = session.id] in
                               guard let store else { return false }
                               return Self.searchMayTakeFocus(id, store: store)
                           },
                           isFrontmost: isVisible && Self.searchMayTakeFocus(session.id, store: store))
                .id(checkout.deviceIdentity + "\u{1f}" + root)
        } else {
            noFolder
        }
    }

    @ViewBuilder
    private var issues: some View {
        if let checkout, checkout.isOnAnotherDevice {
            PaneEmptyState(checkout.root.map { "\(checkout.device.name):\($0)" } ?? checkout.device.name,
                           icon: .serverStack,
                           message: localized("\(ToolKind.issues.title) isn’t available on this machine yet."))
        } else if let root = checkout?.localRoot {
            let id = session.id
            IssuesView(repoRoot: root, openDetail: Binding(
                get: { [weak store] in store?.toolDetails[id]?.issue },
                set: { [weak store] item in store?.toolDetails[id, default: ToolDetail()].issue = item }),
                onModel: { [weak store] model in
                    guard let store else { return }
                    // A remount builds a new model: it keeps the kind, filters and last
                    // open row, as the panel's registry does.
                    if let outgoing = store.toolIssuesModels[id], outgoing !== model {
                        model.query = outgoing.query
                        model.openItem = outgoing.openItem
                    }
                    store.toolIssuesModels[id] = model
                })
                .id(root)
        } else {
            noFolder
        }
    }

    /// The search field takes the keyboard only while its tab is selected and on screen,
    /// and nothing is open over the results: a file or diff someone is reading keeps it.
    private static func searchMayTakeFocus(_ id: Session.ID, store: TermioStore) -> Bool {
        guard store.selectedSessionID == id, store.isPaneOnScreen(id) else { return false }
        let detail = store.toolDetails[id]
        return detail?.files.isEmpty ?? true && detail?.diff == nil
    }

    private var noFolder: some View {
        PaneEmptyState(localized("No Folder"), icon: .folder,
                       message: localized("This tab has no folder to read."))
    }

    @ViewBuilder
    private var changes: some View {
        if let checkout, let root = checkout.root {
            let device = checkout.isOnAnotherDevice ? checkout.device.route : nil
            let id = session.id
            GitChangesView(repoRoot: root, device: device, changeCount: .constant(0),
                           isPaneVisible: { [weak store] in store?.isPaneOnScreen(id) ?? false })
                .id(checkout.deviceIdentity + "\u{1f}" + root)
        } else {
            noFolder
        }
    }

    private var gitDetail: GitDetail {
        GitDetail(isVisible: isVisible, diff: openDiff, file: openFile,
                  setDiff: { request in
                      update {
                          $0.diff = request
                          if request != nil { $0.removeFiles() }
                      }
                  },
                  openFile: { open($0) })
    }

    private func open(_ url: URL) {
        store.openFile(url, inTool: session.id)
    }

    private func close() {
        store.closeToolDetail(session.id)
    }

    @ViewBuilder
    private func detail(roomForTwoColumns: Bool) -> some View {
        if let request = openDiff {
            GitDiffView(request: request, settings: settings, onClose: close,
                        onNavigate: { request in update { $0.diff = request } }, roomForTwoColumns: roomForTwoColumns)
                .id(request)
        } else if let item = openIssue, let model = store.toolIssuesModels[session.id] {
            IssueDetailView(item: item, model: model, settings: settings, onBack: close)
                .id(item.number)
        } else if let detail = store.toolDetails[session.id], !detail.files.isEmpty {
            let id = session.id
            stack(detail)
                .onChange(of: detail.active) { _, _ in
                    // After layout, so the tile that just took the card has its frame.
                    DispatchQueue.main.async { [weak store] in
                        guard let store, let detail = store.toolDetails[id], let active = detail.active else { return }
                        let covered = store.toolListHidden.contains(id)
                        TileClickWatcher.moveFocus(in: id, to: active, fromList: covered)
                        if covered { TileClickWatcher.releaseCoveredFocus(in: id) }
                    }
                }
        }
    }

    /// The open files: folded rows on top, then one tile, or two with a sash between.
    private func stack(_ detail: ToolDetail) -> some View {
        VStack(spacing: 0) {
            if !detail.folded.isEmpty, !zen {
                foldedRows(detail.folded)
            }
            GeometryReader { geometry in
                // One ForEach keyed by file, so splitting and folding keep the surviving
                // editor, with its undo, selection and Source/Preview mode.
                let split = detail.shown.count > 1
                let top = (geometry.size.height - 1) * CGFloat(splitFraction)
                VStack(spacing: 0) {
                    ForEach(Array(detail.shown.enumerated()), id: \.element) { index, url in
                        tile(url, detail: detail, isFirst: index == 0)
                            .frame(height: split && index == 0 ? max(0, top) : nil)
                        if split, index == 0 { tileDivider(height: geometry.size.height) }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func tile(_ url: URL, detail: ToolDetail, isFirst: Bool) -> some View {
        if let file = detail.file(url) {
            let id = session.id
            let isActive = detail.active == url
            let isSplit = detail.shown.count > 1
            fileView(file)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                // The tile Find and Esc act on is drawn at full ink; its partner fades
                // the way an unfocused card does.
                .opacity(isSplit && !isActive ? 0.72 : 1)
                .onHover { inside in
                    if inside { hoveredTile = url } else if hoveredTile == url { hoveredTile = nil }
                }
                .background(TileClickWatcher(owner: id, url: url, isActive: isActive,
                                                isVisible: isVisible) { [weak store] in
                    guard let store, store.toolDetails[id]?.active != url else { return }
                    // A click on the tile's header takes no keyboard of its own, so the
                    // other tile's editor would keep the typing meant for this one.
                    TileClickWatcher.moveFocus(in: id, to: url)
                    store.toolDetails[id]?.active = url
                })
                .environment(\.detailClose, { [weak store] in store?.closeToolFile(url, inTool: id) })
                .environment(\.detailShowsClose, isSplit || (kind != .files && detail.files.count > 1))
                .environment(\.detailTakesFind, store.selectedSessionID == id && isActive)
                // Shown, the list hides from its own header row; hidden, it comes back from here.
                .environment(\.detailToolList, !zen && isFirst && (kind != .files || listHidden) ? listToggle : nil)
                // One file draws its header in the card's row (`ToolCardFileHeader`).
                .environment(\.detailLiftsHeader, detail.showsOneFile && kind == .files)
                .environment(\.detailTileActions, DetailTileActions(
                    canFold: isSplit,
                    revealsClose: hoveredTile == url,
                    fold: { [weak store] in
                        withAnimation(.easeOut(duration: 0.2)) { store?.toolDetails[id]?.fold(url) }
                    }))
        }
    }

    @ViewBuilder
    private func fileView(_ file: ToolFile) -> some View {
        let url = file.url
        // The panel's rule: a local file may preview as web content, a copy from
        // another machine is shown as source.
        let allowsActive = !file.isRemoteCopy
        if FileActivation.isPreviewable(url), !FileActivation.isWebPage(url),
           allowsActive || !FileActivation.isActiveWebContent(url) {
            FilePreviewView(url: url, settings: settings,
                            displayName: file.displayName,
                            allowsWebFallback: allowsActive, addToChat: nil, canAddToChat: nil,
                            onClose: { closeTile(url) })
                .id(url)
        } else {
            FileEditorView(url: url, settings: settings,
                           readOnly: file.readOnly,
                           jumpLine: file.line,
                           displayName: file.displayName,
                           allowsWebPreview: allowsActive,
                           onClose: { closeTile(url) })
                // A buffer that turns writable reloads from disk first: the copy it held
                // while read-only may be older than what another tab saved.
                .id("\(url.path)|\(file.readOnly)")
        }
    }

    /// A file's own Esc: a zoomed reader unzooms before the file closes.
    private func closeTile(_ url: URL) {
        if store.zenSessionID == session.id {
            store.toggleSelectedPaneZoom()
        } else {
            store.closeToolTile(url, inTool: session.id)
        }
    }

    /// Each folded file as one row, its name and the words that bring it back. The rows
    /// scroll past four, so a long session never squeezes the tiles.
    private func foldedRows(_ files: [ToolFile]) -> some View {
        ScrollView(.vertical) {
            VStack(spacing: 0) {
                ForEach(files, id: \.url) { file in
                    FoldedFileRow(file: file,
                                  open: { withAnimation(.easeOut(duration: 0.2)) { store.showToolFile(file, inTool: session.id) } },
                                  split: { withAnimation(.easeOut(duration: 0.2)) { store.splitToolFile(file.url, inTool: session.id) } },
                                  close: { store.closeToolFile(file.url, inTool: session.id) })
                }
            }
        }
        .scrollIndicators(.never)
        .frame(height: CGFloat(min(files.count, 4)) * FoldedFileRow.height)
        .overlay(alignment: .bottom) { Rectangle().fill(Color.primary.opacity(0.08)).frame(height: 1) }
    }

    private func tileDivider(height: CGFloat) -> some View {
        Rectangle()
            .fill(Color.primary.opacity(0.08))
            .frame(height: 1)
            .overlay {
                SashHandle(
                    axis: .horizontal,
                    onBegin: { splitAnchor = splitFraction },
                    onChange: { delta in
                        guard let start = splitAnchor, height > 0 else { return }
                        splitFraction = min(0.85, max(0.15, start + Double(delta / height)))
                    },
                    onEnd: { splitAnchor = nil },
                    onDoubleClick: { splitFraction = 0.5 })
                    .frame(height: 10)
            }
    }

    /// The seam between the list and the detail: an invisible grab strip, as in the panel.
    /// `shown` is the width the list is drawn at, which a narrow card clamps below the stored one.
    private func divider(shown: CGFloat, maxWidth: CGFloat) -> some View {
        Rectangle()
            .fill(Color.primary.opacity(0.08))
            .frame(width: 1)
            .overlay {
                SashHandle(
                    axis: .vertical,
                    onBegin: { dragAnchor = Double(shown) },
                    onChange: { delta in
                        guard let start = dragAnchor else { return }
                        let wanted = CGFloat(start) + delta
                        listCollapsing = wanted < Self.collapseWidth
                        listWidth = Double(max(Self.minListWidth, min(wanted, maxWidth)))
                    },
                    onEnd: {
                        dragAnchor = nil
                        if listCollapsing {
                            listCollapsing = false
                            Self.setList(visible: false, in: session.id, store: store)
                        }
                    },
                    onDoubleClick: { listWidth = 280 })
                    .frame(width: 10)
            }
    }

    /// The grab strip a hidden list leaves at the detail's leading edge. Dragged past
    /// `collapseWidth`, the list comes back at that width.
    private func edgeHandle(maxWidth: CGFloat) -> some View {
        Rectangle()
            .fill(Color.primary.opacity(listRevealing ? 0.25 : 0))
            .frame(width: 1)
            .frame(maxHeight: .infinity)
            .overlay {
                SashHandle(
                    axis: .vertical,
                    onBegin: { listRevealing = false },
                    onChange: { delta in
                        listRevealing = delta >= Self.collapseWidth
                        if listRevealing { listWidth = Double(max(Self.minListWidth, min(delta, maxWidth))) }
                    },
                    onEnd: {
                        guard listRevealing else { return }
                        listRevealing = false
                        Self.setList(visible: true, in: session.id, store: store)
                    },
                    onDoubleClick: { Self.setList(visible: true, in: session.id, store: store) })
                    .frame(width: 8)
                    .offset(x: 3)
            }
    }
}

/// Marks where a tool tab sits in its window, so selecting the tab can tell
/// whether the view holding the keyboard is the tab's own (its tree, its editor)
/// or something it should take the keyboard from: a terminal, or another tab.
struct ToolTabAnchor: NSViewRepresentable {
    let sessionID: Session.ID
    let isSelected: Bool
    /// A hidden group's tabs keep their frames, under the cards on screen: only a
    /// visible tab can own a view by where it sits.
    let isVisible: Bool

    @MainActor private static var views: [Session.ID: WeakView] = [:]

    private final class WeakView {
        weak var view: NSView?
        let isSelected: Bool
        let isVisible: Bool
        init(_ view: NSView, isSelected: Bool, isVisible: Bool) {
            self.view = view
            self.isSelected = isSelected
            self.isVisible = isVisible
        }
    }

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        Self.views[sessionID] = WeakView(view, isSelected: isSelected, isVisible: isVisible)
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        Self.views[sessionID] = WeakView(view, isSelected: isSelected, isVisible: isVisible)
    }

    /// Every tool tab's body in `window`, as drag and drop reads cards.
    @MainActor static func anchors(in window: NSWindow?) -> [(view: NSView, id: Session.ID)] {
        views.compactMap { id, entry in
            guard let anchor = entry.view, anchor.window === window, window != nil else { return nil }
            return (anchor, id)
        }
    }

    /// The visible tool tab whose body holds `point`, in window coordinates.
    @MainActor static func visibleTab(at point: NSPoint, in window: NSWindow) -> Session.ID? {
        views.first { _, entry in
            guard entry.isVisible, let anchor = entry.view, anchor.window === window else { return false }
            return reach(of: anchor).contains(point)
        }?.key
    }

    /// The tool tab each detail view was made in, recorded when it is made: where a
    /// view sits on screen cannot say which tab owns it, since hidden groups overlap.
    @MainActor private static let owners = NSMapTable<NSView, NSUUID>.weakToStrongObjects()

    /// Whether tool tab `id` is the selected tab and on screen.
    @MainActor static func isFocused(_ id: Session.ID) -> Bool {
        guard let entry = views[id] else { return false }
        return entry.isSelected && entry.isVisible && entry.view != nil
    }

    /// The views recorded as made in tool tab `id`.
    @MainActor static func views(ownedBy id: Session.ID) -> [NSView] {
        (owners.keyEnumerator().allObjects as? [NSView] ?? []).filter { owners.object(forKey: $0) as UUID? == id }
    }

    @MainActor static func own(_ view: NSView, by owner: Session.ID?) {
        if let owner { owners.setObject(owner as NSUUID, forKey: view) } else { owners.removeObject(forKey: view) }
    }

    /// Whether a view that wants the keyboard once it has loaded may take it: a
    /// view made in a tool tab only while that tab is selected and on screen.
    @MainActor static func mayTakeFocus(_ view: NSView) -> Bool {
        guard let owner = owners.object(forKey: view) as UUID? else { return true }
        guard let entry = views[owner] else { return false }
        return entry.isSelected && entry.isVisible && !TileClickWatcher.inactiveTile(of: owner, holds: view)
    }

    /// The tab's body and the card header above it, in window coordinates: one open file's
    /// controls ride that header (`ToolCardFileHeader`), and a click there is the tab's.
    @MainActor private static func reach(of anchor: NSView) -> CGRect {
        var frame = anchor.convert(anchor.bounds, to: nil)
        // Window coordinates grow upward, so the header band is above maxY.
        frame.size.height += PaneCard.headerHeight
        return frame
    }

    @MainActor private static func contains(_ view: NSView, anchor: NSView) -> Bool {
        let frame = reach(of: anchor)
        let held = view.convert(view.bounds, to: nil)
        return frame.contains(CGPoint(x: held.midX, y: held.midY))
    }

    /// Whether `responder` belongs to the tab, by the owner recorded for it or a view
    /// above it. A view no tab records — a find field, say — counts as the tab's only
    /// when a click in the tab just selected it: by position alone, a hidden tab's
    /// field at the same spot would pass.
    @MainActor static func contains(_ responder: NSView, in id: Session.ID, clicked: Bool) -> Bool {
        var view: NSView? = responder
        while let current = view {
            if let owner = owners.object(forKey: current) as UUID? { return owner == id }
            view = current.superview
        }
        guard clicked, let anchor = views[id]?.view, anchor.window === responder.window else { return false }
        return contains(responder, anchor: anchor)
    }

}

/// A file folded to its tag: the name, then Split and Close. A click on the name
/// opens it in the active tile's place.
private struct FoldedFileRow: View {
    static let height: CGFloat = 28
    let file: ToolFile
    let open: () -> Void
    let split: () -> Void
    let close: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 8) {
            Button(action: open) {
                Text(file.displayName ?? file.url.lastPathComponent)
                    .font(.system(size: 12))
                    .foregroundStyle(hovering ? .primary : .secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(file.url.path)
            DetailChromeButton(icon: .layoutRows, help: "Split", action: split)
            // Shown on hover, as a tab's × is: at rest the rows read as names.
            DetailChromeButton(icon: .close, help: "Close", action: close)
                .opacity(hovering ? 1 : 0)
        }
        .padding(.leading, 12)
        .padding(.trailing, 8)
        .frame(height: Self.height)
        .onHover { hovering = $0 }
    }
}

/// Reports a mouse-down inside its bounds without taking it, so a click in a tile's
/// text or PDF view, which AppKit hands to that view, still makes the tile active.
/// It also lets a view that loads late in the inactive tile know not to take the keyboard.
struct TileClickWatcher: NSViewRepresentable {
    let owner: Session.ID
    let url: URL
    let isActive: Bool
    let isVisible: Bool
    let onClick: () -> Void

    @MainActor static let watchers = NSHashTable<WatcherView>.weakObjects()

    /// The tile of `owner`'s stack that `view` sits in. A text view is as tall as its
    /// document, so the part on screen places it, not its bounds.
    @MainActor private static func center(of view: NSView) -> CGPoint {
        let held = view.convert(view.visibleRect, to: nil)
        return CGPoint(x: held.midX, y: held.midY)
    }

    @MainActor private static func holds(_ watcher: WatcherView, _ view: NSView) -> Bool {
        watcher.window === view.window && watcher.convert(watcher.bounds, to: nil).contains(center(of: view))
    }

    @MainActor private static func tiles(of owner: Session.ID) -> [WatcherView] {
        watchers.allObjects.filter { $0.owner == owner && $0.window != nil && $0.isTabVisible }
    }

    /// Whether `view` may not take the keyboard for its tile: it sits in an inactive tile.
    @MainActor static func inactiveTile(of owner: Session.ID, holds view: NSView) -> Bool {
        guard view.window != nil else { return false }
        return tiles(of: owner).first { holds($0, view) }.map { !$0.isActive } ?? false
    }

    /// Moves the keyboard to the tile `kept` when the tab holds it anywhere else: a tile made
    /// active by its header or by an open would otherwise leave the typing and Esc with the
    /// other editor. The keyboard lands only on a view drawn on
    /// top in that tile, never on the list a hidden column leaves mounted beneath it.
    /// `fromList` also takes it from the list, when hiding the list covers it.
    @MainActor static func moveFocus(in owner: Session.ID, to kept: URL, fromList: Bool = false) {
        // A tab in the back finishing a read never touches the keyboard of the one in front.
        guard ToolTabAnchor.isFocused(owner), let target = tiles(of: owner).first(where: { $0.url == kept }),
              let window = target.window,
              let responder = window.firstResponder as? NSView,
              // The covered list lies inside the tile it sits under, but not on top of it.
              !holds(target, responder) || (fromList && !isOnTop(responder)) else { return }
        // Another tile's view, its Find field included, which no tab records; or one with no
        // height. The list keeps the keyboard it has unless it is being hidden:
        // a click there opens a file without leaving the list.
        let inOtherTile = tiles(of: owner).contains { holds($0, responder) }
        let owned = ToolTabAnchor.contains(responder, in: owner, clicked: false)
        guard (inOtherTile && !holds(target, responder)) || (owned && (responder.visibleRect.isEmpty || fromList))
        else { return }
        let landing = ToolTabAnchor.views(ownedBy: owner).first { view in
            view.window === window && view.acceptsFirstResponder && !view.isHiddenOrHasHiddenAncestor
                && holds(target, view) && isOnTop(view)
        }
        window.makeFirstResponder(landing)
    }

    /// Clears the keyboard from a view of tab `owner` that something now covers: a diff
    /// has no tile to hand it to, and the covered list must not keep it.
    @MainActor static func releaseCoveredFocus(in owner: Session.ID) {
        guard ToolTabAnchor.isFocused(owner) else { return }
        for window in NSApp.windows {
            // By position too: the Changes list is a SwiftUI list no tab records.
            guard let responder = window.firstResponder as? NSView,
                  ToolTabAnchor.contains(responder, in: owner, clicked: true),
                  !isOnTop(responder) else { continue }
            window.makeFirstResponder(nil)
        }
    }

    @MainActor private static func isOnTop(_ view: NSView) -> Bool {
        guard let content = view.window?.contentView, let frame = content.superview else { return false }
        let point = frame.convert(center(of: view), from: nil)
        guard let hit = content.hitTest(point) else { return false }
        return hit === view || hit.isDescendant(of: view)
    }

    func makeNSView(context: Context) -> WatcherView {
        let view = WatcherView()
        update(view)
        Self.watchers.add(view)
        return view
    }

    func updateNSView(_ view: WatcherView, context: Context) {
        update(view)
    }

    private func update(_ view: WatcherView) {
        view.owner = owner
        view.url = url
        view.isActive = isActive
        view.isTabVisible = isVisible
        view.onClick = onClick
    }

    static func dismantleNSView(_ view: WatcherView, coordinator: ()) {
        view.stop()
    }

    final class WatcherView: NSView {
        var owner: Session.ID?
        var url: URL?
        var isActive = true
        /// A hidden group's tabs keep their frames under the cards on screen.
        var isTabVisible = true
        var onClick: (() -> Void)?
        private var monitor: Any?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
                if let self, self.isTabVisible, let window = self.window, event.window === window,
                   self.bounds.contains(self.convert(event.locationInWindow, from: nil)) {
                    self.onClick?()
                }
                return event
            }
        }

        func stop() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }
    }
}

/// The rest of a Files card's header row while the tab holds one file: past the card's
/// title, the file's name in a chip with its ×, the file's save state, and its own controls
/// before the card's buttons. The file then draws no header of its own, so the card has one
/// row and the file runs to the top. Its empty run stays the card's, for the window drag,
/// the menu and the grab handle.
struct ToolCardFileHeader: View {
    @EnvironmentObject var store: TermioStore
    let sessionID: Session.ID
    let lifted: LiftedDetailHeader?
    let cardWidth: CGFloat
    let publishesGeometry: Bool
    @State private var hoveringChip = false
    /// Who published the run, so a header leaving clears only its own.
    @State private var token = UUID()

    private static let space = "toolCardFileHeader"

    var body: some View {
        let geometry = PaneCardGeometry.shared
        let titleEnd = geometry.titleMaxX(sessionID) ?? PaneCard.iconSlotEnd(notchWidth: 0)
        let controlsStart = geometry.controlsMinX(sessionID) ?? cardWidth
        if let file = store.toolDetails[sessionID]?.activeFile {
            let leading = titleEnd + 6
            let trailing = max(0, cardWidth - controlsStart) + 6
            // The name truncates first. Past that the file's controls leave the row, which
            // never runs under the card's buttons, where a cut-off control would still take clicks.
            ViewThatFits(in: .horizontal) {
                row(file, controls: true)
                row(file, controls: false)
                // Too narrow for even the name: nothing, rather than a cut-off × that would
                // still take the clicks of the card's buttons beside it.
                Color.clear.frame(width: 0)
                    .onAppear {
                        // No controls in the row: the grab handle may use all of it.
                        if publishesGeometry { PaneCardGeometry.shared.setLiftedRun(nil, for: sessionID, owner: token) }
                    }
            }
                .frame(width: max(0, cardWidth - leading - trailing), alignment: .leading)
                .clipped()
                .padding(.leading, leading)
                .frame(width: cardWidth, height: PaneCard.headerHeight, alignment: .leading)
            .coordinateSpace(.named(Self.space))
            .onDisappear {
                // A card that moved to another window may have published there already.
                if publishesGeometry { geometry.setLiftedRun(nil, for: sessionID, owner: token) }
            }
        }
    }

    private func row(_ file: ToolFile, controls: Bool) -> some View {
        HStack(spacing: 6) {
            // The card title's own glyph size and ink, so the path reads as one line with it.
            HugeIconView(icon: .chevronRight, size: 11, color: .secondary)
            // Measured small, so the controls fit beside any name; laid out, it truncates.
            chip(file)
                .frame(idealWidth: 72)
                .layoutPriority(-1)
            lifted?.status
            Spacer(minLength: 8)
                .onGeometryChange(for: ClosedRange<CGFloat>.self) { proxy in
                    let frame = proxy.frame(in: .named(Self.space))
                    return frame.minX...max(frame.minX, frame.maxX)
                } action: { run in
                    guard publishesGeometry else { return }
                    PaneCardGeometry.shared.setLiftedRun(run, for: sessionID, owner: token)
                }
            if controls { lifted?.trailing.fixedSize() }
        }
    }

    /// The file's path as an editor's breadcrumb, one folder per step past the title's root,
    /// then the name and the × that closes it, in the card title's type: folders in quiet ink,
    /// the name in the folder name's weight. No fill and no coloured file mark, which nothing
    /// else in the row has. The × shows on hover, as a tab's does, and keeps its room so the
    /// name never moves.
    private func chip(_ file: ToolFile) -> some View {
        HStack(spacing: 6) {
            // Folders give up their room before the name does.
            HStack(spacing: 6) {
                ForEach(Array(folders(of: file).enumerated()), id: \.offset) { _, folder in
                    Text(folder)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    HugeIconView(icon: .chevronRight, size: 11, color: .secondary)
                }
            }
            .layoutPriority(-1)
            HStack(spacing: 2) {
                Text(file.displayName ?? file.url.lastPathComponent)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                DetailChromeButton(icon: .close, help: "Close File (Esc)") {
                    store.closeToolFile(file.url, inTool: sessionID)
                }
                .opacity(hoveringChip ? 1 : 0)
            }
        }
        .contentShape(Rectangle())
        .help(file.url.path)
        .onHover { hoveringChip = $0 }
    }

    /// The folders between the tab's checkout and the file, outermost first: none at its root
    /// and none for a copy from another machine, which names itself.
    private func folders(of file: ToolFile) -> [String] {
        guard file.displayName == nil, let root = store.checkout(forSession: sessionID)?.root else { return [] }
        let directory = file.url.deletingLastPathComponent().path
        guard directory.hasPrefix(root + "/") else { return [] }
        return directory.dropFirst(root.count + 1).split(separator: "/").map(String.init)
    }
}
