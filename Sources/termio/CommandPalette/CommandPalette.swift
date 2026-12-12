import AppKit
import SwiftUI

/// Which palette is up. otty/VS Code's split: Open Quickly (⌘⇧O) jumps to
/// *things* — sessions, recent projects, files — while the Command Palette
/// (⌘⇧P) runs *verbs* — app actions. One panel, two modes; mixing both in a
/// single list buries the actions under a wall of same-named sessions and
/// muddles the mental model.
enum PaletteMode: Equatable {
    case openQuickly
    case commands
    /// Live theme browsing (opened from the "Change Theme" command). Edits only
    /// the slot matching the current appearance, previews on highlight, commits on
    /// Return, and reverts on Esc — the terminal is the preview surface.
    case themes
    /// The machines in the sidebar; Return shows one, as the host switcher does.
    case hosts
    /// The `~/.ssh/config` hosts; Return opens a terminal on one.
    case newTerminalOnHost
    /// A path typed with completion on this Mac; Return opens it as a project.
    case folders
    /// The search field edits this tab's name; Return keeps it.
    case renameTab(Session.ID)

    /// A page opened from Commands: a back chevron and Esc return there. The
    /// macOS submenu rule applies, so the command that opens one carries a
    /// chevron and no ellipsis.
    var isDrillIn: Bool {
        switch self {
        case .openQuickly, .commands: return false
        case .themes, .hosts, .newTerminalOnHost, .folders, .renameTab: return true
        }
    }

    /// The command that opened the page, shown beside the back chevron so a
    /// typed query never hides which page it filters.
    var scopeTitle: String? {
        switch self {
        case .openQuickly, .commands: return nil
        case .themes: return localized("Change Theme")
        case .hosts: return localized("Switch Host")
        case .newTerminalOnHost: return localized("New Terminal on Host")
        case .folders: return localized("Go to Folder")
        case .renameTab: return localized("Rename Tab")
        }
    }
}

/// The shared palette panel behind ⌘⇧O (Open Quickly) and ⌘⇧P (Command
/// Palette). One searchable list, fuzzy-matched (otty-style subsequence
/// scoring — word-boundary and consecutive hits win; no learned ranking).
///
/// Open Quickly sections: every session, recently-closed projects, and — once
/// a query is typed — the current project's files (`git ls-files`, so ignore
/// rules apply). The Command Palette lists every app action with its shortcut;
/// ⌘↩ runs one and keeps the palette open for chaining (otty's behaviour).
///
/// Presented in its own floating `NSPanel` (see `AppDelegate`), Xcode
/// Open-Quickly style, NOT as a SwiftUI overlay: the terminal surfaces are
/// NSViews, and AppKit draws child NSViews above the hosting view's SwiftUI
/// canvas — an in-tree overlay renders *underneath* the terminals no matter
/// its ZStack order. A panel also gets keyboard focus for free (it becomes the
/// key window), and floats with no backdrop dimming.
///
/// Keyboard: a *local* keyDown monitor consumes ↑/↓/Return/Esc before the
/// responder chain can hand them to the search field, and the search field
/// claims focus with a short retry loop.
struct CommandPaletteView: View {
    @EnvironmentObject var store: TermioStore
    let onClose: () -> Void

    /// The panel's fixed size — stable like VS Code's palette, whatever the
    /// result count; the list scrolls inside.
    static let panelSize = CGSize(width: 440, height: 430)
    /// Marks the panel, so the key monitor acts only on keys typed into it, never on a
    /// sheet or alert a command opens while the monitor is still installed.
    static let panelIdentifier = NSUserInterfaceItemIdentifier("termio.palette")

    /// File-listing cap: enough for any sane repo, a guardrail for monorepos.
    private static let fileLimit = 5000
    /// How many file matches show per query — files are the long tail, and
    /// past this the user should just keep typing.
    private static let fileMatchLimit = 20
    /// Go to Folder's cap: a folder with more matches than this needs more letters.
    private static let folderMatchLimit = 200

    @State private var query = ""
    /// The row the keyboard picked, by id. `nil` means the default row (see
    /// `selection(in:)`), and so does an id the list no longer holds, so a list
    /// that shrinks under the selection never leaves it pointing at nothing.
    @State private var selectedID: String?
    /// The row under the pointer. Kept apart from `selectedID`: rows scrolling
    /// under a resting pointer must not move the keyboard's row or preview a theme.
    @State private var hoveredID: String?
    @State private var keyMonitor: Any?
    @State private var projectFiles: [ProjectFile] = []
    /// The project `projectFiles` lists, so a tab switch to another project
    /// while the palette stays up (⌘↩) lists that project's files.
    @State private var projectFilesRoot: String?
    /// The newest listing request. A finished listing that is not the newest
    /// is dropped, even for the same project (A → B → A).
    @State private var projectFilesRequest = UUID()
    /// The slot theme to fall back to: the one in use when theme browsing began,
    /// or the last one applied with ⌘↩. Restored on Esc/dismiss so arrow-key
    /// preview is no-risk. `nil` whenever the palette isn't browsing themes.
    @State private var themeSnapshot: String?
    /// Set once the user commits a theme with Return or a click, so leaving the
    /// mode keeps it instead of reverting to the snapshot.
    @State private var themeCommitted = false
    /// Go to Folder's rows for the typed path, listed when the path changes
    /// rather than on every render.
    @State private var folderItems: [PaletteItem] = []
    @FocusState private var searchFocused: Bool
    /// Which list edges have rows scrolled under them; each edge's hairline
    /// shows only then. macOS 14 cannot observe scrolling, so both stay drawn.
    @State private var scrolledEdges = ScrolledEdges.initial

    var body: some View {
        let items = filtered
        let current = selection(in: items)
        let currentItem = items.first { $0.id == current }
        VStack(spacing: 0) {
            searchField
            Hairline(isVisible: scrolledEdges.top)
            itemList(items, current: current)
            Hairline(isVisible: scrolledEdges.bottom)
            footer(for: currentItem)
        }
        // No background here: SwiftUI materials only sample within their own
        // window, and this panel contains nothing but the palette — they'd
        // collapse to an opaque grey. The glass backdrop lives on the panel's
        // AppKit contentView (see `AppDelegate.paletteBackdrop`).
        .frame(width: Self.panelSize.width, height: Self.panelSize.height)
        .onAppear {
            installKeyMonitor()
            claimSearchFocus(attempt: 0)
            loadProjectFiles()
        }
        .onDisappear {
            removeKeyMonitor()
            // A live preview the panel is torn down mid-browse (dismissed by
            // clicking away) still needs reverting.
            endThemeBrowsing(commit: themeCommitted)
        }
        // Pressing the other shortcut while open switches modes in place —
        // stale search text from the previous mode would just show "No matches".
        // Typing resets the selection in the field's binding, not in an
        // `onChange(of: query)`: that would also fire for this reset, one pass
        // later, and move the selection off the theme browsing just landed on.
        .onChange(of: store.paletteMode) { old, new in
            // Leaving themes without committing restores the snapshot.
            if old == .themes, new != .themes { endThemeBrowsing(commit: themeCommitted) }
            if new == .themes { beginThemeBrowsing() }
            resetField(for: new)
            loadProjectFiles()
        }
        .onChange(of: query) { _, _ in
            if mode == .folders { refreshFolders() }
        }
        .onChange(of: store.selectedSessionID) { _, _ in loadProjectFiles() }
        // Live-preview the selected theme on the open terminals (same recolor
        // path as Settings). Keyed on the resolved row, not `selectedID`, so
        // filtering that puts another theme on the default row previews it too.
        // Also keyed on whether anything is picked or typed: typing "default"
        // can leave the same row on top, and it must preview then.
        .onChange(of: PreviewKey(row: current, isPicked: selectedID != nil || !trimmedQuery.isEmpty)) { _, key in
            previewTheme(key.row, in: items)
        }
    }

