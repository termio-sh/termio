import SwiftUI
import AppKit

/// The right inspector's content: its list (file tree / search / changes / issues) beside any open
/// detail — a file editor or preview, a git diff, or a PR/issue. Every one of these
/// is a natural master–detail pair (tree ‖ editor, issue list ‖ conversation, changes ‖ diff), so
/// the list stays put in a narrow leading column and clicking an item only swaps the detail — no
/// drill-in / back round-trip. Details used to cover the terminal; they live here now, so the
/// terminal stays live while you read. Below `twoColumnMinWidth` the split would leave the detail
/// too cramped, so it degrades to detail-only (the list one tab-switch away), Mail-style. The
/// detail itself is not rendered here: `DockedDetailSlot` reserves its space and adopts the one
/// shared `DetailHost`, which the app delegate borrows while `store.inspectorMaximized`.
struct InspectorRoot: View {
    @EnvironmentObject var store: TermioStore
    let list: AnyView

    /// The leading list column's width once the detail sits beside it — a comfortable browse strip
    /// (Mail's message-list / VS Code's explorer proportions), not so wide it starves the detail.
    /// Persisted, so the drag-to-resize width survives relaunch, and shared across inspector panes.
    @AppStorage("inspectorListColumnWidth") private var listColumnWidth: Double = 240
    /// The list column's width when the divider drag began; nil when no drag is in flight.
    @State private var columnDragAnchor: Double?

    /// The default browse width a double-click on the divider snaps back to.
    private static let defaultListWidth: CGFloat = 240
    /// Drag bounds for the list column: wide enough to read a path, never so wide the detail starves.
    private static let minListWidth: CGFloat = 180
    private static let maxListWidth: CGFloat = 460
    /// Below this the list ‖ detail split leaves the detail too narrow, so the detail takes the whole
    /// panel and the list hides until the inspector is widened (or a tab switch brings it back).
    /// Read by the detail's list toggle too — it widens the panel to this rather than flipping a flag
    /// that a narrow inspector would swallow.
    static let twoColumnMinWidth: CGFloat = 600

