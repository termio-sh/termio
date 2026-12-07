import SwiftUI

/// The body of a tool tab: a card in the split tree that shows Files or Changes
/// instead of a terminal. Each tab owns its list and the file or diff it opened,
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

    private func update(_ change: (inout ToolDetail) -> Void) {
        var detail = store.toolDetails[session.id] ?? ToolDetail()
        change(&detail)
        store.toolDetails[session.id] = detail
    }
    /// Lifted out of the Changes list, which reports its count through a binding.
    @State private var changeCount = 0
    @AppStorage("toolTabListWidth") private var listWidth: Double = 280
    @State private var dragAnchor: Double?

    private static let minListWidth: CGFloat = 200
    private static let minDetailWidth: CGFloat = 280

    private var checkout: Checkout? { store.checkout(forSession: session.id) }

    var body: some View {
        content
            .background(Color(nsColor: settings.terminalBackgroundColor))
            .background(ToolTabAnchor(sessionID: session.id,
                                      isSelected: store.selectedSessionID == session.id,
                                      isVisible: isVisible))
            .environment(\.gitDetail, kind == .changes ? gitDetail : nil)
            .environment(\.detailClose, close)
            .environment(\.detailShowsListToggle, false)
            .environment(\.detailShowsClose, false)
            .environment(\.detailOwner, session.id)
            .environment(\.detailTakesFind, store.selectedSessionID == session.id)
    }

    @ViewBuilder
    private var content: some View {
        if kind == .screen {
            ScreenTabView(session: session, isVisible: isVisible)
        } else {
            listAndDetail
        }
    }

    private var listAndDetail: some View {
        GeometryReader { geometry in
            let detailOpen = openFile != nil || openDiff != nil
            let fits = geometry.size.width >= Self.minListWidth + Self.minDetailWidth
            let width = min(max(Self.minListWidth, CGFloat(listWidth)),
                            max(Self.minListWidth, geometry.size.width - Self.minDetailWidth))
            // The list stays mounted under a detail that covers it, so a narrow card
            // keeps the tree's open folders and scroll, as the panel does.
            ZStack(alignment: .topLeading) {
                list
                    .frame(width: detailOpen && fits ? width : geometry.size.width)
                    .frame(maxHeight: .infinity)
                    .allowsHitTesting(!detailOpen || fits)
                    .accessibilityHidden(detailOpen && !fits)
                if detailOpen {
                    HStack(spacing: 0) {
                        if fits { divider(maxWidth: geometry.size.width - Self.minDetailWidth) }
                        detail(roomForTwoColumns: geometry.size.width - width >= 900)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(Color(nsColor: settings.terminalBackgroundColor))
                    }
                    .padding(.leading, fits ? width : 0)
                }
            }
            .opacity(fade)
        }
    }

    @ViewBuilder
    private var list: some View {
        switch kind {
        case .files:
            FileBrowserView(onQuickLook: {}, onActivate: { open($0) },
                            tile: FilesTile(checkout: checkout, openFile: openFile,
                                            openRemote: { path, name, provider in
                                                store.openRemoteFile(inTool: session.id, path: path,
                                                                     name: name, provider: provider)
                                            },
                                            isShown: isVisible))
                .environmentObject(store.toolBrowserState(for: session.id))
        case .changes:
            changes
        case .screen:
            EmptyView()
        }
    }

    @ViewBuilder
    private var changes: some View {
        if let checkout, let root = checkout.root {
            let device = checkout.isOnAnotherDevice ? checkout.device.route : nil
            let id = session.id
            GitChangesView(repoRoot: root, device: device, changeCount: $changeCount,
                           isPaneVisible: { [weak store] in store?.isPaneOnScreen(id) ?? false })
                .id(checkout.deviceIdentity + "\u{1f}" + root)
        } else {
            PaneEmptyState(localized("No Folder"), icon: .folder,
                           message: localized("This tab has no folder to read."))
        }
    }

    private var gitDetail: GitDetail {
        GitDetail(isVisible: isVisible, diff: openDiff, file: openFile,
                  setDiff: { request in
                      update {
                          $0.diff = request
                          if request != nil { $0.file = nil }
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
        } else if let url = openFile {
            // The panel's rule: a local file may preview as web content, a copy from
            // another machine is shown as source.
            let allowsActive = store.toolDetails[session.id]?.isRemoteCopy != true
            if FileActivation.isPreviewable(url), !FileActivation.isWebPage(url),
               allowsActive || !FileActivation.isActiveWebContent(url) {
                FilePreviewView(url: url, settings: settings,
                                displayName: store.toolDetails[session.id]?.displayName,
                                allowsWebFallback: allowsActive, addToChat: nil, canAddToChat: nil,
                                onClose: close)
                    .id(url)
            } else {
                FileEditorView(url: url, settings: settings,
                               readOnly: store.toolDetails[session.id]?.readOnly ?? false,
                               displayName: store.toolDetails[session.id]?.displayName,
                               allowsWebPreview: allowsActive,
                               onClose: close)
                    // A buffer that turns writable reloads from disk first: the copy it held
                    // while read-only may be older than what another tab saved.
                    .id("\(url.path)|\(store.toolDetails[session.id]?.readOnly ?? false)")
            }
        }
    }

    /// The seam between the list and the detail: an invisible grab strip, as in the panel.
    private func divider(maxWidth: CGFloat) -> some View {
        Rectangle()
            .fill(Color.primary.opacity(0.08))
            .frame(width: 1)
            .overlay {
                SashHandle(
                    axis: .vertical,
                    onBegin: { dragAnchor = listWidth },
                    onChange: { delta in
                        guard let start = dragAnchor else { return }
                        listWidth = Double(max(Self.minListWidth, min(CGFloat(start) + delta, maxWidth)))
                    },
                    onEnd: { dragAnchor = nil },
                    onDoubleClick: { listWidth = 280 })
                    .frame(width: 10)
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
            return anchor.convert(anchor.bounds, to: nil).contains(point)
        }?.key
    }

    /// The tool tab each detail view was made in, recorded when it is made: where a
    /// view sits on screen cannot say which tab owns it, since hidden groups overlap.
    @MainActor private static let owners = NSMapTable<NSView, NSUUID>.weakToStrongObjects()

    @MainActor static func own(_ view: NSView, by owner: Session.ID?) {
        if let owner { owners.setObject(owner as NSUUID, forKey: view) } else { owners.removeObject(forKey: view) }
    }

    /// Whether a view that wants the keyboard once it has loaded may take it: a
    /// view made in a tool tab only while that tab is selected and on screen.
    @MainActor static func mayTakeFocus(_ view: NSView) -> Bool {
        guard let owner = owners.object(forKey: view) as UUID? else { return true }
        guard let entry = views[owner] else { return false }
        return entry.isSelected && entry.isVisible
    }

    @MainActor private static func contains(_ view: NSView, anchor: NSView) -> Bool {
        let frame = anchor.convert(anchor.bounds, to: nil)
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
