import AppKit
import SwiftUI
import TermioShared

/// Drives navigation, search and history for the persistent Settings window so
/// reopening ⌘, or deep-linking to a tab switches state in place without
/// tearing down the hosting view.
@MainActor
final class SettingsController: ObservableObject {
    @Published var selection: SettingsTab
    @Published var path = NavigationPath()
    @Published var searchQuery = ""
    @Published var keyboardFilterQuery = ""
    /// Whether this Mac's `termiod` daemon answered the last passive probe;
    /// `nil` until the first probe completes.
    @Published private(set) var serverRunning: Bool?

    private var pendingMachine: String?
    private var history: [SettingsPage]
    private var historyIndex = 0
    private var restoringPath: NavigationPath?

    var canGoBack: Bool { historyIndex > 0 }
    var canGoForward: Bool { historyIndex < history.count - 1 }

    init(initialTab: SettingsTab = .general) {
        self.selection = initialTab
        self.history = [SettingsPage(tab: initialTab, path: NavigationPath())]
        UserDefaults.standard.set(initialTab.rawValue, forKey: SettingsTab.lastOpenKey)
    }

    /// Deep-links or reopens Settings onto `tab`, clearing any active search so
    /// the requested page lands on screen immediately.
    func open(tab: SettingsTab) {
        searchQuery = ""
        if selection != tab {
            select(tab)
        } else if !path.isEmpty {
            path = NavigationPath()
            recordPage()
        }
        refreshServerStatus()
    }

    /// Switches to `tab` from the sidebar or a search result.
    func select(_ tab: SettingsTab) {
        searchQuery = ""
        guard selection != tab else {
            if !path.isEmpty {
                path = NavigationPath()
                recordPage()
            }
            return
        }
        selection = tab
        UserDefaults.standard.set(tab.rawValue, forKey: SettingsTab.lastOpenKey)
        if let restoring = restoringPath {
            path = restoring
            restoringPath = nil
            return
        }
        path = NavigationPath()
        if let pending = pendingMachine {
            path = NavigationPath([DeviceRoute(key: pending)])
            pendingMachine = nil
        }
        recordPage()
    }

    /// Jumps to the machine that owns a fact shown elsewhere — this Mac is the
    /// Server tab; a remote host pushes its `DeviceRoute` under Remote Hosts.
    func open(machine: KnownDevice) {
        searchQuery = ""
        if machine.isLocal {
            pendingMachine = nil
            select(.server)
        } else {
            pendingMachine = machine.settingsKey
            if selection == .remoteHosts {
                path = NavigationPath([DeviceRoute(key: machine.settingsKey)])
                pendingMachine = nil
                recordPage()
            } else {
                select(.remoteHosts)
            }
        }
    }

    /// Jumps to a search match, pre-filling the Keyboard filter when the user
    /// picked a specific shortcut command.
    func open(searchItem: SettingsSearchItem) {
        if let commandFilter = searchItem.keyboardFilter {
            keyboardFilterQuery = commandFilter
        }
        select(searchItem.tab)
    }

    func goBack() {
        show(historyIndex - 1)
    }

    func goForward() {
        show(historyIndex + 1)
    }

    func recordPage() {
        let page = SettingsPage(tab: selection, path: path)
        guard history.indices.contains(historyIndex), history[historyIndex] != page else { return }
        history = Array(history.prefix(historyIndex + 1)) + [page]
        historyIndex += 1
    }

    /// Passive off-main socket probe for the sidebar's Server status subtitle.
    func refreshServerStatus() {
        Task.detached(priority: .utility) {
            let running = (try? Termiod.probeExistingLocalDevice()) != nil
            await MainActor.run { [weak self] in
                self?.serverRunning = running
            }
        }
    }