    var body: some View {
        GeometryReader { geo in
            // Stays true while maximized: the slot keeps its place (empty, since the delegate is
            // holding the shared host over the whole content area) so restoring is a single
            // re-parent back into a view that is already laid out, with nothing to re-create.
            let showDetail = store.isDetailPresented
            // Two-column when there's room AND the user hasn't collapsed the list to focus the detail.
            let twoColumn = showDetail && geo.size.width >= Self.twoColumnMinWidth && !store.inspectorListCollapsed
            // Never let the column eat the detail on a narrow inspector: cap it to leave the detail at
            // least a readable strip, then clamp the persisted width into the drag bounds.
            let maxAllowed = max(Self.minListWidth, min(Self.maxListWidth, geo.size.width - 260))
            let width = max(Self.minListWidth, min(CGFloat(listColumnWidth), maxAllowed))
            // Whether the always-mounted list is fully hidden under the detail (narrow or
            // list-collapsed fallback) — inert to clicks and assistive tech, but still alive.
            let listCovered = showDetail && !twoColumn
            ZStack(alignment: .topLeading) {
                // The list is ALWAYS mounted at real size. `List(children:)` holds the file tree's
                // disclosure state inside the view, and both unmounting the list (the old narrow
                // detail-only branch) and squeezing it to zero width tear down its backing outline
                // view — the tree came back fully collapsed after closing a file. So the hidden
                // states keep the list laid out full-width and let the opaque detail cover it.
                // The frames are a single structural branch (nil = no-op) for the same reason: an
                // if/else between fixed-width and flexible would give the list two SwiftUI
                // identities, resetting the tree on the two-column ↔ full transition.
                HStack(spacing: 0) {
                    list
                        .frame(width: twoColumn ? width : nil)
                        .frame(maxWidth: twoColumn ? nil : .infinity)
                        .allowsHitTesting(!listCovered)
                        .accessibilityHidden(listCovered)
                    Spacer(minLength: 0)
                }
                // The detail overlays everything right of the list column (`InspectorDetailContent`
                // is opaque): beside the list in two-column, covering the whole panel — list still
                // alive beneath — in the narrow or list-collapsed fallbacks.
                if showDetail {
                    DockedDetailSlot()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .padding(.leading, twoColumn ? width + 1 : 0)
                        .transition(.opacity)
                }
                // The divider rides ABOVE the detail: it straddles the seam at `width`, and the
                // detail layer starts at `width + 1`, which would otherwise swallow the trailing
                // half of its 10pt grab strip — dragging from the detail side would miss.
                if twoColumn {
                    HStack(spacing: 0) {
                        Color.clear.frame(width: width).allowsHitTesting(false)
                        columnDivider(maxAllowed: maxAllowed)
                        Spacer(minLength: 0)
                    }
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            // The detail's header lives in its own hosting view and can't see this geometry, so the
            // store carries the one bit it needs. Only the threshold crossing is published, not the
            // width, so a divider drag doesn't wake every store observer on each frame.
            .onChange(of: geo.size.width >= Self.twoColumnMinWidth, initial: true) { _, fits in
                store.noteInspectorFitsTwoColumns(fits)
            }
            // Opening and closing a detail cross-fades over the list. Maximizing does not touch
            // this: the slot stays mounted through it, so there is nothing here to animate.
            .animation(.easeOut(duration: 0.12), value: store.isDetailPresented)
            .animation(.easeOut(duration: 0.12), value: twoColumn)
        }
    }

    /// The draggable seam between the list and the detail: no line, only an invisible grab strip.
    /// The pointer flips to the resize cursor on hover, the drag retunes the column width (clamped
    /// so neither side starves), and a double-click snaps back to the default.
    private func columnDivider(maxAllowed: CGFloat) -> some View {
        Color.clear
            .frame(width: 1)
            .overlay {
                SashHandle(
                    axis: .vertical,
                    onBegin: { columnDragAnchor = listColumnWidth },
                    onChange: { delta in
                        guard let start = columnDragAnchor else { return }
                        listColumnWidth = Double(max(Self.minListWidth,
                                                     min(CGFloat(start) + delta, maxAllowed)))
                    },
                    onEnd: { columnDragAnchor = nil },
                    onDoubleClick: { listColumnWidth = Double(Self.defaultListWidth) })
                    .frame(width: 10)
            }
    }
}

/// The one `NSHostingView` that renders whichever detail is open, moved between two parents rather
/// than built twice: the inspector's `DockedDetailSlot` and the app delegate's full-window position
/// while `store.inspectorMaximized`.
///
/// Two hosts would mean two SwiftUI trees, and maximizing would drop one and build the other from
/// nothing — which is what made the transition flash: the file was re-read behind a blank frame,
/// the Markdown reader built a fresh `WKWebView` and landed back at the top, the mode and find bar
/// reset, and the copy being dropped fired its `onDisappear` save flush. Re-parenting one `NSView`
/// inside one window keeps its view graph, so every `@State` and the live web view survive.
@MainActor
final class DetailHost {
    static let shared = DetailHost()
    private init() {}

    private(set) var view: NSHostingView<AnyView>?

    /// The inspector's slot, while one is mounted. The delegate hands the host back to it on
    /// restore; a weak reference because SwiftUI, not this object, decides when it goes away.
    weak var dockedSlot: NSView?

    /// The host, built on first use. Both parents ask for it through here, so whichever one needs
    /// it first creates it and the other finds the same instance.
    func view(store: TermioStore, settings: AppSettings, window: NSWindow?) -> NSHostingView<AnyView> {
        if let view { return view }
        // Measure the traffic lights rather than assuming their layout: a maximized detail's header
        // runs up into the titlebar, and where the buttons end is where its title may start.
        let buttonsEnd = window?.standardWindowButton(.zoomButton)?.frame.maxX ?? 70
        let host = NSHostingView(rootView: AnyView(
            DetailHostRoot(trafficLightsInset: buttonsEnd)
                .environmentObject(store)
                .environmentObject(settings)
                .chromeInk(settings)
        ))
        // No SwiftUI-derived sizing constraints: the host is sized by whichever parent holds it,
        // and the default `.standardBounds` options let auto layout satisfy the root view's ideal
        // size by resizing the *window* — which once crushed the whole window to a ~90pt strip.
        host.sizingOptions = []
        view = host
        return host
    }

    /// Puts the host in the inspector's slot, filling it. Re-parenting from the maximized position
    /// is this same single `addSubview`: the view is never left without a superview, so it never
    /// leaves the window and nothing inside it is torn down.
    func dock(in slot: NSView) {
        guard let view, view.superview !== slot else { return }
        view.translatesAutoresizingMaskIntoConstraints = false
        slot.addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: slot.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: slot.trailingAnchor),
            view.topAnchor.constraint(equalTo: slot.topAnchor),
            view.bottomAnchor.constraint(equalTo: slot.bottomAnchor),
        ])
    }

    /// Drops the host once no detail is open. The next open builds a fresh one, which is right —
    /// there is no document left for it to hold.
    func discard() {
        view?.removeFromSuperview()
        view = nil
    }
}