    /// The row Return runs: the keyboard's pick while the list still holds it,
    /// else the theme in use (so browsing starts from the current look), else
    /// the first row.
    private func selection(in items: [PaletteItem]) -> String? {
        if let selectedID, items.contains(where: { $0.id == selectedID }) { return selectedID }
        if mode == .themes, trimmedQuery.isEmpty, let snapshot = themeSnapshot,
           items.contains(where: { $0.id == Self.themeID(snapshot) }) {
            return Self.themeID(snapshot)
        }
        return items.first?.id
    }

    private func moveSelection(by step: Int) {
        let items = filtered
        guard !items.isEmpty else { return }
        let index = selection(in: items).flatMap { id in items.firstIndex { $0.id == id } } ?? 0
        selectedID = items[min(max(index + step, 0), items.count - 1)].id
    }

    private func previewTheme(_ id: String?, in items: [PaletteItem]) {
        guard mode == .themes, let snapshot = themeSnapshot else { return }
        // Nothing picked and nothing typed: show the snapshot. This also covers
        // a slot theme missing from the library, where the default row is
        // "Default Theme" and previewing it would replace the user's theme.
        if selectedID == nil, trimmedQuery.isEmpty {
            setCurrentSlotTheme(snapshot)
            return
        }
        guard let id, let item = items.first(where: { $0.id == id }),
              case .theme(let name) = item.kind else { return }
        setCurrentSlotTheme(name)
    }

    /// The presented mode. The store owns it so the View-menu shortcuts can
    /// flip modes while the panel stays up; `.commands` covers the nil gap
    /// during dismissal.
    private var mode: PaletteMode { store.paletteMode ?? .commands }

    private var placeholder: String {
        switch mode {
        case .openQuickly: return localized("Jump to tab, project, or file…")
        case .commands: return localized("Run a command…")
        case .themes: return localized("Search themes…")
        case .hosts, .newTerminalOnHost: return localized("Search hosts…")
        case .folders: return localized("Type a path…")
        case .renameTab: return localized("Tab name")
        }
    }

    /// What an empty list says, in the words of the page it is on.
    private var emptyText: String {
        switch mode {
        case .folders: return localized("No Folders")
        case .renameTab: return localized("Type a Name")
        default: return localized("No Results")
        }
    }

    // MARK: - Pieces

    private var searchField: some View {
        HStack(spacing: 10) {
            if let scope = mode.scopeTitle {
                // A page opened from Commands; the chevron goes back.
                BackButton { store.paletteMode = .commands }
                ScopeChip(title: scope)
            } else {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .frame(width: 18)
                    .accessibilityHidden(true)
            }
            TextField(placeholder, text: Binding(
                get: { query },
                set: { query = $0; selectedID = nil }
            ))
            .textFieldStyle(.plain)
            .font(.system(size: 14))
            .focused($searchFocused)
        }
        .padding(.horizontal, 18)
        .frame(height: 40)
    }