    private func show(_ index: Int) {
        guard history.indices.contains(index) else { return }
        searchQuery = ""
        let page = history[index]
        historyIndex = index
        if page.tab == selection {
            path = page.path
        } else {
            restoringPath = page.path
            selection = page.tab
            UserDefaults.standard.set(page.tab.rawValue, forKey: SettingsTab.lastOpenKey)
        }
    }
}

/// The preferences window, opened from the app menu (⌘,).
///
/// Built on a custom floating-sidebar shell rather than `NavigationSplitView` +
/// `NSOutlineView`: no sidebar collapse toggle, no outline-view indent hacks,
/// zero `NSToolbar` animation jitter, and no root subscription to `TermioStore`
/// (so main-window session churn never invalidates Settings).
struct SettingsView: View {
    @ObservedObject var settings: AppSettings
    @ObservedObject var controller: SettingsController
    /// Plain reference: only tabs that render live store state observe it.
    let store: TermioStore
    let onSSHConnect: (String) -> Void
    let onSetUpKey: (String, String) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @FocusState private var searchFocused: Bool
    @State private var pushedTitle = ""
    @State private var selectedSearchIndex = 0

    private var trimmedQuery: String {
        controller.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isSearching: Bool { !trimmedQuery.isEmpty }

    private var searchResults: [SettingsSearchItem] {
        guard isSearching else { return [] }
        return SettingsSearchCatalog.search(trimmedQuery)
    }

    private var headerTitle: String {
        if isSearching { return localized("Search") }
        if !controller.path.isEmpty, !pushedTitle.isEmpty { return pushedTitle }
        return controller.selection.title
    }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            detailColumn
        }
        .ignoresSafeArea(.container, edges: .top)
        .background {
            // Light, the page sits a step below the sidebar card, as in Rex: the card
            // reads as lifted and the grouped rows get a ground to stand off. On one
            // shared white the sidebar, page and rows ran together. Dark already has
            // the step in its panel colour.
            Color(nsColor: settings.terminalBackgroundColor)
                .overlay(Color.black.opacity(colorScheme == .dark ? 0 : 0.03))
                .ignoresSafeArea()
        }
        .glassTileTheme(settings)
        .labeledContentStyle(.settingsCentered)
        .toggleStyle(.settingsSwitch)
        .onChange(of: controller.path) { _, newPath in
            if newPath.isEmpty { pushedTitle = "" }
            controller.recordPage()
        }
        .onChange(of: controller.searchQuery) { _, _ in
            selectedSearchIndex = 0
        }
        .task {
            InstalledFontCatalog.shared.warmUp()
            controller.refreshServerStatus()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            controller.refreshServerStatus()
        }
        // ⌘F focuses the sidebar search field from any tab.
        .background {
            Button("") { searchFocused = true }
                .keyboardShortcut("f", modifiers: .command)
                .hidden()
        }
    }

    // MARK: - Floating Sidebar

    private var sidebar: some View {
        let dark = colorScheme == .dark
        let cardShape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        return VStack(spacing: 0) {
            // Clears the traffic lights placed by `TrafficLights(window:)` while
            // staying draggable like a native titlebar.
            Color.clear
                .frame(height: 34)
                .background(WindowDragArea())

            searchField
                .padding(.horizontal, 10)
                .padding(.bottom, 10)

            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(SettingsTab.groups.enumerated()), id: \.offset) { index, group in
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(group) { tab in
                                SettingsSidebarRow(
                                    tab: tab,
                                    isSelected: !isSearching && controller.selection == tab,
                                    serverRunning: tab == .server ? controller.serverRunning : nil
                                ) {
                                    controller.select(tab)
                                }
                            }
                        }
                        .padding(.top, index > 0 ? 10 : 0)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 10)
            }
        }
        .frame(width: 214)
        .frame(maxHeight: .infinity)
        .background {
            // Light, the system sidebar material, as System Settings draws it: a
            // translucent white the desktop shows through. Dark keeps the theme's
            // panel, which is what ties Settings to the terminal it configures.
            if dark {
                Color(nsColor: settings.panelBackgroundColor)
            } else {
                SidebarMaterial()
            }
        }
        .clipShape(cardShape)
        .overlay(
            cardShape.strokeBorder(
                LinearGradient(
                    stops: [
                        .init(color: .white.opacity(dark ? 0.14 : 0.75), location: 0),
                        .init(color: .white.opacity(dark ? 0.05 : 0.25), location: 0.5),
                        .init(color: .white.opacity(dark ? 0.08 : 0.45), location: 1),
                    ],
                    startPoint: .top, endPoint: .bottom),
                lineWidth: 0.75)
        )
        .overlay(
            cardShape.strokeBorder(Color.black.opacity(dark ? 0.38 : 0.08), lineWidth: 0.5)
        )
        .shadow(color: .black.opacity(dark ? 0 : 0.06), radius: 10, y: 2)
        .padding(.leading, 8)
        .padding(.vertical, 8)
    }

    private var searchField: some View {
        let dark = colorScheme == .dark
        let pill = RoundedRectangle(cornerRadius: 8, style: .continuous)
        return HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(searchFocused ? .primary : .secondary)
            TextField(localized("Search Settings"), text: $controller.searchQuery)
                .textFieldStyle(.plain)
                .font(.system(size: 12.5))
                .focused($searchFocused)
                .onSubmit {
                    commitSelectedSearchResult()
                }
                .onKeyPress(.return) {
                    commitSelectedSearchResult()
                    return .handled
                }
                .onKeyPress(.escape) {
                    if !controller.searchQuery.isEmpty {
                        controller.searchQuery = ""
                    }
                    searchFocused = false
                    return .handled
                }
                .onKeyPress(.downArrow) {
                    let count = searchResults.count
                    guard count > 0 else { return .ignored }
                    selectedSearchIndex = (selectedSearchIndex + 1) % count
                    return .handled
                }
                .onKeyPress(.upArrow) {
                    let count = searchResults.count
                    guard count > 0 else { return .ignored }
                    selectedSearchIndex = (selectedSearchIndex - 1 + count) % count
                    return .handled
                }
            if !controller.searchQuery.isEmpty {
                Button {
                    controller.searchQuery = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(localized("Clear search"))
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 28)
        .background(
            pill.fill(Color.primary.opacity(searchFocused ? (dark ? 0.09 : 0.07) : (dark ? 0.055 : 0.045)))
        )
        .overlay(
            pill.strokeBorder(
                Color.primary.opacity(searchFocused ? (dark ? 0.24 : 0.20) : (dark ? 0.09 : 0.08)),
                lineWidth: 0.5)
        )
    }

    // MARK: - Detail Column

    private var detailColumn: some View {
        let dark = colorScheme == .dark
        return VStack(spacing: 0) {
            headerBar
            Rectangle()
                .fill(Color.primary.opacity(dark ? 0.07 : 0.06))
                .frame(height: 0.5)

            if isSearching {
                SettingsSearchResultsView(
                    query: trimmedQuery,
                    results: searchResults,
                    selectedIndex: $selectedSearchIndex
                ) { item in
                    controller.open(searchItem: item)
                    searchFocused = false
                }
            } else {
                NavigationStack(path: $controller.path) {
                    detail
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }
                .scrollContentBackground(.hidden)
                .onPreferenceChange(SettingsPageTitleKey.self) { title in
                    pushedTitle = title
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var headerBar: some View {
        HStack(spacing: 12) {
            HStack(spacing: 0) {
                SettingsHistoryButton(
                    title: localized("Back"), symbol: "chevron.left", isEnabled: controller.canGoBack
                ) { controller.goBack() }
                .keyboardShortcut("[", modifiers: .command)

                Rectangle()
                    .fill(Color.primary.opacity(0.10))
                    .frame(width: 0.5, height: 14)

                SettingsHistoryButton(
                    title: localized("Forward"), symbol: "chevron.right", isEnabled: controller.canGoForward
                ) { controller.goForward() }
                .keyboardShortcut("]", modifiers: .command)
            }
            .background(SelectionGlass(shape: Capsule(style: .continuous)))
            .clipShape(Capsule(style: .continuous))
            .accessibilityElement(children: .contain)

            Text(headerTitle)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)

            Spacer(minLength: 0)

            if isSearching {
                let count = searchResults.count
                Text(count == 1 ? localized("1 result") : localized("\(count) results"))
                    .font(.settingsDetail)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        }
        .padding(.horizontal, 20)
        .frame(height: 48)
        .background(WindowDragArea())
    }

    private func commitSelectedSearchResult() {
        let results = searchResults
        guard results.indices.contains(selectedSearchIndex) else { return }
        controller.open(searchItem: results[selectedSearchIndex])
        searchFocused = false
    }

    @ViewBuilder
    private var detail: some View {
        switch controller.selection {
        case .general: GeneralSettingsTab(settings: settings)
        case .interface: AppearanceSettingsTab(settings: settings)
        case .themes: ThemesSettingsTab(settings: settings)
        case .terminal: TerminalSettingsTab(settings: settings)
        case .server: ServerSettingsTab(settings: settings)
        case .remoteHosts:
            RemoteHostsSettingsTab(
                settings: settings, store: store,
                onConnect: onSSHConnect, onSetUpKey: onSetUpKey
            )
        case .keyboard: KeybindingsSettingsTab(query: $controller.keyboardFilterQuery)
        case .agents:
            AgentSettingsTab(settings: settings, store: store, onOpenMachine: controller.open(machine:))
        case .notifications: NotificationsSettingsTab(settings: settings)
        case .community: CommunitySettingsTab()
        }
    }
}

// MARK: - Sidebar Row

private struct SettingsSidebarRow: View {
    let tab: SettingsTab
    let isSelected: Bool
    let serverRunning: Bool?
    let action: () -> Void

    @State private var isHovering = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.controlActiveState) private var activeState

    private var isServer: Bool { tab == .server }

    /// System Settings' selection: the accent fill with white text while the
    /// window is key, a quiet grey when it is not.
    private var showsAccent: Bool { isSelected && activeState == .key }

    var body: some View {
        let dark = colorScheme == .dark
        let pill = RoundedRectangle(cornerRadius: 8, style: .continuous)
        Button(action: action) {
            HStack(spacing: isServer ? 9 : 8) {
                SettingsIconTile(tab: tab, size: isServer ? 28 : 20)

                if isServer {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(tab.title)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(showsAccent ? Color.white : Color.primary)
                            .lineLimit(1)
                        serverStatusLine
                    }
                } else {
                    Text(tab.title)
                        .font(.system(size: 13))
                        .foregroundStyle(showsAccent ? Color.white : Color.primary)
                        .lineLimit(1)
                }

                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, isServer ? 6 : 4)
            .frame(maxWidth: .infinity, minHeight: isServer ? 40 : 28, alignment: .leading)
            .background {
                if showsAccent {
                    pill.fill(Color.accentColor)
                } else if isSelected {
                    pill.fill(Color.primary.opacity(dark ? 0.11 : 0.085))
                } else if isHovering {
                    pill.fill(Color.primary.opacity(dark ? 0.055 : 0.045))
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.985))
        .onHover { isHovering = $0 }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    @ViewBuilder
    private var serverStatusLine: some View {
        HStack(spacing: 4) {
            if let running = serverRunning {
                Circle()
                    .fill(running ? Color.green : Color.secondary.opacity(0.5))
                    .frame(width: 5.5, height: 5.5)
                Text(running ? localized("Running") : localized("Stopped"))
                    .font(.system(size: 11))
                    .foregroundStyle(showsAccent ? Color.white.opacity(0.85) : Color.secondary)
                    .lineLimit(1)
            } else {
                Text(localized("This Mac"))
                    .font(.system(size: 11))
                    .foregroundStyle(showsAccent ? Color.white.opacity(0.85) : Color.secondary)
                    .lineLimit(1)
            }
        }
    }
}

// MARK: - History Button

/// Back or Forward in the header capsule: compact (`30×28`) with instant hover
/// tint and subtle press feedback, disabled in place so the title never shifts.
private struct SettingsHistoryButton: View {
    let title: String
    let symbol: String
    let isEnabled: Bool
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(isEnabled ? .primary : .tertiary)
                .frame(width: 30, height: 28)
                .background(isHovering && isEnabled ? Color.primary.opacity(0.06) : .clear)
                .contentShape(Rectangle())
        }
        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.94))
        .disabled(!isEnabled)
        .onHover { isHovering = $0 }
        .help(title)
        .accessibilityLabel(title)
    }
}