/// The shared host's root view: the same content the inspector docks, plus the two things that
/// differ once it fills the window. There is no band above it, so the detail's own header *is* the
/// window's top bar; and when the sidebar is collapsed the host
/// reaches the window's leading edge, so the header takes an inset that clears the traffic lights.
/// Both read the store, so one long-lived view covers docked and maximized alike.
struct DetailHostRoot: View {
    @EnvironmentObject var store: TermioStore
    /// Leading room the traffic lights need, measured from the live window — the buttons' geometry
    /// is the system's to change, so it is never hardcoded here.
    let trafficLightsInset: CGFloat

    var body: some View {
        InspectorDetailContent()
            .environment(\.detailHeaderLeadingInset, needsTrafficLightsRoom ? trafficLightsInset : 0)
            // Up into the titlebar strip only when it is maximized with the sidebar collapsed — then
            // its header is the window's top row and sits beside the traffic lights, so it takes
            // the top margin every other row does and centres on the same line (`WindowChrome`).
            .padding(.top, ridesTitlebar ? WindowChrome.inset : 0)
            .ignoresSafeArea(.container, edges: ridesTitlebar ? .top : [])
    }

    private var ridesTitlebar: Bool { store.inspectorMaximized && !store.sidebarVisible }

    /// Only when the buttons are actually sitting on this header. Docked, or with the sidebar open,
    /// they land elsewhere; in fullscreen they are hidden until the pointer summons the titlebar —
    /// which then slides in *over* the content, so holding a gap for them all along only pushes the
    /// title inward for nothing.
    private var needsTrafficLightsRoom: Bool { ridesTitlebar && !store.windowIsFullScreen }
}

/// The inspector's slot for the shared detail host. It holds no content of its own — it adopts
/// `DetailHost.shared` — and stands empty while the detail is maximized, keeping the place the host
/// comes back to laid out and ready.
struct DockedDetailSlot: NSViewRepresentable {
    @EnvironmentObject var store: TermioStore
    @EnvironmentObject var settings: AppSettings

    func makeNSView(context: Context) -> NSView {
        NSView()
    }

    func updateNSView(_ slot: NSView, context: Context) {
        DetailHost.shared.dockedSlot = slot
        // While maximized the delegate is holding the host over the whole content area; taking it
        // back here would yank it out from under the user mid-mode.
        guard !store.inspectorMaximized else { return }
        _ = DetailHost.shared.view(store: store, settings: settings, window: slot.window)
        DetailHost.shared.dock(in: slot)
    }

    static func dismantleNSView(_ slot: NSView, coordinator: ()) {
        MainActor.assumeIsolated {
            if DetailHost.shared.dockedSlot === slot { DetailHost.shared.dockedSlot = nil }
        }
    }
}

/// Extra leading room a detail's header takes so its title clears the window's traffic lights.
/// Non-zero only while the detail is maximized with the sidebar collapsed; docked in the inspector
/// the header is nowhere near them.
private struct DetailHeaderLeadingInsetKey: EnvironmentKey {
    static let defaultValue: CGFloat = 0
}

