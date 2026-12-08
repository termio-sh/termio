import AppKit
import SwiftUI
import TermioShared

/// The sidebar's column: sessions under their groups in the vertical layout, the groups alone in
/// the horizontal one — where the selected group's sessions are tabs above the cards
/// (`SessionTabStrip`). Each list is on screen once either way.
struct SidebarColumn: View {
    @EnvironmentObject var settings: AppSettings

    var body: some View {
        VStack(spacing: 0) {
            Group {
                switch settings.tabLayout {
                case .vertical: SidebarView()
                case .horizontal: SidebarGroupList()
                }
            }
            SidebarHostBar()
        }
        .glassTileTheme(settings)
    }
}

/// The strip under the sidebar's list, as in Rex: filter the rows, open a new section, and
/// open a terminal on another machine. Filtering swaps the trailing buttons for the field. The
/// symbols are Rex's: its footer's filter (filled while on), and its globe with a ＋ for hosts.
private struct SidebarHostBar: View {
    @EnvironmentObject var store: TermioStore
    @EnvironmentObject var window: WindowContext
    @State private var isFiltering = false
    @FocusState private var fieldFocused: Bool

    var body: some View {
        HStack(spacing: 2) {
            ChromeIconButton(icon: .filter, help: localized("Filter"), isOn: isFiltering, prominence: .glass,
                             symbol: isFiltering ? "line.3.horizontal.decrease.circle.fill"
                                                 : "line.3.horizontal.decrease.circle",
                             symbolSize: ChromeGlyph.sidebarSymbolSize) {
                if isFiltering { endFiltering() } else { isFiltering = true }
            }
            if isFiltering {
                filterField
            } else {
                Spacer(minLength: 0)
                // A section is a project: a folder opened on the current host. Rex adds to a
                // stack with this symbol.
                ChromeIconButton(icon: .plusSquare, help: localized("Open Project…"), prominence: .glass,
                                 symbol: "rectangle.stack.badge.plus", symbolSize: ChromeGlyph.sidebarSymbolSize) {
                    (NSApp.delegate as? AppDelegate)?.openProject(nil)
                }
                ChromeMenuButton(icon: .network, help: localized("New Terminal on Host"),
                                 symbol: SymbolGlyph.globeBadgePlus,
                                 symbolSize: ChromeGlyph.sidebarSymbolSize,
                                 makeMenu: { sidebarMenu(newRemoteTerminalItems(store: store)) })
            }
        }
        // The filter sits on the rows' icon column, the globe under the titlebar's `+`.
        .padding(.leading, 13)
        .padding(.trailing, 8)
        .frame(height: WindowChrome.rowHeight + 4)
    }

    private var filterField: some View {
        HStack(spacing: 6) {
            TextField(localized("Filter"), text: $window.sidebarFilter)
                .textFieldStyle(.plain)
                .focused($fieldFocused)
                .onExitCommand(perform: endFiltering)
            ChromeIconButton(icon: .close, help: localized("Clear Filter"), action: endFiltering)
        }
        .padding(.leading, 8)
        .frame(height: 26)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous)
            .fill(Color.primary.opacity(0.07)))
        .onAppear { fieldFocused = true }
    }

    private func endFiltering() {
        window.sidebarFilter = ""
        isFiltering = false
    }
}

/// The machine the sidebar shows, in the titlebar row beside the sidebar toggle: machine, then
/// its projects, then their tabs. Its menu switches to another machine, carries the shown machine's own verbs, and
/// marks a machine with a tab that needs you — so switching away never hides a blocked agent.
struct SidebarHostSwitcher: View {
    @EnvironmentObject var store: TermioStore
    @EnvironmentObject var window: WindowContext
    @EnvironmentObject var settings: AppSettings
    @Environment(\.colorScheme) private var colorScheme
    @State private var anchor = MenuAnchor()
    @State private var isHovering = false