// MARK: - Settings Search

struct SettingsSearchItem: Identifiable, Hashable {
    let id: String
    let tab: SettingsTab
    let title: String
    let detail: String
    let keywords: String
    /// Non-nil for Keyboard command matches so clicking prefills the filter.
    var keyboardFilter: String? = nil
}

enum SettingsSearchCatalog {
    /// Static index of every preference surface plus live keyboard commands.
    static func search(_ query: String) -> [SettingsSearchItem] {
        let tokens = query
            .lowercased()
            .split(whereSeparator: { $0.isWhitespace })
            .map(String.init)
        guard !tokens.isEmpty else { return [] }

        let allItems = staticItems + keyboardItems
        var scored: [(score: Int, item: SettingsSearchItem)] = []
        scored.reserveCapacity(16)

        for item in allItems {
            let score = matchScore(item: item, tokens: tokens, rawQuery: query.lowercased())
            if score > 0 {
                scored.append((score, item))
            }
        }

        return scored
            .sorted { lhs, rhs in
                if lhs.score != rhs.score { return lhs.score > rhs.score }
                return lhs.item.title.localizedCaseInsensitiveCompare(rhs.item.title) == .orderedAscending
            }
            .prefix(24)
            .map(\.item)
    }

    private static func matchScore(item: SettingsSearchItem, tokens: [String], rawQuery: String) -> Int {
        let title = item.title.lowercased()
        let detail = item.detail.lowercased()
        let tabTitle = item.tab.title.lowercased()
        let keywords = item.keywords.lowercased()
        let haystack = "\(title) \(detail) \(tabTitle) \(keywords)"

        for token in tokens where !haystack.contains(token) {
            return 0
        }

        if title == rawQuery { return 1000 }
        if title.hasPrefix(rawQuery) { return 700 }
        if title.contains(rawQuery) { return 500 }
        if tabTitle.hasPrefix(rawQuery) { return 350 }
        if keywords.contains(rawQuery) { return 250 }
        return 120
    }