extension EnvironmentValues {
    var detailHeaderLeadingInset: CGFloat {
        get { self[DetailHeaderLeadingInsetKey.self] }
        set { self[DetailHeaderLeadingInsetKey.self] = newValue }
    }
}

/// Carried by every detail header bar, so each one clears the traffic lights when it rides the
/// titlebar. Applied outside the header's own padding, which keeps its docked spacing untouched.
struct DetailHeaderTitlebarInset: ViewModifier {
    @Environment(\.detailHeaderLeadingInset) private var inset

    func body(content: Content) -> some View {
        content.padding(.leading, inset)
            // A maximized detail's header is the window's top row, so it moves the window too.
            .background(WindowDragArea())
    }
}

/// Collapses or restores the inspector's list column. Leads each detail's header, on the side of the
/// column it acts on, the way a sidebar toggle sits at the sidebar's edge. A panel glyph rather than
/// one of the box-split "layout" marks, which the diff's inline / side-by-side toggle owns now: two
/// of those in one header read as one control. Shown only where it can act: while the panel has
/// room for both columns, and never while the detail is maximized and fills the window.
struct DetailListColumnToggle: View {
    @EnvironmentObject var store: TermioStore
    /// How much wider the header's leading padding is than its trailing one. The toggle steps out
    /// by that much, so it sits as far from the leading edge as the close button from the
    /// trailing one.
    var outset: CGFloat = 0

    @Environment(\.detailShowsListToggle) private var showsToggle
    @Environment(\.detailToolList) private var toolList

    var body: some View {
        if let toolList {
            DetailChromeButton(
                icon: toolList.isVisible ? .panelLeftCollapse : .panelLeftExpand,
                help: toolList.isVisible ? "Hide the list column" : "Show the list column"
            ) {
                toolList.setVisible(!toolList.isVisible)
            }
            .padding(.leading, -outset)
        } else if showsToggle, store.inspectorFitsTwoColumns, !store.inspectorMaximized {
            let showing = store.inspectorListColumnVisible
            DetailChromeButton(
                icon: showing ? .panelLeftCollapse : .panelLeftExpand,
                help: showing ? "Hide the list column" : "Show the list column"
            ) {
                store.setInspectorListColumn(visible: !showing)
            }
            .padding(.leading, -outset)
        }
    }
}

/// The detail's own close, drawn at the trailing edge of each detail's header. It acts on the
/// content area, so it lives *in* it rather than in the window toolbar — which also sidesteps the flaky
/// `NSTrackingSeparatorToolbarItem` layout the toolbar-hosted versions destabilized. Hugeicons
/// glyphs, matching the inspector's other pane-header buttons.
struct InspectorDetailChromeButtons: View {
    @EnvironmentObject var store: TermioStore
    @Environment(\.detailClose) private var detailClose
    @Environment(\.detailShowsClose) private var showsClose
    @Environment(\.detailTileActions) private var tileActions

    var body: some View {
        // A tool tab's card header already carries the tab's ×: one per tab, never a second
        // a row below it while the tab holds one file. Esc, or picking another row, closes it.
        // Only when a button shows: an empty row still takes the header's spacing, and that
        // gap pushed the controls before it off the card's trailing line.
        if showsClose || tileActions?.canFold == true { buttons }
    }

    private var buttons: some View {
        HStack(spacing: 6) {
            if let tileActions, tileActions.canFold {
                DetailChromeButton(icon: .cardStack, help: "Fold to a row", action: tileActions.fold)
            }
            if showsClose {
                // Laid out at rest, only hidden, so the name beside it never moves.
                closeButton
                    .opacity(tileActions.map(\.revealsClose) ?? true ? 1 : 0)
            }
        }
    }

