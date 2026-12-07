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
        }
        .background(Color(nsColor: settings.terminalBackgroundColor))
        .environment(\.gitDetail, kind == .changes ? gitDetail : nil)
        .environment(\.detailClose, close)
        .environment(\.detailShowsListToggle, false)
        .environment(\.detailTakesFind, store.selectedSessionID == session.id)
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
                                            }))
                .environmentObject(store.toolBrowserState(for: session.id))
        case .changes:
            changes
        }
    }

    @ViewBuilder
    private var changes: some View {
        if let checkout, let root = checkout.root {
            let device = checkout.isOnAnotherDevice ? checkout.device.route : nil
            GitChangesView(repoRoot: root, device: device, changeCount: $changeCount)
                .id(checkout.deviceIdentity + "\u{1f}" + root)
        } else {
            PaneEmptyState(localized("No Folder"), icon: .folder,
                           message: localized("This tab has no folder to read."))
        }
    }

    private var gitDetail: GitDetail {
        GitDetail(diff: openDiff, file: openFile,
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
            if FileActivation.isPreviewable(url), !FileActivation.isWebPage(url),
               !FileActivation.isActiveWebContent(url) {
                FilePreviewView(url: url, settings: settings,
                                displayName: store.toolDetails[session.id]?.displayName,
                                allowsWebFallback: false, addToChat: nil, canAddToChat: nil,
                                onClose: close)
                    .id(url)
            } else {
                FileEditorView(url: url, settings: settings,
                               readOnly: store.toolDetails[session.id]?.readOnly ?? false,
                               displayName: store.toolDetails[session.id]?.displayName,
                               onClose: close)
                    .id(url)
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