    private static var keyboardItems: [SettingsSearchItem] {
        KeyCommandCatalog.all.map { command in
            SettingsSearchItem(
                id: "key.\(command.id.rawValue)",
                tab: .keyboard,
                title: command.title,
                detail: localized("Keyboard shortcut · \(command.category)"),
                keywords: "shortcut keybinding hotkey key \(command.category)",
                keyboardFilter: command.title
            )
        }
    }

    private static let staticItems: [SettingsSearchItem] = [
        // Server
        SettingsSearchItem(
            id: "server.daemon", tab: .server,
            title: localized("Local server & daemon"),
            detail: localized("This Mac’s termiod daemon, CLI, and iPhone pairing."),
            keywords: "termiod daemon server running status cli path setup"
        ),
        SettingsSearchItem(
            id: "server.pair", tab: .server,
            title: localized("Pair iPhone"),
            detail: localized("Connect the iOS companion over local network or Tailscale."),
            keywords: "ios phone mobile qr code companion tunnel tailscale port"
        ),
        // General
        SettingsSearchItem(
            id: "general.language", tab: .general,
            title: localized("App language"),
            detail: localized("Choose the display language for Termio."),
            keywords: "locale translation chinese english zh"
        ),
        SettingsSearchItem(
            id: "general.github", tab: .general,
            title: localized("GitHub integration"),
            detail: localized("Show the Issues pane in the inspector for GitHub repos."),
            keywords: "issues pull requests pr remote"
        ),
        SettingsSearchItem(
            id: "general.privacy", tab: .general,
            title: localized("Usage statistics"),
            detail: localized("Opt in or out of anonymous daily install counts."),
            keywords: "privacy analytics telemetry"
        ),
        // Interface
        SettingsSearchItem(
            id: "interface.mode", tab: .interface,
            title: localized("Appearance"),
            detail: localized("Follow Auto, or pin Termio to Light or Dark mode."),
            keywords: "light dark auto system night mode appearance color scheme"
        ),
        SettingsSearchItem(
            id: "interface.tabs", tab: .interface,
            title: localized("Tabs"),
            detail: localized("Switch between vertical sidebar list and horizontal tabs."),
            keywords: "vertical horizontal tabs layout strip"
        ),
        SettingsSearchItem(
            id: "interface.sidebarFont", tab: .interface,
            title: localized("Customize Sidebar"),
            detail: localized("Sidebar font, text size, row spacing, Git-ignored files, and editor line height."),
            keywords: "interface sidebar font size row padding compact roomy density dim ignored gitignore editor diff line height"
        ),
        SettingsSearchItem(
            id: "interface.highlightActivePane", tab: .interface,
            title: localized("Highlight active pane"),
            detail: localized("Draw a stronger border around the focused pane in a split."),
            keywords: "panes active focused border highlight edge"
        ),
        SettingsSearchItem(
            id: "interface.inactivePaneOpacity", tab: .interface,
            title: localized("Inactive pane opacity"),
            detail: localized("Dim panes without focus in a split."),
            keywords: "panes inactive dim dimming fade opacity content"
        ),
        SettingsSearchItem(
            id: "interface.autobalanceSplits", tab: .interface,
            title: localized("Autobalance splits"),
            detail: localized("Even out panes when one opens or closes."),
            keywords: "panes split equalize balance resize divider customize"
        ),
        SettingsSearchItem(
            id: "interface.focusFollowsMouse", tab: .interface,
            title: localized("Focus follows mouse"),
            detail: localized("Focus a pane when you move the pointer over it."),
            keywords: "panes hover pointer cursor focus mouse customize"
        ),
        SettingsSearchItem(
            id: "interface.padding", tab: .interface,
            title: localized("Pane padding"),
            detail: localized("Space between the terminal text and the edge of its pane."),
            keywords: "padding margin inset pane spacing customize"
        ),
        SettingsSearchItem(
            id: "interface.window", tab: .interface,
            title: localized("Window Background"),
            detail: localized("How much of the desktop shows through, and how strongly it blurs."),
            keywords: "transparency translucent background opacity blur advanced customization"
        ),
        SettingsSearchItem(
            id: "interface.animationStyle", tab: .interface,
            title: localized("Animation style"),
            detail: localized("Choose Snappy, Natural, or Off for pane and sidebar motion."),
            keywords: "animation motion snappy natural off spring reduce motion"
        ),
        // Themes
        SettingsSearchItem(
            id: "themes.schemes", tab: .themes,
            title: localized("Light & Dark themes"),
            detail: localized("Pick built-in or custom Ghostty color themes with a live preview."),
            keywords: "palette colors ghostty custom themes folder preview scheme"
        ),
        // Terminal
        SettingsSearchItem(
            id: "terminal.font", tab: .terminal,
            title: localized("Typography"),
            detail: localized("Terminal font, size, style, weight, and line height."),
            keywords: "monospace typography font size style face weight variable line height ghostty"
        ),
        SettingsSearchItem(
            id: "terminal.advancedFont", tab: .terminal,
            title: localized("Advanced Font Settings"),
            detail: localized("Character spacing, ligatures, bold and italic, smoothing, text blending, and fallback fonts."),
            keywords: "character spacing letter cell width ligatures bold italic faces synthesize smoothing thicken strength alpha blending gamma linear fallback fonts"
        ),
        SettingsSearchItem(
            id: "terminal.colors", tab: .terminal,
            title: localized("Text colors"),
            detail: localized("Text contrast, the theme palette, and Display P3."),
            keywords: "contrast readability minimum force theme palette 256 rgb display p3 colorspace wide color"
        ),
        SettingsSearchItem(
            id: "terminal.cursor", tab: .terminal,
            title: localized("Cursor style & blink"),
            detail: localized("Choose Block, Bar, or Underline and how fast the cursor blinks."),
            keywords: "cursor block bar underline blink speed interval"
        ),
        SettingsSearchItem(
            id: "terminal.keyboard", tab: .terminal,
            title: localized("Option key"),
            detail: localized("Send Alt with the left, right, or both Option keys."),
            keywords: "option alt meta escape keyboard macos-option-as-alt"
        ),
        SettingsSearchItem(
            id: "terminal.behavior", tab: .terminal,
            title: localized("Scrollback & copy on select"),
            detail: localized("Configure scrollback memory limit and auto-copy selection."),
            keywords: "history buffer megabytes clipboard copy on select"
        ),
        SettingsSearchItem(
            id: "terminal.shell", tab: .terminal,
            title: localized("Startup command"),
            detail: localized("Executable and arguments run in new local terminal tabs."),
            keywords: "shell startup command login fish zsh bash nu"
        ),
        // Agents & Notifications
        SettingsSearchItem(
            id: "agents.hooks", tab: .agents,
            title: localized("Live agent status"),
            detail: localized("Install hooks to show sidebar spinners and menu-bar pulses."),
            keywords: "hooks status spinner working waiting done claude"
        ),
        SettingsSearchItem(
            id: "agents.sessionControl", tab: .agents,
            title: localized("Tab control"),
            detail: localized("Let agents inspect and drive sibling tabs via the termio tab command."),
            keywords: "skill cli sibling tabs sessions coordination control"
        ),
        SettingsSearchItem(
            id: "agents.nameTabs", tab: .agents,
            title: localized("Let agents name tabs"),
            detail: localized("Show the task title an agent reports instead of its default name."),
            keywords: "tab title name label agent automatic osc"
        ),
        // Notifications
        SettingsSearchItem(
            id: "notifications.delivery", tab: .notifications,
            title: localized("Agent notifications"),
            detail: localized("Configure tab badges, macOS alerts, Dock badge, and sound per agent state."),
            keywords: "notification alert banner sound chime dock badge tab badge working needs you blocked error done permission system settings"
        ),
        SettingsSearchItem(
            id: "agents.roster", tab: .agents,
            title: localized("Agents roster & permissions"),
            detail: localized("Enable, reorder, add custom agents, or skip permission prompts."),
            keywords: "claude codex gemini custom manifest bypass skip permissions arguments path"
        ),
        // Remote Hosts
        SettingsSearchItem(
            id: "remote.hosts", tab: .remoteHosts,
            title: localized("Remote hosts & SSH"),
            detail: localized("Manage SSH hosts from ~/.ssh/config and public keys."),
            keywords: "ssh config vps server remote public key copy"
        ),
        // Community
        SettingsSearchItem(
            id: "community.links", tab: .community,
            title: localized("Community & feedback"),
            detail: localized("Join Discord, open GitHub, or scan the WeChat group QR."),
            keywords: "discord github wechat support bug report about"
        ),
    ]
}