    private var closeButton: some View {
        HStack(spacing: 6) {
            // No maximize of its own: the panel header's maximize fills the card with the panel,
            // detail included, and a second one a row below read as the same button twice.
            // The X is optically heavy (two full-width diagonals), so it's drawn a touch smaller to
            // sit even with the others.
            DetailChromeButton(icon: .close, help: "Close (Esc)") {
                if let detailClose {
                    detailClose()
                } else {
                    NotificationCenter.default.post(name: .termioCloseContentOverlay, object: nil)
                }
            }
        }
    }
}

/// One content-area control, wearing the shared `TreeHeaderChip` so the detail's window controls
/// read as one family with the window's other glyph buttons: one size (`ChromeGlyph`), quiet
/// `.secondary` at rest and brightening to primary over a faint rounded fill on hover.
struct DetailChromeButton: View {
    let icon: HugeIcon
    let help: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HugeIconView(icon: icon, size: ChromeGlyph.size(for: icon),
                         color: hovering ? .primary : .secondary,
                         lineWidthOverride: ChromeGlyph.lineWidth())
                .modifier(TreeHeaderChip(hovering: $hovering))
        }
        .buttonStyle(.plain)
        .help(help)
    }
}

/// The detail itself, chosen from the store's four detail slots. A PR's file diff (`openDiff`)
/// deliberately stacks on top of its `openIssueDetail`, so closing the diff returns to the PR
/// rather than the list — hence `openDiff` is checked first. Every close routes through the same
/// `.termioCloseContentOverlay` teardown the toolbar button uses (clear the store, return focus
/// to the terminal), so the toolbar and in-place close paths stay identical. Shared verbatim by
/// the inspector and the full-window maximize host.
struct InspectorDetailContent: View {
    @EnvironmentObject var store: TermioStore
    @EnvironmentObject var settings: AppSettings

    private func close() {
        NotificationCenter.default.post(name: .termioCloseContentOverlay, object: nil)
    }

    var body: some View {
        detail
            // With a tool tab selected, the panel is not on screen and takes no ⌘F.
            .environment(\.detailTakesFind, store.selectedSessionID.flatMap(store.session)?.isTool != true)
            // Opaque so the inspector's list (a transparent tree over the sidebar material) never
            // shows through the detail beneath it.
            .background(Color(nsColor: .windowBackgroundColor))
    }

    @ViewBuilder
    private var detail: some View {
        if let request = store.openDiff {
            GitDiffView(request: request, settings: settings, onClose: close,
                        onNavigate: { store.openDiff = $0 })
                .id(request)
        } else if let item = store.openIssueDetail, let model = store.issuesModel {
            IssueDetailView(item: item, model: model, settings: settings, onBack: close)
                .id(item.number)
        } else if let opening = store.openingRemoteFile {
            // The click is answered before the network is: the file's chrome goes
            // up now, and the editor replaces it when the bytes land.
            RemoteFileOpeningView(opening: opening, settings: settings)
        } else if let url = store.openFileURL {
            // Content staged from an SSH host is previewed as source, never as live
            // web content: HTML and SVG from a remote box would otherwise run in
            // WebKit with the file's own origin. An HTML page goes to the editor,
            // which renders it only when `allowsWebPreview` says it may.
            if FileActivation.isPreviewable(url), !FileActivation.isWebPage(url),
               store.openFileAllowsActiveWebContent
                || !FileActivation.isActiveWebContent(url) {
                FilePreviewView(url: url, settings: settings,
                                displayName: store.openFileDisplayName,
                                allowsWebFallback: store.openFileAllowsActiveWebContent,
                                addToChat: { selection in
                                    if let selection {
                                        _ = store.addSnippetToSelectedSessionPrompt(selection)
                                    } else {
                                        _ = store.addPathToSelectedSessionPrompt(url)
                                    }
                                },
                                // A passage goes to the agent beside the document. With the
                                // reader filling the window there is no session beside it, so
                                // the verb is gone rather than aimed at a terminal you can't see.
                                canAddToChat: {
                                    store.selectedSessionRunsAgent && !store.inspectorMaximized
                                },
                                onClose: close)
                    .id(url)
            } else {
                FileEditorView(url: url, settings: settings,
                               readOnly: store.openFileReadOnly,
                               jumpLine: store.openFileLine,
                               displayName: store.openFileDisplayName,
                               remote: store.openFileRemote,
                               onRemoteSave: { store.openFileRemote = $0 },
                               allowsWebPreview: store.openFileAllowsActiveWebContent,
                               onDirtyChange: { store.openFileDirty = $0 },
                               addToChat: { selection in
                                   if let selection {
                                       _ = store.addSnippetToSelectedSessionPrompt(selection)
                                   } else {
                                       _ = store.addPathToSelectedSessionPrompt(url)
                                   }
                               },
                               canAddToChat: { store.selectedSessionRunsAgent },
                               onClose: close)
                    .id(url)
            }
        }
    }
}

