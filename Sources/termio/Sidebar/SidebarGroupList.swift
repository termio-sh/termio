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

/// The strip under the sidebar's list, where the machines are managed — the way Rex keeps
/// its hosts at the foot of the column. The list above already shows every host's sessions;
/// this is where a host is reached, added, or configured.
private struct SidebarHostBar: View {
    @EnvironmentObject var store: TermioStore

    var body: some View {
        HStack {
            Spacer(minLength: 0)
            ChromeMenuButton(icon: .network, help: localized("Hosts"),
                             makeMenu: { sidebarMenu(hostManagementItems(store: store)) })
        }
        .padding(.horizontal, 8)
        .frame(height: WindowChrome.rowHeight)
    }
}

/// The host bar's menu: every machine with its own verbs, then the ways a new one joins.
@MainActor
func hostManagementItems(store: TermioStore) -> [SidebarMenuItem] {
    var items: [SidebarMenuItem] = [.section(localized("Hosts"))]
    for host in store.orderedWorkspaces {
        items.append(.submenu(host.device.displayName, hostMenuItems(store: store, workspace: host.id)))
    }
    // A machine whose section emptied out and went still belongs here: it is
    // known, so Connect to… no longer lists it.
    let sectioned = Set(store.workspaces.compactMap(\.deviceAlias))
    for device in DeviceRoster.known(in: store) {
        guard let alias = device.alias, !sectioned.contains(alias) else { continue }
        items.append(.submenu(device.name, [
            .action(localized("New Terminal")) { store.addRemoteTerminal(host: alias) },
        ]))
    }
    items.append(.separator)
    let unused = DeviceRoster.unusedAliases(known: DeviceRoster.known(in: store))
    if !unused.isEmpty {
        items.append(.submenu(localized("Connect to…"), unused.map { alias in
            .action(alias) { store.addRemoteTerminal(host: alias) }
        }))
    }
    items.append(.action(localized("Add Host…")) {
        (NSApp.delegate as? AppDelegate)?.addSSHHost(nil)
    })
    items.append(.action(localized("Remote Hosts…")) {
        (NSApp.delegate as? AppDelegate)?.openSettings(initialTab: .remoteHosts)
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
            ForEach(store.sessionGroups, id: \.self) { group in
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