    var body: some View {
        let current = store.shownHost(selection: window.selectedSessionID, emptyHost: window.emptyHostID)
        let chrome = settings.chromeTheme(for: colorScheme)
        let ink = chrome.map { AnyShapeStyle($0.foreground) } ?? AnyShapeStyle(.primary)
        let needsYouElsewhere = store.workspaces.contains { $0.id != current.id && store.hostNeedsYou($0.id) }
        Button(action: showMenu) {
            // The icon goes first when the titlebar row is narrow, so the name keeps room.
            ViewThatFits(in: .horizontal) {
                label(current, showsIcon: true, needsYouElsewhere: needsYouElsewhere, ink: ink)
                label(current, showsIcon: false, needsYouElsewhere: needsYouElsewhere, ink: ink)
            }
            .padding(.horizontal, 8)
            .frame(height: 28)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(Color.primary.opacity(isHovering ? 0.07 : 0)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .background(MenuAnchorView(anchor: anchor))
    }

    private func label(_ host: Workspace, showsIcon: Bool, needsYouElsewhere: Bool,
                       ink: AnyShapeStyle) -> some View {
        HStack(spacing: 6) {
            if showsIcon {
                Image(systemName: Self.symbol(for: host))
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .frame(width: 16)
            }
            Text(host.device.displayName)
                .font(settings.interfaceFont.weight(.medium))
                .foregroundStyle(ink)
                .lineLimit(1)
                .truncationMode(.tail)
            Image(systemName: "chevron.up.chevron.down")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(.secondary)
            if needsYouElsewhere {
                StatusDot(status: .needsAttention, isBadge: false)
                    .frame(width: 12, height: 12)
                    .help(localized("A tab on another machine needs you"))
            }
        }
    }

    private func showMenu() {
        guard let view = anchor.view else { return }
        // A ⌘-click does not make its window key, and the menu acts on the active window's
        // selection. Make this window active first, as a row's right-click menu does.
        if let host = view.window, !host.isKeyWindow {
            host.makeKeyAndOrderFront(nil)
            MainWindowController.all.first { $0.window === host }?.activate()
        }
        let current = store.shownHost(selection: window.selectedSessionID, emptyHost: window.emptyHostID)
        let menu = NSMenu()
        for host in store.orderedWorkspaces {
            let item = ClosureMenuItem(title: host.device.displayName) { [window] in store.switchHost(to: host.id, in: window) }
            item.image = NSImage(systemSymbolName: Self.symbol(for: host), accessibilityDescription: nil)
            item.state = host.id == current.id ? .on : .off
            if host.id != current.id && store.hostNeedsYou(host.id) {
                item.badge = NSMenuItemBadge(string: localized("Needs You"))
            }
            menu.addItem(item)
        }
        menu.addItem(.separator())
        let verbs = sidebarMenu(hostMenuItems(store: store, workspace: current.id))
        for item in verbs.items {
            verbs.removeItem(item)
            menu.addItem(item)
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: view.bounds.height + 4), in: view)
    }

    private static func symbol(for host: Workspace) -> String {
        host.device.isThisMac ? "laptopcomputer" : "server.rack"
    }
}

/// The globe ＋'s menu, as in Rex: another machine is a place a tab runs, not a thing to
/// manage here. Each host is one row that opens a terminal on it — the machines Termio has worked
/// on, then the rest of `~/.ssh/config` — and Add Host… writes a new one. A host's own verbs stay
/// on its section header, its settings in Settings ▸ Remote Hosts.
@MainActor
func newRemoteTerminalItems(store: TermioStore) -> [SidebarMenuItem] {
    let known = DeviceRoster.known(in: store)
    let aliases = known.compactMap(\.alias) + DeviceRoster.unusedAliases(known: known)
    var items: [SidebarMenuItem] = [.section(localized("New Terminal"))]
    if aliases.isEmpty {
        items.append(.disabled(localized("No hosts yet — add one, or write a Host block in ~/.ssh/config.")))
    }
    for alias in aliases {
        items.append(.action(alias) { store.addRemoteTerminal(host: alias) })
    }
    items.append(.separator)
    items.append(.action(localized("Add Host…")) {
        (NSApp.delegate as? AppDelegate)?.addSSHHost(nil)
    })
    return items
}

/// The horizontal layout's sidebar: one row per group — each host's loose sessions, each
/// project — the way Safari lists its tab groups. Clicking a group opens it on the session last left in it.
struct SidebarGroupList: View {
    @EnvironmentObject var store: TermioStore
    @EnvironmentObject var window: WindowContext
    @EnvironmentObject var settings: AppSettings
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let selected = window.selectedSessionID.flatMap(store.group(of:))
        let chrome = settings.chromeTheme(for: colorScheme)
        List {
            // The host switcher above picks the machine, as in the vertical layout.
            let host = store.shownHost(selection: window.selectedSessionID, emptyHost: window.emptyHostID).id
            ForEach(store.sessionGroups.filter { store.workspaceID(of: $0) == host },
                    id: \.self) { group in
                SidebarGroupRow(group: group, isSelected: group == selected, chrome: chrome)
            }
        }
        .listStyle(.sidebar)
        .scrollContentBackground(.hidden)
        .environment(\.defaultMinListRowHeight, 1)
    }
}

private struct SidebarGroupRow: View {
    @EnvironmentObject var store: TermioStore
    @EnvironmentObject var window: WindowContext
    @EnvironmentObject var settings: AppSettings
    let group: TabGroup
    let isSelected: Bool
    let chrome: ChromeTheme?
    @State private var isHovering = false
    /// True while this row's right-click menu is open, so the row lifts as the menu's target.
    @State private var isMenuOpen = false

    var body: some View {
        let members = store.sessions(in: group)
        let status = store.combinedStatus(of: members.map(\.id))
        HStack(spacing: 8) {
            HugeIconView(icon: icon, size: 15, color: .secondary)
                .frame(width: 16)
            Text(store.title(of: group))
                .font(settings.interfaceFont)
                .foregroundStyle(chrome.map { AnyShapeStyle($0.foreground) } ?? AnyShapeStyle(.primary))
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 4)
            // Working spins at the row's end, as on a session row; the icon stays put.
            if status == .working {
                WorkingIndicator(tint: .sidebarWorkingInk)
                    .frame(width: 12, height: 12)
            } else if status.showsTrailingMark {
                StatusDot(status: status, isBadge: false)
                    .frame(width: 12, height: 12)
            }
            if !members.isEmpty {
                Text("\(members.count)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 4)
        .contentShape(Rectangle())
        .onTapGesture { store.open(group) }
        .onHover { isHovering = $0 }
        // The same menu the vertical layout's section or project header carries.
        .background(SidebarRowContextMenu(items: { menuItems }) { isMenuOpen = $0 })
        .background(OutlineViewFixups())
        .listRowBackground(SidebarRowHighlight(isSelected: isSelected, isHovering: isHovering || isMenuOpen,
                                               chrome: chrome, isGlass: true))
        .help(store.title(of: group))
    }

    private var menuItems: [SidebarMenuItem] {
        switch group {
        case .project(let id):
            guard let project = store.projects.first(where: { $0.id == id }) else { return [] }
            return projectMenuItems(store: store, settings: settings, project: project)
        case .loose(let id): return hostMenuItems(store: store, workspace: id)
        }
    }

    private var icon: HugeIcon {
        switch group {
        case .project: .folder
        case .loose(let id):
            store.workspaces.first { $0.id == id }?.device.isThisMac == false ? .network : .laptop
        }
    }
}