/// One file a tool tab holds open.
struct ToolFile: Equatable {
    var url: URL
    /// The line a search result opened the file at.
    var line: Int?
    /// A copy of a file on another machine: shown, never saved back.
    var readOnly = false
    var displayName: String?
    /// A copy staged from another machine: never run as live web content.
    var isRemoteCopy = false
}

/// What a tool tab has open: a diff over the list, or a stack of files. One or two
/// files show as tiles; the rest fold to a row each above them, the way Acme folds
/// a window to its tag.
struct ToolDetail: Equatable {
    /// Every open file, newest first.
    var files: [ToolFile] = []
    /// The files drawn as tiles, top to bottom: one, or two after a split.
    var shown: [URL] = []
    /// The tile that Find and Esc act on.
    var active: URL?
    var diff: GitDiffRequest?
    /// The issue or pull request an Issues tab has open.
    var issue: IssueSummary?

    static let maxShown = 2

    var file: URL? { active }
    var activeFile: ToolFile? { files.first { $0.url == active } }
    var readOnly: Bool { activeFile?.readOnly ?? false }
    var displayName: String? { activeFile?.displayName }
    var isRemoteCopy: Bool { activeFile?.isRemoteCopy ?? false }
    var folded: [ToolFile] { files.filter { !shown.contains($0.url) } }
    /// One file fills the card, so its header rides the card's: one row, not two.
    var showsOneFile: Bool { diff == nil && issue == nil && shown.count == 1 }

    func file(_ url: URL) -> ToolFile? { files.first { $0.url == url } }

    /// Opens a file in the active tile's place, so a click in the list reads like
    /// one viewer, and a split keeps its other tile.
    mutating func open(_ file: ToolFile) {
        diff = nil
        issue = nil
        files.removeAll { $0.url == file.url }
        files.insert(file, at: 0)
        if !shown.contains(file.url) {
            if let active, let index = shown.firstIndex(of: active) {
                shown[index] = file.url
            } else if shown.count < Self.maxShown {
                shown.append(file.url)
            } else {
                shown[shown.count - 1] = file.url
            }
        }
        active = file.url
    }

    /// Updates a held file in place, keeping its spot in the stack.
    mutating func replace(_ file: ToolFile) {
        guard let index = files.firstIndex(where: { $0.url == file.url }) else { return }
        files[index] = file
    }

    /// Shows a folded file as a second tile, replacing the tile that is not active.
    mutating func split(_ url: URL) {
        guard file(url) != nil else { return }
        if !shown.contains(url) {
            if shown.count < Self.maxShown {
                shown.append(url)
            } else if let other = shown.firstIndex(where: { $0 != active }) {
                shown[other] = url
            }
        }
        active = url
    }

    /// Folds a tile to its row. The last tile never folds: the card would be empty.
    mutating func fold(_ url: URL) {
        guard shown.count > 1 else { return }
        shown.removeAll { $0 == url }
        if active == url { active = shown.first }
    }

    /// Closes one file. The newest folded file takes the place of the last tile.
    mutating func remove(_ url: URL) {
        files.removeAll { $0.url == url }
        shown.removeAll { $0 == url }
        if shown.isEmpty, let next = files.first { shown = [next.url] }
        if active == url || active.map({ !shown.contains($0) }) == true { active = shown.first }
    }

    mutating func removeFiles() {
        files = []
        shown = []
        active = nil
    }

