import AppKit
import SwiftUI

// MARK: - Inspector panes

/// The inspector's panes (Files / Search / Changes / Issues / Info / Simulator). A card's panel
/// is opened, switched and closed from its session's right-click menu — on the sidebar row, the
/// tab, and the card header — so the header carries no control for it. The open panel names its
/// pane in the header strip above it, where a close button swaps in for the pane's icon.
enum InspectorPane {
    struct Entry {
        let tab: InspectorTab
        let icon: HugeIcon
        let title: String.LocalizationValue
    }

    static let all: [Entry] = [
        Entry(tab: .files, icon: .listBullet, title: "Project Files"),
        Entry(tab: .search, icon: .search, title: "Search Files"),
        Entry(tab: .changes, icon: .gitBranch, title: "Changes"),
        Entry(tab: .issues, icon: .github, title: "Issues"),
        Entry(tab: .info, icon: .infoCircle, title: "Info"),
        Entry(tab: .simulator, icon: .smartPhone, title: "iOS Simulator"),
    ]

    static func entry(_ tab: InspectorTab) -> Entry {
        all.first { $0.tab == tab } ?? all[0]
    }

    /// Two panes exist only where they have something to show, rather than leading to a dead
    /// pane: Issues for a project that lives on GitHub (with the integration left on in
    /// General), Changes for a root git tracks at all. A root no card has probed yet offers
    /// Changes and not Issues until a card on it answers.
    @MainActor
    static func available(for sessionID: Session.ID, store: TermioStore) -> [Entry] {
        let root = store.checkout(forSession: sessionID)?.localRoot
        let facts = root.flatMap { store.rootFacts[$0] }
        return all.filter { pane in
            switch pane.tab {
            case .issues: store.settings.githubIntegrationEnabled && (facts?.hasGitHubRemote ?? false)
            case .changes: facts?.isRepository ?? true
            // Hidden where the helper cannot run (Intel, macOS 14, a build
            // without it), rather than leading to a pane that only says so.
            case .simulator: SimulatorHost.shared.unavailableReason == nil
            default: true
            }
        }
    }
}

extension TermioStore {
    /// The pane a session's panel shows: the live tab for the selected session, the saved one
    /// for any other.
    func panelTab(for id: Session.ID) -> InspectorTab {
        id == selectedSessionID ? inspectorTab : inspectorStates[id]?.tab ?? .files
    }

    /// Opens `tab` in the session's panel. The panel reads the selected session, so the session
    /// is selected first; that also restores its saved pane before this one replaces it.
    /// Set without `withAnimation`, so the content swaps instantly rather than cross-fading.
    func showPanel(_ tab: InspectorTab, for id: Session.ID) {
        selectedSessionID = id
        inspectorTab = tab
        inspectorVisible = true
    }

    /// Probes what `root` holds into `rootFacts`.
    func refreshRootFacts(_ root: String) async {
        let isRepository = await GitService.isWorkTree(at: root)
        let hasGitHubRemote = await !GitService.gitHubRemotes(in: root).isEmpty
        rootFacts[root] = RootFacts(isRepository: isRepository, hasGitHubRemote: hasGitHubRemote)
    }

    func closePanel(for id: Session.ID) {
        guard openPanels.contains(id) else { return }
        openPanels.remove(id)
        persistSoon()
    }

    /// Fills the session's card with its panel, and inside a split zooms the card too, so the
    /// panel takes the window's pane area. The terminal stays mounted underneath at the size it
    /// had beside the panel (`PaneCard.panelLayout`); only the zoom, a real geometry change,
    /// resizes it. The panel takes the keyboard, which the terminal cannot take back while
    /// covered (`terminalMayTakeKeyboard`). Selecting another session, or unzooming, restores it.
    func togglePanelMaximized(for id: Session.ID) {
        if maximizedPanel == id {
            restorePanel()
            return
        }
        restorePanel()
        selectedSessionID = id
        maximizedPanel = id
        if splitRoot != nil, !isPaneZoomed {
            toggleSelectedPaneZoom()
            panelZoomedSplit = true
        }
        InspectorPanelHost.shared.takeKeyboard()
    }

    func restorePanel() {
        guard maximizedPanel != nil else { return }
        maximizedPanel = nil
        // Unzoomed directly rather than toggled: `toggleSelectedPaneZoom` acts on the selected
        // session's split, which closing the panel from its menu need not be.
        if panelZoomedSplit {
            panelZoomedSplit = false
            isPaneZoomed = false
        }
    }
}