private struct SettingsSearchResultsView: View {
    let query: String
    let results: [SettingsSearchItem]
    @Binding var selectedIndex: Int
    let onSelect: (SettingsSearchItem) -> Void

    @State private var hoveredID: String?
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        if results.isEmpty {
            VStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 24, weight: .light))
                    .foregroundStyle(.tertiary)
                Text(localized("No matching settings"))
                    .font(.system(size: 14, weight: .medium))
                Text(localized("Try searching for theme, font, notification, ssh, or a shortcut."))
                    .font(.settingsDetail)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(spacing: 4) {
                    ForEach(Array(results.enumerated()), id: \.element.id) { index, item in
                        resultRow(item, isHighlighted: index == selectedIndex || hoveredID == item.id)
                            .onHover { hovering in
                                if hovering {
                                    hoveredID = item.id
                                    selectedIndex = index
                                } else if hoveredID == item.id {
                                    hoveredID = nil
                                }
                            }
                    }
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 14)
            }
        }
    }

    private func resultRow(_ item: SettingsSearchItem, isHighlighted: Bool) -> some View {
        let dark = colorScheme == .dark
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        return Button { onSelect(item) } label: {
            HStack(spacing: 11) {
                SettingsIconTile(tab: item.tab, size: 24)

                VStack(alignment: .leading, spacing: 2) {
                    Text(item.title)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(item.detail)
                        .font(.settingsDetail)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 8)

                HStack(spacing: 4) {
                    Text(item.tab.title)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.tertiary)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(
                    Capsule(style: .continuous)
                        .fill(Color.primary.opacity(dark ? 0.06 : 0.05))
                )
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(
                shape.fill(isHighlighted ? Color.primary.opacity(dark ? 0.09 : 0.07) : Color.primary.opacity(dark ? 0.03 : 0.025))
            )
            .overlay(
                shape.strokeBorder(
                    Color.primary.opacity(isHighlighted ? (dark ? 0.14 : 0.10) : (dark ? 0.06 : 0.05)),
                    lineWidth: 0.5)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.99))
    }
}