    /// Closes the top layer: the diff first, then the active file.
    mutating func close() {
        if diff != nil {
            diff = nil
        } else if issue != nil {
            issue = nil
        } else if let active {
            remove(active)
        }
    }
}

/// What a tile's header offers beyond Close.
struct DetailTileActions {
    let canFold: Bool
    /// The pointer is over the tile, which shows its ×: at rest a stack reads as names.
    let revealsClose: Bool
    let fold: () -> Void
}

/// What a file's header adds to a card's header when the file fills the card: its state
/// beside the name, and its own controls at the end.
struct LiftedDetailHeader {
    let status: AnyView
    let trailing: AnyView
}

struct LiftedDetailHeaderKey: PreferenceKey {
    static var defaultValue: LiftedDetailHeader? { nil }
    static func reduce(value: inout LiftedDetailHeader?, nextValue: () -> LiftedDetailHeader?) {
        if let next = nextValue() { value = next }
    }
}

private struct DetailLiftsHeaderKey: EnvironmentKey {
    static let defaultValue = false
}

private struct DetailTileActionsKey: EnvironmentKey {
    nonisolated(unsafe) static let defaultValue: DetailTileActions? = nil
}

private struct DetailCloseKey: EnvironmentKey {
    nonisolated(unsafe) static let defaultValue: (() -> Void)? = nil
}

private struct DetailOwnerKey: EnvironmentKey {
    static let defaultValue: Session.ID? = nil
}

private struct DetailShowsCloseKey: EnvironmentKey {
    static let defaultValue = true
}

private struct DetailShowsListToggleKey: EnvironmentKey {
    static let defaultValue = true
}

/// A tool tab's own list column, which its detail's toggle hides and shows.
struct DetailToolList {
    let isVisible: Bool
    let setVisible: (Bool) -> Void
}

private struct DetailToolListKey: EnvironmentKey {
    nonisolated(unsafe) static let defaultValue: DetailToolList? = nil
}

private struct DetailTakesFindKey: EnvironmentKey {
    static let defaultValue = true
}

extension EnvironmentValues {
    /// The close a detail's × runs. Unset, it closes the panel's detail.
    var detailClose: (() -> Void)? {
        get { self[DetailCloseKey.self] }
        set { self[DetailCloseKey.self] = newValue }
    }

    /// The tool tab a detail is drawn in, or nil for the panel.
    var detailOwner: Session.ID? {
        get { self[DetailOwnerKey.self] }
        set { self[DetailOwnerKey.self] = newValue }
    }

    /// Whether the detail's header draws its own ×.
    var detailShowsClose: Bool {
        get { self[DetailShowsCloseKey.self] }
        set { self[DetailShowsCloseKey.self] = newValue }
    }

    /// Whether the detail offers the panel's list-column toggle. A tool tab has its own list.
    var detailShowsListToggle: Bool {
        get { self[DetailShowsListToggleKey.self] }
        set { self[DetailShowsListToggleKey.self] = newValue }
    }

    /// Whether the file's header rides its card's header instead of drawing a row of its own.
    /// It then hands its state and controls up through `LiftedDetailHeaderKey`.
    var detailLiftsHeader: Bool {
        get { self[DetailLiftsHeaderKey.self] }
        set { self[DetailLiftsHeaderKey.self] = newValue }
    }

    /// The Fold of a tile in a tool tab's stack, or nil outside one.
    var detailTileActions: DetailTileActions? {
        get { self[DetailTileActionsKey.self] }
        set { self[DetailTileActionsKey.self] = newValue }
    }

    /// The tool tab's list column the detail's toggle acts on, or nil for the panel's.
    var detailToolList: DetailToolList? {
        get { self[DetailToolListKey.self] }
        set { self[DetailToolListKey.self] = newValue }
    }

    /// Whether ⌘F and Find Next reach this detail: only the one in the focused card.
    var detailTakesFind: Bool {
        get { self[DetailTakesFindKey.self] }
        set { self[DetailTakesFindKey.self] = newValue }
    }
}