    private func itemList(_ items: [PaletteItem], current: String?) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0) {
                    // Scrolling back to the first row scrolls here, so the
                    // first section heading comes back into view with it.
                    Color.clear.frame(height: 0).id(Self.listTopID)
                    // Headers only when the list actually spans sections —
                    // a lone "Tabs" banner over everything is noise.
                    let sectioned = Set(items.map(\.section)).count > 1
                        && !(mode == .commands && !trimmedQuery.isEmpty)
                    ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                        if sectioned, index == 0 || items[index - 1].section != item.section,
                           let title = item.section.title {
                            sectionHeader(title, isFirst: index == 0)
                        }
                        // Identity must stay the item's id: an .id(index)
                        // override makes row 0 "the same view" across queries,
                        // and LazyVStack then reuses its cached content — the
                        // list freezes on stale rows while filtering.
                        Button { run(item) } label: {
                            PaletteRow(item: item,
                                       isHighlighted: item.id == current,
                                       isCurrent: isCurrent(item))
                        }
                        .buttonStyle(InkRowStyle(isHighlighted: item.id == current,
                                                 isHovered: item.id == hoveredID,
                                                 cornerRadius: 8))
                        .focusable(false)
                        .id(item.id)
                        .onHover { inside in
                                if inside {
                                    hoveredID = item.id
                                } else if hoveredID == item.id {
                                    hoveredID = nil
                                }
                            }
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
            }
            .trackingScrolledEdges($scrolledEdges)
            .overlay {
                if items.isEmpty {
                    Text(emptyText)
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                }
            }
            .onChange(of: current) { _, id in
                guard let id else { return }
                proxy.scrollTo(id == items.first?.id ? Self.listTopID : id, anchor: nil)
            }
        }
    }

    private func sectionHeader(_ text: String, isFirst: Bool) -> some View {
        Text(text)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10)
            .padding(.top, isFirst ? 4 : 10)
            .padding(.bottom, 4)
    }

    /// The checkmark rows: the selected tab, and the theme Esc would return to.
    private func isCurrent(_ item: PaletteItem) -> Bool {
        switch item.kind {
        case .session(let session): return store.selectedSessionID == session.id
        case .theme(let name): return themeSnapshot == name
        case .host(let host): return host.id == shownHost.id
        default: return false
        }
    }

    /// The machine the window under the palette shows, the one Switch Host starts from.
    private var shownHost: Workspace {
        guard let context = MainWindowController.active?.context else { return store.currentWorkspace }
        return store.shownHost(selection: context.selectedSessionID, emptyHost: context.emptyHostID)
    }

    /// Every key the palette takes, named for the row it would act on. A hint
    /// that cannot act right now dims but keeps its place, so the bar never shifts.
    private func footer(for item: PaletteItem?) -> some View {
        let opensWindow: Bool = {
            if case .action(let action)? = item?.kind { return Self.windowActionIDs.contains(action.id) }
            return false
        }()
        let drillsIn = item?.drillsIn ?? false
        let returnLabel: String
        switch mode {
        case _ where drillsIn: returnLabel = localized("Open")
        case .openQuickly, .folders: returnLabel = localized("Open")
        case .commands: returnLabel = localized("Run")
        case .themes: returnLabel = localized("Apply")
        case .hosts: returnLabel = localized("Switch")
        case .newTerminalOnHost: returnLabel = localized("Connect")
        case .renameTab: returnLabel = localized("Rename")
        }
        return HStack(spacing: 14) {
            if mode.isDrillIn {
                FooterHint(label: localized("Back"), keys: ["⎋"], isEnabled: true)
            }
            Spacer(minLength: 0)
            switch mode {
            case .folders:
                // Tab steps into the highlighted folder, as a shell completes one.
                FooterHint(label: localized("Go Into"), keys: ["⇥"], isEnabled: item?.isSubfolder ?? false)
            case .openQuickly, .commands, .themes:
                FooterHint(label: localized("Keep Open"), keys: ["⌘", "↩"],
                           isEnabled: item != nil && !opensWindow && !drillsIn)
            case .hosts, .newTerminalOnHost, .renameTab:
                EmptyView()
            }
            FooterHint(label: returnLabel, keys: ["↩"], isEnabled: item != nil)
        }
        .padding(.horizontal, 18)
        .frame(height: 34)
    }

    // MARK: - Items

    private var allItems: [PaletteItem] {
        switch mode {
        case .openQuickly: return openQuicklyItems
        case .commands: return commandItems
        case .themes: return themeItems
        case .hosts: return hostItems
        case .newTerminalOnHost: return remoteHostItems
        case .folders: return folderItems
        case .renameTab(let id): return renameItems(id)
        }
    }

    /// Every machine in the sidebar, in its order. A host blocked on the person says so,
    /// as the sidebar's switcher does.
    private var hostItems: [PaletteItem] {
        let current = shownHost.id
        return store.orderedWorkspaces.map { host in
            .init(id: "host-\(host.id.uuidString)", kind: .host(host), section: .hosts,
                  title: host.device.displayName,
                  subtitle: host.id != current && store.hostNeedsYou(host.id) ? localized("Needs You") : nil)
        }
    }

    /// The globe ＋'s list: machines Termio has used, then the rest of `~/.ssh/config`,
    /// then Add Host… for one that is in neither.
    private var remoteHostItems: [PaletteItem] {
        let known = DeviceRoster.known(in: store)
        let aliases = known.compactMap(\.alias) + DeviceRoster.unusedAliases(known: known)
        var items: [PaletteItem] = aliases.map { alias in
            .init(id: "ssh-\(alias)", kind: .remoteHost(alias: alias), section: .hosts,
                  title: alias, subtitle: nil)
        }
        if let add = availableActions.first(where: { $0.id == "add-host" }) {
            items.append(.init(id: "action-add-host", kind: .action(add), section: .hosts,
                               title: add.title, subtitle: nil))
        }
        return items
    }

    /// One row that shows the name as typed, on the tab it will rename.
    private func renameItems(_ id: Session.ID) -> [PaletteItem] {
        guard let session = store.session(id), !trimmedQuery.isEmpty else { return [] }
        let place = store.project(for: id)?.name ?? store.workspace(for: id)?.device.displayName
        return [.init(id: "rename", kind: .rename(session), section: .sessions,
                      title: trimmedQuery, subtitle: place)]
    }

    /// Lists the folders under the path typed so far: its own folder when the path
    /// ends in a slash, then every subfolder whose name starts with the last part.
    /// Hidden folders show once that part starts with a dot.
    private func refreshFolders() {
        let typed = query.trimmingCharacters(in: .whitespaces)
        let expanded = (typed as NSString).expandingTildeInPath
        let isDirectoryPath = typed.isEmpty || typed.hasSuffix("/")
        let parent = isDirectoryPath ? (expanded.isEmpty ? "/" : expanded)
                                     : (expanded as NSString).deletingLastPathComponent
        let prefix = isDirectoryPath ? "" : (expanded as NSString).lastPathComponent
        var items: [PaletteItem] = []
        if isDirectoryPath {
            items.append(folderItem(path: parent, isSubfolder: false))
        }
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: parent)
        } catch {
            // A path that does not exist yet is the common case while typing.
            Log.app.debug("go to folder: cannot list \(parent, privacy: .private): \(error.localizedDescription)")
            folderItems = items
            return
        }
        let matches = names
            .filter { prefix.hasPrefix(".") || !$0.hasPrefix(".") }
            .filter { prefix.isEmpty || $0.lowercased().hasPrefix(prefix.lowercased()) }
            .map { (parent as NSString).appendingPathComponent($0) }
            .filter { path in
                var isDirectory: ObjCBool = false
                return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
            }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            .prefix(Self.folderMatchLimit)
        items += matches.map { folderItem(path: $0, isSubfolder: true) }
        folderItems = items
    }

    private func folderItem(path: String, isSubfolder: Bool) -> PaletteItem {
        let shown = (path as NSString).abbreviatingWithTildeInPath
        return .init(id: "folder-\(path)", kind: .folder(path: path, isSubfolder: isSubfolder),
                     section: .folders,
                     title: isSubfolder ? (path as NSString).lastPathComponent : shown,
                     subtitle: isSubfolder ? nil : localized("This Folder"))
    }

    private var openQuicklyItems: [PaletteItem] {
        var items: [PaletteItem] = []
        // Every session in the app, not the workspace the sidebar is showing:
        // Open Quickly is how you get *back* to something, and a scope you have
        // to guess at first is the opposite of that.
        let manyHosts = store.hasMultipleWorkspaces
        for group in store.sidebarSessionGroups {
            for session in group.sessions {
                items.append(.init(
                    id: "session-\(session.id.uuidString)",
                    kind: .session(session),
                    section: .sessions,
                    title: store.displayTitle(for: session),
                    subtitle: group.header(namesHost: manyHosts)
                ))
            }
        }
        // Only folders that aren't already open — the open ones are reachable
        // through their sessions above.
        let openPaths = Set(store.projects.map(\.path))
        for recent in store.settings.recentProjects where !openPaths.contains(recent.path) {
            items.append(.init(
                id: "recent-\(recent.path)",
                kind: .recentProject(recent),
                section: .recentProjects,
                title: recent.name,
                subtitle: (recent.path as NSString).abbreviatingWithTildeInPath
            ))
        }
        for file in projectFiles {
            items.append(.init(
                id: "file-\(file.relative)",
                kind: .file(file),
                section: .files,
                title: file.url.lastPathComponent,
                // The folder only: the title already names the file, and a
                // file at the root has no folder to show.
                subtitle: {
                    let folder = (file.relative as NSString).deletingLastPathComponent
                    return folder.isEmpty ? nil : folder
                }(),
                searchKey: file.relative
            ))
        }
        return items
    }

    private var commandItems: [PaletteItem] {
        availableActions.map { action in
            .init(id: "action-\(action.id)", kind: .action(action),
                  section: PaletteSection.forAction(action.id), title: action.title, subtitle: nil,
                  shortcut: action.shortcut)
        }
    }

    /// Every app action, minus the ones that could only no-op right now (the
    /// pane verbs need a pane), so the list never advertises dead rows.
    private var availableActions: [PaletteAction] {
        var actions: [PaletteAction] = []
        let keys = KeybindingStore.shared
        if store.selectedSessionID != nil {
            actions.append(.init(id: "split-right", title: localized("Split Right"),
                                 icon: .layoutColumns, shortcut: keys.display(for: .splitRight)) {
                $0.splitSelectedPane(.horizontal)
            })
            actions.append(.init(id: "split-left", title: localized("Split Left"),
                                 icon: .layoutColumns, shortcut: keys.display(for: .splitLeft)) {
                $0.splitSelectedPane(.horizontal, slot: .first)
            })
            actions.append(.init(id: "split-down", title: localized("Split Down"),
                                 icon: .layoutRows, shortcut: keys.display(for: .splitDown)) {
                $0.splitSelectedPane(.vertical)
            })
            actions.append(.init(id: "split-up", title: localized("Split Up"),
                                 icon: .layoutRows, shortcut: keys.display(for: .splitUp)) {
                $0.splitSelectedPane(.vertical, slot: .first)
            })
        }
        if store.splitRoot != nil {
            actions.append(.init(id: "zoom-split", title: localized("Zoom Split"),
                                 icon: .expand,
                                 shortcut: keys.display(for: .splitZoom)) {
                $0.toggleSelectedPaneZoom()
            })
            actions.append(.init(id: "ungroup", title: localized("Ungroup"),
                                 icon: .square, shortcut: keys.display(for: .ungroup)) {
                $0.ungroupSelectedPane()
            })
            for (id, command, selector) in [
                ("focus-left", KeyCommandID.focusPaneLeft, #selector(AppDelegate.focusPaneLeft(_:))),
                ("focus-right", .focusPaneRight, #selector(AppDelegate.focusPaneRight(_:))),
                ("focus-up", .focusPaneUp, #selector(AppDelegate.focusPaneUp(_:))),
                ("focus-down", .focusPaneDown, #selector(AppDelegate.focusPaneDown(_:))),
            ] {
                actions.append(.init(id: id, title: KeyCommandCatalog.info(command).title,
                                     icon: .arrowsLeftRight,
                                     shortcut: keys.display(for: command)) { _ in
                    NSApp.sendAction(selector, to: nil, from: nil)
                })
            }
        }
        // The Session menu's cycling verbs, whenever there's something to cycle.
        if !store.sidebarSessionGroups.isEmpty {
            for (id, command, selector) in [
                ("next-session", KeyCommandID.nextSession, #selector(AppDelegate.nextSession(_:))),
                ("previous-session", .previousSession, #selector(AppDelegate.previousSession(_:))),
            ] {
                actions.append(.init(id: id, title: KeyCommandCatalog.info(command).title,
                                     icon: .arrowsLeftRight,
                                     shortcut: keys.display(for: command)) { _ in
                    NSApp.sendAction(selector, to: nil, from: nil)
                })
            }
        }
        // Close Session takes the selected row, so it is listed only when there is
        // one — unlike ⌘W, which stays live so it can fall through to the window.
        if let sid = store.selectedSessionID {
            actions.append(.init(id: "close-session", title: localized("Close Tab"),
                                 icon: .close, shortcut: keys.display(for: .closeSession)) {
                $0.requestCloseSession(sid)
            })
            actions.append(.init(id: "rename-tab", title: localized("Rename Tab"),
                                 icon: nil, symbol: "pencil", shortcut: nil,
                                 switchesMode: .renameTab(sid)) { _ in })
        }
        // The branch verb (File menu), listed only when the selected session
        // lives in a real git project — the menu bar's own enablement rule.
        if let sid = store.selectedSessionID, let project = store.project(for: sid),
           project.branch != "—" {
            actions.append(.init(id: "new-pull-request", title: localized("New Pull Request"),
                                 icon: .gitPullRequest,
                                 shortcut: keys.display(for: .newPullRequest)) { _ in
                NSApp.sendAction(#selector(AppDelegate.newPullRequest(_:)), to: nil, from: nil)
            })
        }
        actions.append(.init(id: "new-terminal", title: localized("New Terminal"),
                             icon: .plusSquare, shortcut: keys.display(for: .newTerminal)) {
            $0.addTerminalHere()
        })
        // One "New … Session" verb per enabled agent, in the selected session's
        // project. Listed only while one is selected: an agent starts in a project.
        let selectedProject = store.selectedSessionID.flatMap(store.project(for:))
        for agent in enabledAgentPresets(store.settings) where agent != .terminal && selectedProject != nil {
            actions.append(.init(id: "new-session-\(agent.id)",
                                 title: localized("New \(agent.displayName) Tab"),
                                 icon: nil, agent: agent, shortcut: nil) { store in
                if let sid = store.selectedSessionID, let project = store.project(for: sid) {
                    store.addSession(to: project.id, agent: agent)
                }
            })
        }
        actions.append(.init(id: "new-ssh", title: localized("New SSH Connection…"),
                             icon: .network, shortcut: nil) {
            $0.presentSSHConnectPanel()
        })
        actions.append(.init(id: "new-terminal-on-host", title: localized("New Terminal on Host"),
                             icon: nil, symbol: SymbolGlyph.globeBadgePlus, shortcut: nil,
                             switchesMode: .newTerminalOnHost) { _ in })
        if store.hasMultipleWorkspaces {
            actions.append(.init(id: "switch-host", title: localized("Switch Host"),
                                 icon: .network, shortcut: nil, switchesMode: .hosts) { _ in })
        }
        actions.append(.init(id: "add-host", title: localized("Add Host…"),
                             icon: .plusSquare, shortcut: nil) { _ in
            NSApp.sendAction(#selector(AppDelegate.addSSHHost(_:)), to: nil, from: nil)
        })
        actions.append(.init(id: "set-up-termio", title: localized("Set Up Termio"),
                             icon: .home, shortcut: nil) {
            $0.openSetup()
        })
        actions.append(.init(id: "open-project", title: localized("Open Project…"),
                             icon: .folder, shortcut: keys.display(for: .openProject)) {
            $0.presentOpenProjectPanel()
        })
        actions.append(.init(id: "go-to-folder", title: localized("Go to Folder"),
                             icon: .folder, shortcut: nil, switchesMode: .folders) { _ in })
        // One shared "Aa" glyph for the font-size trio: Hugeicons has no
        // larger/smaller/reset variants, so the titles carry the distinction.
        for (id, title, command, selector) in [
            ("font-increase", localized("Increase Font Size"),
             KeyCommandID.increaseFontSize, #selector(AppDelegate.increaseFontSize(_:))),
            ("font-decrease", localized("Decrease Font Size"),
             .decreaseFontSize, #selector(AppDelegate.decreaseFontSize(_:))),
            ("font-reset", localized("Reset Font Size"),
             .resetFontSize, #selector(AppDelegate.resetFontSize(_:))),
        ] {
            actions.append(.init(id: id, title: title, icon: .textFont,
                                 shortcut: keys.display(for: command)) { _ in
                NSApp.sendAction(selector, to: nil, from: nil)
            })
        }
        actions.append(.init(id: "toggle-sidebar", title: localized("Toggle Sidebar"),
                             icon: .sidebarLeft, shortcut: nil) { _ in
            NSApp.sendAction(#selector(AppDelegate.toggleNavigator(_:)), to: nil, from: nil)
        })
        // Project Files opens beside the selected tab, so it needs one.
        if store.selectedSessionID != nil {
            actions.append(.init(id: "toggle-files", title: localized("Toggle Project Files"),
                                 icon: .sidebarRight, shortcut: keys.display(for: .toggleProjectFiles)) { _ in
                NSApp.sendAction(#selector(AppDelegate.toggleFilesInspector(_:)), to: nil, from: nil)
            })
        }
        actions.append(.init(id: "change-theme", title: localized("Change Theme"),
                             icon: nil, symbol: "paintpalette", shortcut: nil,
                             switchesMode: .themes) { _ in })
        actions.append(.init(id: "settings", title: localized("Settings…"),
                             icon: .settings, shortcut: "⌘,") { _ in
            NSApp.sendAction(#selector(AppDelegate.showSettings(_:)), to: nil, from: nil)
        })
        // The pairing QR left the sidebar for this Mac's Serving section
        // (RFC §D9). Pairing is an action, so this is where it is paid back —
        // one search away instead of a duplicate settings entry.
        actions.append(.init(id: "pair-phone", title: localized("Pair iPhone…"),
                             icon: .smartPhoneWifi, shortcut: nil) { _ in
            NSApp.sendAction(#selector(AppDelegate.pairPhone(_:)), to: nil, from: nil)
        })
        actions.append(.init(id: "check-updates", title: localized("Check for Updates…"),
                             icon: .refresh, shortcut: nil) { _ in
            NSApp.sendAction(#selector(AppDelegate.checkForUpdates(_:)), to: nil, from: nil)
        })
        if AppChannel.isDev {
            // Faithful fault injector for the hollow-cursor race. Once this panel has
            // closed, TerminalPane finds the selected terminal's real AppKit view,
            // makes it first responder, then resigns it while the main window stays
            // key. Fix ON → focus is reasserted on the next runloop; fix OFF → the
            // cursor stays hollow. Watch the `focus` log category for both events.
            actions.append(.init(id: "debug-orphan-focus", title: "Debug: Orphan Terminal Focus",
                                 icon: .cursorDisabled, shortcut: nil) { _ in
                Log.focus.info("fault injector: invoked, posting first-responder orphan in 0.35s")
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                    NotificationCenter.default.post(name: .termioDebugOrphanFocus, object: nil)
                }
            })
            // Dumps the selected terminal's layer tree (stdout + `app` log) —
            // run while a rendering glitch is on screen to tell a doubled or
            // stale render layer from a presentation-timing artifact.
            actions.append(.init(id: "debug-dump-layers", title: "Debug: Dump Terminal Layers",
                                 icon: nil, symbol: "square.3.layers.3d", shortcut: nil) { _ in
                NotificationCenter.default.post(name: .termioDebugDumpLayers, object: nil)
            })
            // Renders the main window into /tmp/termio-dev-window.png and writes the full
            // AppKit view hierarchy (class, frame, hidden, layer bg) to
            // /tmp/termio-dev-views.txt — self-rendering needs no Screen Recording grant,
            // so an agent can "see" a layout glitch it reproduced. Delayed so the palette
            // panel has closed and any transition has settled before the capture.
            actions.append(.init(id: "debug-snapshot-window", title: "Debug: Snapshot Window",
                                 icon: nil, symbol: "camera", shortcut: nil) { _ in
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                    DebugWindowSnapshot.capture()
                }
            })
        }
        return actions
    }

    // MARK: - Themes

    /// The theme selector's rows: a "Terminal default" reset plus every theme
    /// matching the slot's brightness — the user's own files and the built-in 67 —
    /// so the palette can never apply one that renders the wrong way.
    private var themeItems: [PaletteItem] {
        let dark = slotIsDark
        // Return-to-default leads; the label names the slot being edited so
        // "default" isn't ambiguous.
        var items: [PaletteItem] = [
            themeItem(name: "", title: dark ? localized("Default Dark Theme") : localized("Default Light Theme"))
        ]
        let selection = dark ? store.settings.darkThemeName : store.settings.lightThemeName
        items += ThemeLibrary.selectableNames(dark: dark, selection: selection).map { themeItem(name: $0) }
        return items
    }

    private static let listTopID = "palette-list-top"

    /// Commands that open a window or sheet. Key moves there, which closes the
    /// palette, so ⌘↩ cannot keep it open.
    private static let windowActionIDs: Set<String> = [
        "new-ssh", "add-host", "open-project", "settings", "pair-phone", "check-updates",
    ]

    private static func themeID(_ name: String) -> String {
        "theme-\(name.isEmpty ? "__default__" : name)"
    }

    private func themeItem(name: String, title: String? = nil,
                           section: PaletteSection = .themes) -> PaletteItem {
        .init(id: Self.themeID(name),
              kind: .theme(name: name), section: section,
              title: title ?? name, subtitle: nil)
    }

    /// Which slot the palette edits — the one the terminals render right now, so
    /// changing "the theme" changes what's on screen. Mirrors how the surfaces pick
    /// a slot: pinned modes are fixed, System follows the effective appearance.
    private var slotIsDark: Bool {
        switch store.settings.appearanceMode {
        case .light: return false
        case .dark: return true
        case .system: return NSApp.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        }
    }

    private var currentSlotThemeName: String {
        slotIsDark ? store.settings.darkThemeName : store.settings.lightThemeName
    }

    /// Writes the current slot's theme, which fires `AppSettings.objectWillChange`
    /// and recolors every open surface (see `applyAppearanceToOpenSurfaces`).
    private func setCurrentSlotTheme(_ name: String) {
        if slotIsDark {
            store.settings.darkThemeName = name
        } else {
            store.settings.lightThemeName = name
        }
    }

    /// The default row then lands on the theme in use (see `selection(in:)`),
    /// so browsing starts from the current look.
    private func beginThemeBrowsing() {
        themeSnapshot = currentSlotThemeName
        themeCommitted = false
        selectedID = nil
    }

    private func endThemeBrowsing(commit: Bool) {
        if !commit, let snapshot = themeSnapshot { setCurrentSlotTheme(snapshot) }
        themeSnapshot = nil
        themeCommitted = false
    }

    /// Fuzzy filter + rank. Empty query shows the browsable sets (sessions,
    /// recents, every command) but no files — 5000 unranked paths is a wall,
    /// and files only mean anything once the user starts describing one.
    /// The query as matching sees it. Every check of "nothing typed" uses this,
    /// so a typed space never counts as a query in one place and not another.
    private var trimmedQuery: String { query.trimmingCharacters(in: .whitespaces) }

    private var filtered: [PaletteItem] {
        // The query is a path or a name there, not a search; the rows already answer it.
        switch mode {
        case .folders, .renameTab: return allItems
        default: break
        }
        let trimmed = trimmedQuery
        guard !trimmed.isEmpty else {
            return allItems
                .enumerated()
                .filter { $0.element.section != .files }
                .sorted { ($0.element.section.rawValue, $0.offset) < ($1.element.section.rawValue, $1.offset) }
                .map(\.element)
        }
        var fileCount = 0
        return allItems
            .enumerated()
            .compactMap { index, item -> (item: PaletteItem, index: Int, score: Int)? in
                guard let score = FuzzySearch.score(trimmed, in: item.searchKey) else { return nil }
                return (item, index, score)
            }
            // Section first (things before the file long-tail), then score.
            // Command groups are one rank: a query finds the best verb, wherever
            // it is filed.
            .sorted {
                ($0.item.section.searchRank, -$0.score, $0.index)
                    < ($1.item.section.searchRank, -$1.score, $1.index)
            }
            .filter { entry in
                guard entry.item.section == .files else { return true }
                fileCount += 1
                return fileCount <= Self.fileMatchLimit
            }
            .map(\.item)
    }

    /// Moves the open panel to another page. The field is reset here, in the same turn
    /// as the key that asked for it: the `onChange` that also resets it runs a pass
    /// later, and a second key in between would act on the old page's text and rows.
    private func switchMode(to target: PaletteMode) {
        resetField(for: target)
        store.paletteMode = target
    }

    /// The text and rows a page opens with. Safe to run twice for one change.
    private func resetField(for mode: PaletteMode?) {
        query = ""
        selectedID = nil
        folderItems = []
        switch mode {
        case .folders:
            query = "~/"
            refreshFolders()
        case .renameTab(let id):
            // The current name, selected, so typing replaces it and an
            // arrow key keeps it to edit.
            guard let session = store.session(id) else { return }
            query = store.displayTitle(for: session)
            selectPrefilledName(query, attempt: 0)
        default:
            break
        }
    }

    /// Selects the whole name once the field editor holds it. SwiftUI writes the text
    /// to the field a pass after `query` changes, so selecting at once would select
    /// the old text and leave the caret after the new name.
    private func selectPrefilledName(_ name: String, attempt: Int) {
        guard attempt < 8, case .renameTab = mode, query == name else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.02 * Double(attempt)) {
            let panel = NSApp.windows.first { $0.identifier == Self.panelIdentifier }
            if let editor = panel?.firstResponder as? NSTextView, editor.string == name {
                editor.selectAll(nil)
            } else {
                selectPrefilledName(name, attempt: attempt + 1)
            }
        }
    }

    private func run(_ item: PaletteItem, keepOpen: Bool = false) {
        // Mode-switch commands (Change Theme) re-drive the open panel into a new
        // mode rather than closing it.
        if case .action(let action) = item.kind, let target = action.switchesMode {
            switchMode(to: target)
            return
        }
        // Commit a theme before dismissing, so leaving the mode keeps it instead
        // of reverting to the snapshot.
        // ⌘↩ applies and keeps browsing: the applied theme becomes the one Esc
        // returns to, not a commit of whatever is previewed when the palette closes.
        if case .theme(let name) = item.kind {
            setCurrentSlotTheme(name)
            if keepOpen { themeSnapshot = name } else { themeCommitted = true }
        }
        if !keepOpen { onClose() }
        switch item.kind {
        case .session(let session):
            store.selectedSessionID = session.id
        case .recentProject(let recent):
            // Reopens a closed folder or selects an already-open one — the
            // welcome page's one-click semantics.
            store.addProject(at: URL(fileURLWithPath: recent.path))
        case .file(let file):
            store.openFileInEditor(file.url)
        case .action(let action):
            action.perform(store)
        case .theme:
            break // already applied above
        case .host(let host):
            // The same window the palette opened over, `AppDelegate.mainWindow`'s choice.
            if let context = (MainWindowController.active ?? MainWindowController.all.first)?.context {
                store.switchHost(to: host.id, in: context)
            }
        case .remoteHost(let alias):
            store.addRemoteTerminal(host: alias)
        case .folder(let path, _):
            store.addProject(at: URL(fileURLWithPath: path))
        case .rename(let session):
            // An untouched name stays automatic: writing it would freeze a title that
            // follows the folder or the agent's own title.
            if trimmedQuery != store.displayTitle(for: session) {
                store.setTabName(query, for: session.id)
            }
        }
    }

    /// Tab enters the highlighted row: a drill-in command opens its page, and in
    /// Go to Folder a subfolder becomes the typed path.
    private func enter(_ item: PaletteItem) {
        if case .folder(let path, true) = item.kind {
            query = (path as NSString).abbreviatingWithTildeInPath + "/"
            selectedID = nil
            // Now, not in `onChange(of: query)`: a fast Return would open the old folder.
            refreshFolders()
        } else if item.drillsIn {
            run(item)
        }
    }

    // MARK: - Project files

    /// The project whose files ⌘⇧O searches: the selected session's, falling
    /// back to the most recently active one when nothing is selected.
    private var currentProject: Project? {
        if let sid = store.selectedSessionID, let project = store.project(for: sid) {
            return project
        }
        return store.orderedProjects.first
    }

    /// Lists the current project's files off the main thread. Loaded once per
    /// palette presentation — the working tree won't meaningfully change in
    /// the seconds a palette is up.
    private func loadProjectFiles() {
        guard mode == .openQuickly else { return }
        guard let path = currentProject?.path else {
            // The last project closed: its files must not stay searchable, and
            // a listing still running for it must not land.
            projectFilesRoot = nil
            projectFiles = []
            projectFilesRequest = UUID()
            return
        }
        guard path != projectFilesRoot else { return }
        projectFilesRoot = path
        projectFiles = []
        let request = UUID()
        projectFilesRequest = request
        let root = URL(fileURLWithPath: path)
        let limit = Self.fileLimit
        Task.detached(priority: .userInitiated) {
            let files = FuzzySearch.listFiles(under: root, limit: limit)
            await MainActor.run {
                if projectFilesRequest == request { projectFiles = files }
            }
        }
    }

    // MARK: - Keyboard

    private func installKeyMonitor() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard store.paletteMode != nil, event.window?.identifier == Self.panelIdentifier else {
                return event
            }
            // While an input method composes text, these keys are its own:
            // Return commits the candidate, arrows pick one, Esc cancels it.
            if let editor = event.window?.firstResponder as? NSTextView, editor.hasMarkedText() {
                return event
            }
            let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
            switch event.keyCode {
            case 53 where modifiers.isEmpty: // Esc
                if mode.isDrillIn { switchMode(to: .commands) } else { onClose() }
                return nil
            case 48 where modifiers.isEmpty: // Tab never moves focus out of the field.
                let items = filtered
                if let id = selection(in: items), let item = items.first(where: { $0.id == id }) {
                    enter(item)
                }
                return nil
            case 51 where modifiers.isEmpty && !event.isARepeat && query.isEmpty && mode.isDrillIn:
                // ⌫ past the start of the field goes back. Rename is exempt: clearing a
                // name to retype it must not leave the page. A held ⌫ clears the field
                // and stops there.
                if case .renameTab = mode { return event }
                switchMode(to: .commands)
                return nil
            case 125 where modifiers.isEmpty: // ↓
                moveSelection(by: 1)
                return nil
            case 126 where modifiers.isEmpty: // ↑
                moveSelection(by: -1)
                return nil
            case 36 where modifiers.isEmpty || modifiers == .command,
                 76 where modifiers.isEmpty || modifiers == .command:
                // Return / keypad Enter; ⌘↩ chains (palette stays up).
                let items = filtered
                if let id = selection(in: items), let item = items.first(where: { $0.id == id }) {
                    run(item, keepOpen: modifiers == .command)
                }
                return nil
            default:
                return event
            }
        }
    }

    private func removeKeyMonitor() {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
    }

    /// The terminal surface fights for first responder; keep asking for a few
    /// ticks until the field actually has it (muxy's focus-retry gotcha).
    private func claimSearchFocus(attempt: Int) {
        guard attempt < 8 else { return }
        searchFocused = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05 * Double(attempt + 1)) {
            if !searchFocused { claimSearchFocus(attempt: attempt + 1) }
        }
    }
}

// MARK: - Model

/// The display groups, in rank order.
private enum PaletteSection: Int, Hashable {
    case sessions, recentProjects, files
    /// The Command Palette's groups, named after the menus they mirror.
    case panes, tabs, project, view, app
    case themes
    /// The drill-in pages' one group each, so their header never draws.
    case hosts, folders

    /// Where a command is filed. Unknown ids land in App, so a new command is
    /// always listed even before it is filed.
    static func forAction(_ id: String) -> PaletteSection {
        switch id {
        case "zoom-split", "ungroup": return .panes
        case "next-session", "previous-session", "close-session", "rename-tab",
             "new-terminal", "new-ssh", "new-terminal-on-host": return .tabs
        case "open-project", "go-to-folder", "new-pull-request": return .project
        case "toggle-sidebar", "toggle-files", "change-theme": return .view
        default:
            if id.hasPrefix("split-") || id.hasPrefix("focus-") { return .panes }
            if id.hasPrefix("new-session-") { return .tabs }
            if id.hasPrefix("font-") { return .view }
            return .app
        }
    }

    var searchRank: Int {
        switch self {
        case .panes, .tabs, .project, .view, .app: return PaletteSection.panes.rawValue
        default: return rawValue
        }
    }

    var title: String? {
        switch self {
        case .sessions: return localized("Tabs")
        case .recentProjects: return localized("Recent")
        case .files: return localized("Files")
        case .panes: return localized("Panes")
        case .tabs: return localized("Tabs")
        case .project: return localized("Project")
        case .view: return localized("View")
        case .app: return localized("App")
        // Themes are the only group in their mode, so the header never draws
        // (see `sectioned`).
        case .themes: return localized("Themes")
        case .hosts: return localized("Hosts")
        case .folders: return localized("Folders")
        }
    }
}

private struct PaletteItem: Identifiable {
    enum Kind {
        case session(Session)
        case recentProject(RecentProject)
        case file(ProjectFile)
        case action(PaletteAction)
        /// A terminal theme name (empty = "Terminal default").
        case theme(name: String)
        case host(Workspace)
        /// A `~/.ssh/config` alias.
        case remoteHost(alias: String)
        /// A folder on this Mac: the typed one itself, or one under it.
        case folder(path: String, isSubfolder: Bool)
        /// The tab Rename Tab names; the row's title is the name as typed.
        case rename(Session)
    }

    /// Whether Return opens another page of the palette instead of acting.
    var drillsIn: Bool {
        if case .action(let action) = kind { return action.switchesMode != nil }
        return false
    }

    var isSubfolder: Bool {
        if case .folder(_, true) = kind { return true }
        return false
    }

    let id: String
    let kind: Kind
    let section: PaletteSection
    let title: String
    let subtitle: String?
    var shortcut: String?
    /// What the fuzzy matcher sees — defaults to title + subtitle; files
    /// override it with the relative path so directory names match too.
    var searchKey: String

    init(id: String, kind: Kind, section: PaletteSection, title: String,
         subtitle: String?, shortcut: String? = nil, searchKey: String? = nil) {
        self.id = id
        self.kind = kind
        self.section = section
        self.title = title
        self.subtitle = subtitle
        self.shortcut = shortcut
        self.searchKey = searchKey ?? [title, subtitle ?? ""].joined(separator: " ")
    }
}

/// One runnable app action. A plain struct (not an enum) so the list can be
/// assembled dynamically — the "New … Session" verbs come from the enabled
/// agent roster, not a fixed case list. Store-backed actions call the store;
/// window-level ones (settings, inspector, updates) route through the
/// responder chain to `AppDelegate`, exactly as their menu items do.
private struct PaletteAction: Identifiable {
    let id: String
    let title: String
    /// Hugeicons glyph, or nil when `agent` supplies a brand icon instead.
    let icon: HugeIcon?
    /// An SF Symbol name, used in place of `icon` when a system glyph reads better
    /// than any Hugeicon (e.g. `paintpalette` for Change Theme, matching the
    /// Appearance settings). Takes precedence over `icon` when set.
    var symbol: String?
    var agent: AgentPreset?
    let shortcut: String?
    /// Set when the command switches the palette into another mode in place (e.g.
    /// Change Theme) rather than running and dismissing; `perform` is then unused.
    var switchesMode: PaletteMode?
    let perform: @MainActor (TermioStore) -> Void

    init(id: String, title: String, icon: HugeIcon?, symbol: String? = nil,
         agent: AgentPreset? = nil, shortcut: String?, switchesMode: PaletteMode? = nil,
         perform: @escaping @MainActor (TermioStore) -> Void) {
        self.id = id
        self.title = title
        self.icon = icon
        self.symbol = symbol
        self.agent = agent
        self.shortcut = shortcut
        self.switchesMode = switchesMode
        self.perform = perform
    }
}

// MARK: - Row

private struct PaletteRow: View {
    let item: PaletteItem
    let isHighlighted: Bool
    let isCurrent: Bool

    var body: some View {
        HStack(spacing: 10) {
            icon
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 1) {
                Text(item.title)
                    .font(.system(size: 13))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                if let subtitle = item.subtitle {
                    Text(subtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            Spacer(minLength: 0)
            trailing
        }
        .padding(.horizontal, 10)
        .frame(height: item.subtitle == nil ? 28 : 42)
        .contentShape(Rectangle())
        // The row the arrow keys and Return act on.
        .accessibilityAddTraits(isHighlighted ? .isSelected : [])
    }

    @ViewBuilder
    private var trailing: some View {
        if isCurrent {
            Image(systemName: "checkmark")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(isHighlighted ? .primary : .secondary)
        } else if let shortcut = item.shortcut {
            Keycaps(keys: Keycaps.split(shortcut), isHighlighted: isHighlighted)
        } else if item.drillsIn {
            // The submenu mark, in place of a shortcut: drill-in rows have none.
            Image(systemName: "chevron.right")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(isHighlighted ? .primary : .secondary)
        }
    }

    @ViewBuilder
    private var icon: some View {
        switch item.kind {
        case .session(let session):
            AgentIconView(agent: session.agent, size: 14)
        case .recentProject:
            hugeIcon(.clock)
        case .file:
            hugeIcon(.fileDoc)
        case .action(let action):
            if let agent = action.agent {
                AgentIconView(agent: agent, size: 14)
            } else if let symbol = action.symbol {
                symbolIcon(symbol)
            } else {
                hugeIcon(action.icon ?? .terminal)
            }
        case .theme(let name):
            // The theme's own colors are its icon — Warp-style, so the list reads
            // as swatches. The default row (no definition) shows the palette glyph.
            if let definition = ThemeLibrary.theme(named: name) {
                ThemeSwatch(definition: definition, compact: true)
            } else {
                symbolIcon("paintpalette")
            }
        case .host(let host):
            symbolIcon(host.device.symbolName)
        case .remoteHost:
            hugeIcon(.network)
        case .folder:
            hugeIcon(.folder)
        case .rename(let session):
            AgentIconView(agent: session.agent, size: 14)
        }
    }

    /// Through `SymbolGlyph`, which also draws the symbols macOS does not ship.
    private func symbolIcon(_ name: String) -> some View {
        SymbolGlyph(name: name, size: 13, color: isHighlighted ? Color.primary : Color.secondary)
    }

    private func hugeIcon(_ icon: HugeIcon) -> some View {
        HugeIconView(icon: icon, size: 13, color: isHighlighted ? .primary : .secondary)
    }
}

// MARK: - Chrome pieces

/// A shortcut drawn one cap per key, the way the menu bar and Rex show keys.
private struct Keycaps: View {
    let keys: [String]
    /// On the selected row the glyphs step up to the title's color, as the
    /// row's icon does.
    var isHighlighted = false

    /// "⌘⇧D" → ["⌘", "⇧", "D"]: each modifier glyph is its own cap, and the
    /// rest is the key.
    static func split(_ shortcut: String) -> [String] {
        let modifiers: Set<Character> = ["⌃", "⌥", "⇧", "⌘"]
        var caps: [String] = []
        var rest = Substring(shortcut)
        while let first = rest.first, modifiers.contains(first) {
            caps.append(String(first))
            rest = rest.dropFirst()
        }
        if !rest.isEmpty { caps.append(String(rest)) }
        return caps
    }

    var body: some View {
        HStack(spacing: 3) {
            ForEach(Array(keys.enumerated()), id: \.offset) { _, key in
                Text(key)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(isHighlighted ? .primary : .secondary)
                    .padding(.horizontal, 4)
                    .frame(minWidth: 18, minHeight: 18)
                    .overlay(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .strokeBorder(InkStyle.stroke, lineWidth: 1)
                    )
            }
        }
    }
}

/// One footer hint: what a key does, then the key. Not a button: the key is
/// the way to act, the hint only names it.
private struct FooterHint: View {
    let label: String
    let keys: [String]
    let isEnabled: Bool

    var body: some View {
        HStack(spacing: 6) {
            Text(label)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            Keycaps(keys: keys)
        }
        // Label, glyphs and borders dim together.
        .opacity(isEnabled ? 1 : 0.45)
    }
}

/// The page a drill-in filters, named beside the back chevron. Ink outline, no fill:
/// it labels the field and is not a control.
private struct ScopeChip: View {
    let title: String

    var body: some View {
        Text(title)
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(.primary)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 7)
            .frame(height: 22)
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(InkStyle.stroke, lineWidth: 1)
            )
            .padding(.leading, -4)
    }
}

private struct BackButton: View {
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "chevron.left")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(isHovered ? .primary : .secondary)
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(InkRowStyle(isHighlighted: false, isHovered: isHovered, cornerRadius: 6))
        .focusable(false)
        .onHover { isHovered = $0 }
        .padding(.horizontal, -3)
        .accessibilityLabel(localized("Back"))
    }
}

/// Ink, never hue: pressed, then the keyboard's row (selected), then the
/// pointer's row (hover). No animation, so each state paints on the next frame.
private struct InkRowStyle: ButtonStyle {
    let isHighlighted: Bool
    let isHovered: Bool
    let cornerRadius: CGFloat

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(configuration.isPressed ? InkStyle.pressed
                          : isHighlighted ? InkStyle.selected
                          : isHovered ? InkStyle.hover : InkStyle.clear)
            )
    }
}

/// Re-runs the theme preview when the resolved row changes, or when the
/// user starts or stops picking (arrowing or typing).
private struct PreviewKey: Equatable {
    let row: String?
    let isPicked: Bool
}

/// A one-pixel rule between the list and the header or footer.
private struct Hairline: View {
    let isVisible: Bool
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        Rectangle()
            .fill(isVisible ? InkStyle.stroke : InkStyle.clear)
            .frame(height: 1 / max(displayScale, 1))
    }
}

private struct ScrolledEdges: Equatable {
    var top: Bool
    var bottom: Bool

    static var initial: ScrolledEdges {
        if #available(macOS 15.0, *) { return ScrolledEdges(top: false, bottom: false) }
        return ScrolledEdges(top: true, bottom: true)
    }
}

private extension View {
    @ViewBuilder
    func trackingScrolledEdges(_ edges: Binding<ScrolledEdges>) -> some View {
        if #available(macOS 15.0, *) {
            onScrollGeometryChange(for: ScrolledEdges.self) { geometry in
                ScrolledEdges(
                    top: geometry.visibleRect.minY > 0.5,
                    bottom: geometry.visibleRect.maxY < geometry.contentSize.height - 0.5
                )
            } action: { _, new in
                edges.wrappedValue = new
            }
        } else {
            self
        }
    }
}