/// One stop in the Settings window's history: a tab and the panes pushed on it.
private struct SettingsPage: Equatable {
    let tab: SettingsTab
    let path: NavigationPath
}

/// A pane's icon as System Settings draws it: a white glyph on a filled tile of
/// the pane's own colour, lit a little from the top. Shared by the sidebar and
/// the search results so a pane is the same picture wherever it is listed.
struct SettingsIconTile: View {
    let tab: SettingsTab
    let size: CGFloat
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        // Rex's glass tile: a vertical gradient, a lit rim that fades down the
        // sides into a faint dark lip, and a hairline drop shadow. The glyph
        // carries its own small shadow so it sits on the glass, not in it.
        let style = tab.tile(dark: colorScheme == .dark)
        let shape = RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
        let fill: AnyShapeStyle = style.fill.count > 2
            ? AnyShapeStyle(LinearGradient(colors: style.fill, startPoint: .topLeading, endPoint: .bottomTrailing))
            : AnyShapeStyle(LinearGradient(colors: style.fill, startPoint: .top, endPoint: .bottom))
        Image(systemName: tab.symbol)
            .font(.system(size: size * 0.52, weight: .semibold))
            .foregroundStyle(style.glyph)
            .shadow(color: .black.opacity(0.18), radius: 0.5, y: 0.5)
            .frame(width: size, height: size)
            .background {
                shape.fill(fill)
                    .overlay(shape.strokeBorder(LinearGradient(
                        stops: [
                            .init(color: .white.opacity(0.55), location: 0),
                            .init(color: .white.opacity(0.08), location: 0.45),
                            .init(color: .black.opacity(0.14), location: 1),
                        ],
                        startPoint: .top, endPoint: .bottom), lineWidth: 0.75))
                    .shadow(color: .black.opacity(0.22), radius: 0.6, y: 0.6)
            }
    }
}

/// The system sidebar material behind the Settings sidebar in light mode.
private struct SidebarMaterial: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .sidebar
        view.blendingMode = .behindWindow
        view.state = .followsWindowActiveState
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}