/// A session's right-click menu rows for its panel: each pane it can show, the open one
/// checked, and Close Panel while one is open.
@MainActor
func panelMenuItems(store: TermioStore, session: Session) -> [SidebarMenuItem] {
    let id = session.id
    let isOpen = store.openPanels.contains(id)
    let current = store.panelTab(for: id)
    let available = InspectorPane.available(for: id, store: store)
    // Files and Changes open as tabs of their own, beside this one.
    var items: [SidebarMenuItem] = [.section(localized("Open Beside"))]
    for kind in ToolKind.allCases where kind != .setup
        && (kind != .changes || available.contains(where: { $0.tab == .changes })) {
        items.append(.action(kind.title) { store.openTool(kind, beside: id) })
    }
    guard !session.isTool else { return items }
    items.append(.section(localized("Panel")))
    for pane in available where pane.tab != .files && pane.tab != .changes {
        items.append(.checked(localized(pane.title), isOn: isOpen && pane.tab == current) {
            store.showPanel(pane.tab, for: id)
        })
    }
    if isOpen {
        items.append(.action(localized("Close Panel")) { store.closePanel(for: id) })
    }
    // The menu is built from what is known now; a `git init` or a new remote since the last
    // probe shows from the next open on.
    if let root = store.checkout(forSession: id)?.localRoot {
        Task { await store.refreshRootFacts(root) }
    }
    return items
}

/// Probes what a card's root holds, so its session's menu can offer Changes and Issues only
/// where they have something to show (`TermioStore.rootFacts`). Keyed on the root and the
/// General switch, so a `cd` in a loose terminal re-runs it and unrelated store churn does not.
struct PanelAvailabilityProbe: ViewModifier {
    @EnvironmentObject var store: TermioStore
    @EnvironmentObject var settings: AppSettings
    let sessionID: Session.ID

    func body(content: Content) -> some View {
        let root = store.checkout(forSession: sessionID)?.localRoot
        let isSelected = store.selectedSessionID == sessionID
        // Keyed on selection too: selecting the card restores its saved pane, which may have
        // gone away while another card had focus, and the root may have changed under it (a
        // `git init`, a new remote). A card losing focus keeps what it knew.
        content.task(id: "\(settings.githubIntegrationEnabled)|\(root ?? "")|\(isSelected)") {
            if let root, isSelected || store.rootFacts[root] == nil {
                await store.refreshRootFacts(root)
            }
            landOnAvailablePane()
        }
    }

    /// The pane someone was on can vanish out from under them (setting turned off, the root
    /// moved to a non-GitHub project or out of git) — land on Files.
    private func landOnAvailablePane() {
        guard store.selectedSessionID == sessionID else { return }
        let available = InspectorPane.available(for: sessionID, store: store).map(\.tab)
        if !available.contains(store.inspectorTab) { store.inspectorTab = .files }
    }
}

/// The open panel's own header run: the pane's name at its leading edge, and at its trailing
/// edge the buttons that act on the panel alone — maximize, then close.
struct PanelHeader: View {
    @EnvironmentObject var store: TermioStore
    let sessionID: Session.ID
    /// Close shows under the pointer only, as the card's does: a header never
    /// shows two.
    let showsClose: Bool

    var body: some View {
        let pane = InspectorPane.entry(store.panelTab(for: sessionID))
        let isMaximized = store.maximizedPanel == sessionID
        HStack(spacing: 6) {
            HugeIconView(icon: pane.icon, size: 13, color: .secondary)
                .frame(width: 14)
            Text(localized(pane.title))
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .fixedSize()
            Spacer(minLength: 8)
            HStack(spacing: 2) {
                ChromeSymbolButton(systemName: isMaximized
                                       ? "arrow.down.right.and.arrow.up.left"
                                       : "arrow.up.left.and.arrow.down.right",
                                   help: isMaximized ? localized("Restore Panel") : localized("Maximize Panel"),
                                   isOn: isMaximized) {
                    store.togglePanelMaximized(for: sessionID)
                }
                ChromeSymbolButton(systemName: "xmark", help: localized("Close Panel")) {
                    store.closePanel(for: sessionID)
                }
                .opacity(showsClose ? 1 : 0)
                .allowsHitTesting(showsClose)
            }
            .fixedSize()
        }
    }
}

/// The AppKit view under a SwiftUI control, so an `NSMenu` can pop up below it.
@MainActor
final class MenuAnchor {
    weak var view: NSView?
}

struct MenuAnchorView: NSViewRepresentable {
    let anchor: MenuAnchor

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        anchor.view = view
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        anchor.view = view
    }
}

/// A menu row that runs a closure — the menu is rebuilt on every open, so there is no
/// long-lived target to hang an action on.
final class ClosureMenuItem: NSMenuItem {
    private let handler: @MainActor () -> Void

    init(title: String, handler: @escaping @MainActor () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(run), keyEquivalent: "")
        target = self
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("init(coder:) is not used") }

    @MainActor @objc private func run() { handler() }
}
