import SwiftUI
import AppKit
import TermioShared

extension AppSettings {
    /// The sidebar text font built from the interface preferences. An empty family
    /// falls back to the system UI font at the chosen size, so a font the user
    /// doesn't have installed is never forced.
    var interfaceFont: Font {
        interfaceFontFamily.isEmpty
            ? .system(size: interfaceFontSize)
            : .custom(interfaceFontFamily, size: interfaceFontSize)
    }

    /// A project's title over its rows, as Rex sets it: the interface family, a step
    /// smaller than the rows and heavier, in grey.
    var interfaceHeaderFont: Font {
        let size = (interfaceFontSize * 0.88).rounded()
        return interfaceFontFamily.isEmpty
            ? .system(size: size, weight: .semibold)
            : .custom(interfaceFontFamily, size: size).weight(.semibold)
    }
}

/// SwiftUI's `.sidebar` list style hands every row an inset the column can't set: the list's own
/// leading margin plus the 16pt strip `NSTableView.sourceList` reserves for a disclosure column a
/// flat list never uses. Left alone it lands the first glyph's ink at 24.5pt — five and a half
/// points right of the close button's leading edge, which AppKit puts at 19pt. Every row and
/// section label pulls back by this much so the column starts on the traffic lights' line: the
/// window's own left margin (`WindowChrome.trafficLightsLeading`). The hover chip stays outside that line rather than on it — a highlight whose edge
/// touches the glyph it lifts reads as a crop, so it keeps the 6pt gutter Finder's own selection
/// pill carries around its items. The value is measured, not derived: at 7.5 a screenshot put
/// the tab tiles' left edge 5pt right of the close button's, so the trim is 5pt larger.
///
/// Full screen has no traffic lights; the line there is the navigator toggle's glyph, which
/// starts 3pt further left (10pt inset + 6pt of its 32pt frame around a 20pt glyph).
private struct SidebarLeadingTrimKey: EnvironmentKey {
    static let defaultValue: CGFloat = 12.5
}

/// The room a row leaves on its trailing edge for the list's scroller. With a mouse attached macOS
/// shows the legacy scroller, which keeps its track on screen and draws over the rows' trailing
/// edge: the highlight's rounded end, the status mark and the close button sat under it. The
/// overlay scroller only shows while scrolling, so it needs no room.
private struct SidebarTrailingClearanceKey: EnvironmentKey {
    static let defaultValue: CGFloat = 0
}

private extension EnvironmentValues {
    var sidebarLeadingTrim: CGFloat {
        get { self[SidebarLeadingTrimKey.self] }
        set { self[SidebarLeadingTrimKey.self] = newValue }
    }

    var sidebarTrailingClearance: CGFloat {
        get { self[SidebarTrailingClearanceKey.self] }
        set { self[SidebarTrailingClearanceKey.self] = newValue }
    }
}

private func sidebarScrollerClearance() -> CGFloat {
    let style = NSScroller.preferredScrollerStyle
    return style == .legacy ? NSScroller.scrollerWidth(for: .regular, scrollerStyle: style) : 0
}

private extension CGFloat {
    static let sidebarLeadingTrimFullScreen: CGFloat = 15.5
}

/// How far a row's icon and a project's title sit in from the column's edge. With the
/// trim above, this puts the tab tiles on the close button's left edge (measured, 908dbbdf).
private let sidebarRowInset: CGFloat = 16


/// Left column: projects, each a section containing its sessions. Hovering a
/// project header reveals VSCode-style quick-add buttons (one per agent preset).
/// One pinned session lifted into the sidebar's top working set, paired with its parent
/// project for the origin breadcrumb. A loose session has no project, so it carries none.
/// One sidebar row: a session alone, or a split group drawn as one row.
private struct SidebarGroupRow: Identifiable {
    let id: Session.ID
    /// The session the row names and acts on: the group's member in focus, or its first.
    let shown: Session
    /// Every member, in sidebar order, when the row is a group; empty for a session alone.
    let members: [Session]
}

private struct PinnedSessionEntry: Identifiable {
    let project: Project?
    let session: Session
    var id: Session.ID { session.id }
}

/// A muted top-level *section* header — the tier above project folders. Used for Pinned
/// and for each host: an uppercase, tracked, grey label. Collapsible (tap the row), with
/// an optional right-click menu (a host's New/Close actions).
/// Deliberately distinct from `ProjectHeader` so a section never reads as a folder.
private struct SidebarSectionHeader: View {
    @Environment(\.sidebarLeadingTrim) private var sidebarLeadingTrim
    @EnvironmentObject var settings: AppSettings
    let title: String
    let chrome: ChromeTheme?
    var isCollapsed: Bool = false
    /// The first section has no group above it to separate from, so it drops the
    /// separator padding and pins its label to the very top of the scroll content —
    /// otherwise the column reads as starting late, below where the scroller begins.
    var isFirstSection: Bool = false
    var toggleCollapsed: () -> Void = {}
    var menuItems: [SidebarMenuItem] = []
    @State private var isMenuOpen = false

    var body: some View {
        HStack(spacing: 5) {
            // No leading glyph: the rows below already carry a column of icons, so a
            // section icon on top of that just reads as clutter. The label alone — same
            // interface font as the rows (size + family), set apart only by uppercase +
            // tracking + a heavier semibold weight — is the section marker.
            Text(title)
                .font(settings.interfaceFont)
                .fontWeight(.semibold)
                .tracking(0.6)
                .textCase(.uppercase)
                .foregroundStyle(.secondary)
            // Disclosure arrow right after the label, pointing right when the section is
            // folded and turned down when it's open. The same glyph, size and weight as a
            // project header's fold chevron, so the column carries one chevron.
            Image(systemName: "chevron.right")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(.secondary)
                .rotationEffect(.degrees(isCollapsed ? 0 : 90))
                .animation(.easeInOut(duration: 0.18), value: isCollapsed)
            Spacer(minLength: 4)
        }
        // Generous top padding is the separator between sections — whitespace, not a
        // rule — so each group reads as its own block without a hairline. It lives in
        // the row, not in the list's `contentMargins`: a scroll-content inset is
        // recomputed whenever the split view relayouts the sidebar, so toggling the
        // inspector dropped it for a frame and the rows jumped. Padding inside a row
        // cannot be recomputed.
        .padding(.top, isFirstSection ? 0 : 12)
        .padding(.bottom, 2)
        // Dropping the padding alone doesn't lift the first label: a `.sidebar` list
        // floors every row at 32pt, and a header's content is barely half that, so the
        // row keeps its height and just re-centers the label inside it. The two lines
        // below take that reclaimed space instead of leaving it above the text —
        // top-alignment pins the label to the row's top edge, and zeroed row insets
        // drop the 4pt SwiftUI reserves there. Horizontal insets come from the table's
        // own cell indent, not from here, so zeroing these keeps the left baseline the
        // rows share.
        .frame(maxHeight: isFirstSection ? .infinity : nil, alignment: .top)
        .listRowInsets(isFirstSection ? EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0) : nil)
        // No `listRowInsets` override — the header keeps the rows' default inset so both
        // share one left baseline, and the same trim as a top-level row (`leadingIndent`
        // 0) puts the label's left edge on the folder/terminal glyph's. A 15pt glyph in
        // its 16pt slot leaves no inset to compensate for, so any extra leading here
        // pushes the section labels off the column the rows below them establish.
        .padding(.leading, -sidebarLeadingTrim)
        .contentShape(Rectangle())
        .onTapGesture { toggleCollapsed() }
        .background {
            // Only sections that offer actions (a host) get a right-click menu; the
            // Pinned label has none, so it stays a passive divider.
            if !menuItems.isEmpty {
                SidebarRowContextMenu(items: { menuItems }) { isMenuOpen = $0 }
            }
        }
        .background(OutlineViewFixups())
        .listRowBackground(
            SidebarRowHighlight(isSelected: false, isHovering: isMenuOpen, chrome: chrome)
                .animation(.easeInOut(duration: 0.12), value: isMenuOpen)
        )
    }
}

struct SidebarView: View {
    @EnvironmentObject var store: TermioStore
    @EnvironmentObject private var window: WindowContext
    @EnvironmentObject var settings: AppSettings
    /// A row drag's state, on its own object so that a drag redraws the sidebar and only
    /// the sidebar (`TermioStore.sidebarDrag`).
    @EnvironmentObject private var sidebarDrag: SidebarDragState
    // The terminal theme is split light/dark and libghostty tracks the system
    // appearance; the chrome borrows whichever side is currently showing.
    @Environment(\.colorScheme) private var colorScheme
    // Which projects are folded shut. Held here, not in ProjectHeader, because the
    // header and the session rows are siblings — only the parent can both toggle the
    // fold and omit the collapsed project's rows.
    @State private var collapsedProjects: Set<Project.ID> = []
    @State private var pinnedCollapsed = false
    /// Where this sidebar's project headers are, for a dragged section to find its gap.
    @State private var projectGeometry = ProjectDropGeometry()
    /// Follows System Settings ▸ Show scroll bars, and a mouse plugged in or out.
    @State private var scrollerClearance = sidebarScrollerClearance()

    // Chrome colors borrowed from the selected terminal theme; `nil` keeps the
    // default system look untouched.
    private var chrome: ChromeTheme? { settings.chromeTheme(for: colorScheme) }

    var body: some View {
        // Selection is driven by a *simultaneous* tap on each session row (see
        // `SessionRow`), never by List's `selection:` binding: with `.onDrag` mounted
        // on the rows, NSTableView's native click-to-select doesn't commit until
        // seconds later (the drag machinery swallows the mouseDown) — that shipped as
        // v0.19.0's dead sidebar clicks. The store stays the single source of
        // selection truth and `SidebarRowHighlight` its only visual cue.
        // A flat list rather than `Section`s: the sidebar's section spacing leaves
        // a big empty band between a collapsed project's header and the next, and
        // macOS has no `listSectionSpacing`. So the grouping is hand-rolled — our
        // own quiet section labels — keeping folded rows tight.
        //
        // Row order: the shown host's "Pinned" working set first, then its loose
        // sessions, then its projects. A project's membership in the pinned group is
        // itself the pin cue, so pinned rows carry no per-row badge. A row marks its
        // device only when it runs on a machine other than the shown host.
        // One machine at a time: the host switcher above the list picks which
        // (`SidebarHostSwitcher`), and the selection moves it too.
        let host = store.shownHost(selection: window.selectedSessionID, emptyHost: window.emptyHostID)
        let hosts = [host]
        let pinnedProjects = hosts.flatMap { store.sidebarProjects(inWorkspace: $0.id) }.filter(\.pinned)
        // Pinned sessions, minus any already shown inside a pinned project, so the
        // working set never shows the same session twice.
        let pinnedSessions: [PinnedSessionEntry] = hosts.flatMap { host -> [PinnedSessionEntry] in
            let filed = store.projects(inWorkspace: host.id).filter { !$0.pinned }.flatMap { project in
                project.sessions.filter(\.pinned).map { PinnedSessionEntry(project: project, session: $0) }
            }
            let loose = host.looseSessions.filter(\.pinned).map { PinnedSessionEntry(project: nil, session: $0) }
            return filed + loose
        }
        let shownPinnedProjects = pinnedProjects.filter { !sessionsShown(in: $0).isEmpty || projectMatches($0) }
        let shownPinnedSessions = pinnedSessions.filter { matches($0.session) }
        let hasPinned = !shownPinnedProjects.isEmpty || !shownPinnedSessions.isEmpty
        return List {
            // Nudge when agents are running but the status hooks are off — without them
            // the sidebar spinner stays dark. One tap enables (and reinstalls) them.
            if !settings.agentHooksEnabled && store.isRunningAnyAgent {
                AgentHooksOffBanner { settings.agentHooksEnabled = true }
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
            }
            if hasPinned {
                SidebarSectionHeader(
                    title: localized("Pinned"),
                    chrome: chrome,
                    isCollapsed: pinnedCollapsed,
                    isFirstSection: true,
                    toggleCollapsed: {
                        withAnimation(.easeInOut(duration: 0.18)) { pinnedCollapsed.toggle() }
                    }
                )
                if !pinnedCollapsed || isFiltering {
                    // Pinned holds only the shown host's pins, so its rows mark a device the
                    // way that host's own rows do.
                    ForEach(shownPinnedProjects) { projectBlock($0, in: host) }
                    ForEach(shownPinnedSessions) { entry in
                        SessionRow(session: entry.session, chrome: chrome, leadingIndent: 16,
                                   breadcrumb: entry.project?.name,
                                   marksDevice: marksDevice(entry.session, in: host))
                    }
                }
            }
            let startsList = !hasPinned && !(!settings.agentHooksEnabled && store.isRunningAnyAgent)
            ForEach(hosts) { hostSection($0, startsList: startsList) }
            // A session the device reports that no row accounts for gets a row
            // of its own automatically (`reconcileExternalSessions`) — there is
            // no second list to learn. The "Also Running" section that used to
            // sit here is gone with #528.

            // The breathing room under the last row, as a row rather than the list's
            // `contentMargins`. SwiftUI re-applies scroll-content margins to the
            // NSScrollView on every list update, and each `setContentInsets` re-tiles
            // the scroll view, which clamps the clip view back into range: at either
            // end the rubber band was yanked back thirty times a second, and the
            // column shook with the rows drawn at two offsets.
            Color.clear
                .frame(height: 12)
                .listRowSeparator(.hidden)
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets())
                .accessibilityHidden(true)
        }
        // The `.sidebar` source list's rows and insets, over the material the column paints
        // (`SidebarMaterialController`), so the list draws no background of its own.
        .listStyle(.sidebar)
        .scrollContentBackground(.hidden)
        .environment(\.defaultMinListRowHeight, 1)
        .overlay { SidebarDragOverlay() }
        // Under the rows' own drop targets: a session dragged over blank space, a header or
        // the gap between projects still lands in the gap the rows opened, instead of being
        // refused and sliding back.
        .onDrop(of: [.text], delegate: SidebarListDropDelegate(store: store, projects: projectGeometry))
        .onGeometryChange(for: CGRect.self) { proxy in
            proxy.frame(in: .global)
        } action: { frame in
            projectGeometry.list = frame
        }
        .environment(\.sidebarLeadingTrim,
                     window.isFullScreen ? .sidebarLeadingTrimFullScreen : SidebarLeadingTrimKey.defaultValue)
        .environment(\.sidebarTrailingClearance, scrollerClearance)
        .onReceive(NotificationCenter.default.publisher(
            for: NSScroller.preferredScrollerStyleDidChangeNotification)) { _ in
            scrollerClearance = sidebarScrollerClearance()
        }
        .navigationSplitViewColumnWidth(min: 220, ideal: 260, max: 360)
    }

    /// One host's rows: its loose sessions, then its projects that are not pinned.
    /// A pinned project is drawn once, in Pinned. The host's name and menu live in
    /// the switcher above the list, not in a header here.
    @ViewBuilder
    private func hostSection(_ host: Workspace, startsList: Bool) -> some View {
        let loose = store.sidebarOrder(host.looseSessions).filter(matches)
        ForEach(groupedRows(loose)) { row in
            SessionRow(session: row.shown, chrome: chrome, leadingIndent: sidebarRowInset,
                       marksDevice: marksDevice(row.shown, in: host), groupMembers: row.members)
        }
        let projects = store.sidebarProjects(inWorkspace: host.id).filter {
            !$0.pinned && (!sessionsShown(in: $0).isEmpty || projectMatches($0))
        }
        ForEach(projects) { project in
            projectBlock(project, in: host,
                         isFirstRow: startsList && loose.isEmpty && project.id == projects.first?.id)
        }
    }

    /// One project's rows: its header, then (unless folded) its
    /// sessions. Factored out of `body`
    /// so the pinned and unpinned groups render identical project blocks.
    @ViewBuilder
    private func projectBlock(_ project: Project, in section: Workspace?, isFirstRow: Bool = false) -> some View {
        // The section in your hand, dimmed in the gap it would land in.
        let lifted = sidebarDrag.movingProject == project.id
        ProjectHeader(
            project: project,
            isCollapsed: collapsedProjects.contains(project.id),
            toggleCollapsed: { toggleCollapsed(project.id) },
            chrome: chrome,
            // On the rows' icon column, so the title and the rows under it share one
            // left edge.
            leadingIndent: sidebarRowInset,
            marksDevice: section?.device.isThisMac ?? true,
            isFirstRow: isFirstRow
        )
        .modifier(ProjectHeaderDrag(project: project, geometry: projectGeometry))
        .opacity(lifted ? 0.4 : 1)
        if !collapsedProjects.contains(project.id) || isFiltering {
            // Every session the project owns, whichever machine it runs on. A session
            // opened from this row with "New Terminal ▸ <device>" belongs to the row
            // that opened it; the device mark on the row is what says it is elsewhere.
            let sessions = store.sidebarOrder(sessionsShown(in: project))
            ForEach(groupedRows(sessions)) { row in
                SessionRow(session: row.shown, chrome: chrome, leadingIndent: sidebarRowInset,
                           marksDevice: marksDevice(row.shown, in: section), groupMembers: row.members)
                    .opacity(lifted ? 0.4 : 1)
            }
        }
    }

    private var filterQuery: String {
        window.sidebarFilter.trimmingCharacters(in: .whitespaces)
    }

    /// While a filter is typed, folded sections and projects open so a match is never hidden.
    private var isFiltering: Bool { !filterQuery.isEmpty }

    private func matches(_ session: Session) -> Bool {
        filterQuery.isEmpty || store.displayTitle(for: session).localizedCaseInsensitiveContains(filterQuery)
    }

    private func projectMatches(_ project: Project) -> Bool {
        filterQuery.isEmpty || project.name.localizedCaseInsensitiveContains(filterQuery)
    }

    /// A project whose name matches shows all its rows; otherwise only the rows that match.
    private func sessionsShown(in project: Project) -> [Session] {
        projectMatches(project) ? project.sessions : project.sessions.filter(matches)
    }

    /// The rows a list of sessions draws, as Rex draws them: a split group is one row,
    /// keyed by its first member and showing the member in focus, with every member
    /// listed when the pointer rests on it. A session outside any group is a row alone.
    private func groupedRows(_ sessions: [Session]) -> [SidebarGroupRow] {
        let here = Set(sessions.map(\.id))
        var seen: Set<Session.ID> = []
        var rows: [SidebarGroupRow] = []
        for session in sessions where !seen.contains(session.id) {
            guard let group = store.splitGroups.first(where: { $0.contains(session.id) }) else {
                rows.append(SidebarGroupRow(id: session.id, shown: session, members: []))
                continue
            }
            let members = sessions.filter { group.contains($0.id) }
            seen.formUnion(members.map(\.id))
            guard members.count > 1 else {
                rows.append(SidebarGroupRow(id: session.id, shown: session, members: []))
                continue
            }
            let focused = window.selectedSessionID.flatMap { id in
                here.contains(id) && group.contains(id) ? members.first { $0.id == id } : nil
            }
            // Never a member whose process ended while another runs: that row would draw
            // as ended and hide the live ones behind it.
            let live = members.first { store.termiodEndReason(for: $0) == nil }
            // The row in your hand stays the one you picked up, whatever the preview
            // reorders under it.
            let dragged = store.draggingSessionID.flatMap { id in members.first { $0.id == id } }
            // Keyed by the group, not by whichever member a preview sorts first, so the
            // row keeps its view (and the drag its source) while rows move around it.
            let key = members.map(\.id).min { $0.uuidString < $1.uuidString } ?? session.id
            rows.append(SidebarGroupRow(id: key, shown: dragged ?? focused ?? live ?? session,
                                        members: members))
        }
        return rows
    }

    /// Whether a row carries its machine's mark. Pinned and This Mac's section mark
    /// every row that runs elsewhere; a remote host's section names its machine, so
    /// only a row that runs on yet another machine is marked there.
    private func marksDevice(_ session: Session, in section: Workspace?) -> Bool {
        guard let section, let alias = section.deviceAlias else { return true }
        return (session.termiodRemoteHost ?? session.sshHost) != alias
    }

    private func toggleCollapsed(_ id: Project.ID) {
        withAnimation(.easeInOut(duration: 0.18)) {
            if collapsedProjects.contains(id) {
                collapsedProjects.remove(id)
            } else {
                collapsedProjects.insert(id)
            }
        }
    }
}

/// A session row's segment of the split-group bracket: the corner opening the
/// group, a tee continuing it, or the corner closing it.
enum SplitLinkMark {
    case top, middle, bottom
}

/// The bracket segment itself, drawn as a hairline path down the row's leading
/// gutter — a vertical spine toward the neighbouring group members plus a short
/// tick pointing at this row's icon. Drawn (not the ┌ text glyph VS Code uses)
/// so consecutive rows meet the row boundary exactly and the spine reads as one
/// continuous bracket.
private struct SplitLinkGlyph: View {
    let mark: SplitLinkMark
    let chrome: ChromeTheme?
    /// Brightened while a member of this group is being dragged.
    var isMarked: Bool = false

    private static let cornerRadius: CGFloat = 3.5

    var body: some View {
        GeometryReader { geo in
            Path { path in
                let x = geo.size.width * 0.5
                let midY = geo.size.height / 2
                let top = CGPoint(x: x, y: 0)
                let mid = CGPoint(x: x, y: midY)
                let bottom = CGPoint(x: x, y: geo.size.height)
                let tick = CGPoint(x: x + 5, y: midY)
                // The bracket's ends turn into their ticks on a small radius, the way the
                // corners of a macOS outline's disclosure lines and grouped-row insets
                // round, rather than meeting at a right angle.
                switch mark {
                case .top:
                    path.move(to: tick)
                    path.addArc(tangent1End: mid, tangent2End: bottom, radius: Self.cornerRadius)
                    path.addLine(to: bottom)
                case .middle:
                    path.move(to: top); path.addLine(to: bottom)
                    path.move(to: mid); path.addLine(to: tick)
                case .bottom:
                    path.move(to: top)
                    path.addArc(tangent1End: mid, tangent2End: tick, radius: Self.cornerRadius)
                    path.addLine(to: tick)
                }
            }
            .stroke(lineWidth: 1)
            .foregroundStyle(chrome.map { AnyShapeStyle($0.foreground.opacity(isMarked ? 0.9 : 0.35)) }
                ?? AnyShapeStyle(isMarked ? AnyShapeStyle(.primary) : AnyShapeStyle(.tertiary)))
            .animation(.easeInOut(duration: 0.12), value: isMarked)
        }
    }
}


/// A project's folder-container header: its collapse gesture, quick-add cluster,
/// hover treatment, and context menu.
private struct ProjectHeader: View {
    @Environment(\.sidebarLeadingTrim) private var sidebarLeadingTrim
    @Environment(\.sidebarTrailingClearance) private var sidebarTrailingClearance
    @EnvironmentObject var store: TermioStore
    @EnvironmentObject var settings: AppSettings
    let project: Project
    let isCollapsed: Bool
    let toggleCollapsed: () -> Void
    let chrome: ChromeTheme?
    var leadingIndent: CGFloat = 0
    /// Whether the header carries its machine's mark. Off in a remote host's own
    /// section, whose header already names the machine.
    var marksDevice: Bool = true
    /// The list's top row sits right under the control row, as the first section label
    /// does: the padding that sets a project apart from the one above has nothing to part.
    var isFirstRow: Bool = false
    @State private var isHovering = false
    /// True while this header's right-click menu is open, so the row paints a light
    /// lift marking it as the menu's target.
    @State private var isMenuOpen = false

    /// The machine this project's checkout lives on, when that is not this Mac.
    /// It is the machine of the workspace the project is filed under — a checkout
    /// records none of its own.
    private var remoteDevice: KnownDevice? {
        guard marksDevice, let workspace = store.workspace(owning: project) else { return nil }
        return workspace.knownDevice
    }

    /// Adding a session to a project on another machine means adding it *there* —
    /// `TermioStore.addSession` routes to the remote path itself, so this row's
    /// verbs read the same wherever the checkout lives.
    private func addSession(_ preset: AgentPreset) {
        store.addSession(to: project.id, agent: preset)
    }

    /// What the hover cluster and the agents submenu offer — the same presets
    /// wherever the project lives, since the far daemon launches agents too.
    private var headerPresets: [AgentPreset] {
        headerSessionPresets(settings)
    }

    /// Width of the trailing ＋ and chevron (two 22pt slots, 2pt apart), so the hovered
    /// label fades out exactly under them.
    private static let trailingControlsWidth: CGFloat = 22 * 2 + 2

    /// The ＋ menu: one row per kind the header can start, the shell first.
    private var addMenuItems: [SidebarMenuItem] {
        headerPresets.map { preset in .agent(preset) { addSession(preset) } }
    }

    private var menuItems: [SidebarMenuItem] {
        projectMenuItems(store: store, settings: settings, project: project)
    }

    var body: some View {
        HStack(spacing: 6) {
            // Same 16-wide icon slot and spacing as SessionRow, so the container mark
            // and child icons share a column. Terminals keeps its own terminal glyph.
            // Rex's project title: no folder glyph, a smaller semibold grey name on the
            // rows' left edge. The name shows verbatim, no uppercasing. The chevron says
            // the rows are folded, and shows under the pointer what a click will do.
            Text(project.name)
                .font(settings.interfaceHeaderFont)
                .foregroundStyle(chrome.map { AnyShapeStyle($0.foreground.opacity(0.55)) }
                    ?? AnyShapeStyle(.secondary))
                .lineLimit(1)
                .help(project.path)
            Spacer(minLength: 4)
            // A project's pinned state carries no per-row badge: sitting under the
            // "Pinned" group label is the cue.
            // The machine the checkout lives on, when that is not this Mac — the
            // same mark a session row carries, because it says the same thing
            // about the same machine. A local project carries nothing: being on
            // your own Mac is the absence of a mark.
            if let device = remoteDevice {
                DeviceMarkView(
                    mark: DeviceMark.mark(
                        for: device, current: store.currentDevice, state: store.deviceSessions),
                    name: device.name)
            }
        }
        // On hover the trailing icons would otherwise sit on top of a long project
        // name (the label takes the whole row at rest), so the name's tail reads as a
        // muddle behind the half-transparent glyphs. Fade the label out exactly under
        // the icon cluster instead — a short gradient dissolves the text into the
        // buttons, with no collision and no seam. The sidebar is a translucent Liquid
        // Glass material, so masking the label (not painting an opaque plate) is the
        // only scrim that matches the background. Mask sits on the HStack only; the
        // icon overlay below is added afterwards, so the icons stay fully opaque. The
        // clear/gradient widths collapse to zero off-hover, so the row is untouched at
        // rest.
        .mask(
            HStack(spacing: 0) {
                Rectangle().fill(.black)
                LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing)
                    .frame(width: isHovering ? 18 : 0)
                Color.clear.frame(width: isHovering ? Self.trailingControlsWidth + 6 : 0)
            }
        )
        .padding(.top, isFirstRow ? 0 : 10)
        .padding(.bottom, 2)
        .padding(.leading, leadingIndent - sidebarLeadingTrim)
        .padding(.trailing, sidebarTrailingClearance)
        .contentShape(Rectangle())
        // Simultaneous, as the session rows' selection is: an exclusive tap swallows
        // the mouse-down and the header could never be dragged (`ProjectHeaderDrag`).
        // Above the overlay, so a click on its ＋ opens the menu without folding.
        .simultaneousGesture(TapGesture().onEnded { toggleCollapsed() })
        // As in Rex: one ＋ that opens a menu of what the project can start, then the
        // fold chevron. They sit in an overlay so they reserve no width while hidden.
        // A folded project keeps its chevron at rest, so the fold stays visible.
        .overlay(alignment: .trailing) {
            HStack(spacing: 2) {
                ProjectAddButton(chrome: chrome) { addMenuItems }
                    .opacity(isHovering ? 1 : 0)
                    .allowsHitTesting(isHovering)
                // Set in the label's weight and a step under its size, so the title and
                // its controls read as one line of type rather than hairlines beside a bold word.
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(chrome.map { AnyShapeStyle($0.foreground.opacity(0.55)) }
                        ?? AnyShapeStyle(.secondary))
                    .rotationEffect(.degrees(isCollapsed ? 0 : 90))
                    .frame(width: 22, height: 22)
                    .opacity(isCollapsed || isHovering ? 1 : 0)
                    // A click on the chevron reaches the header's tap, which folds.
                    .allowsHitTesting(false)
            }
            // The header's padding, so the controls stay centred on the title.
            .padding(.top, isFirstRow ? 0 : 10)
            .padding(.bottom, 2)
        }
        .onHover { isHovering = $0 }
        // Right-click mirrors the hover controls, so every action is reachable both
        // ways. Built as an `NSMenu` (see `SidebarRowContextMenu`) rather than
        // SwiftUI's `.contextMenu`, which paints an un-styleable blue accent ring
        // around the targeted row. While the menu is up the row lifts to the hover
        // level (a step below session selection) so the target reads clearly.
        .background(SidebarRowContextMenu(items: { menuItems }) { isMenuOpen = $0 })
        // Strip the source list's native blue accent (the ring/fill AppKit paints on a
        // right-clicked or selected row) at the NSOutlineView layer, so our own
        // highlights are the only selection cue — same treatment the file tree uses.
        .background(OutlineViewFixups())
        .listRowBackground(
            SidebarRowHighlight(isSelected: false, isHovering: isMenuOpen, chrome: chrome)
                .padding(.trailing, sidebarTrailingClearance)
                .animation(.easeInOut(duration: 0.12), value: isMenuOpen)
        )
        // Hover snaps (see the session row): the quick-add cluster and the label
        // mask appear and go on the frame the pointer arrives and leaves.
        .animation(nil, value: isHovering)
        .animation(.easeInOut(duration: 0.18), value: isCollapsed)
    }
}

@MainActor
func enabledAgentPresets(_ settings: AppSettings) -> [AgentPreset] {
    settings.orderedAgents(AgentPreset.allCases.filter(settings.isAgentEnabled))
}

/// A project-like header always offers a shell, followed by each coding agent the
/// user has left enabled. Terminal is infrastructure rather than a disable-able
/// agent choice here.
@MainActor
func headerSessionPresets(_ settings: AppSettings) -> [AgentPreset] {
    [.terminal] + enabledAgentPresets(settings).filter { $0 != .terminal }
}

/// A host section's menu: a new session or project on that machine, then closing
/// the sessions that answer to no project there.
@MainActor
func hostMenuItems(store: TermioStore, workspace id: Workspace.ID) -> [SidebarMenuItem] {
    guard let workspace = store.workspaces.first(where: { $0.id == id }) else { return [] }
    var items: [SidebarMenuItem] = []
    if let alias = workspace.deviceAlias {
        items.append(.action(localized("New Terminal")) { store.addRemoteTerminal(host: alias) })
    } else {
        items.append(.action(localized("New Terminal")) { store.addScratchSession(agent: .terminal) })
    }
    items.append(.action(localized("Open Project…")) { store.presentOpenProjectPanel(on: workspace) })
    if !workspace.looseSessions.isEmpty {
        items.append(.separator)
        items.append(.action(localized("Close Loose Tabs")) {
            store.closeLooseSessions(inWorkspace: id)
        })
    }
    return items
}

/// The right-click menu of a project: New Terminal, a
/// "New Agent Session ▸" submenu with one row per enabled agent (the same row shape
/// as File ▸ New Chat), then the project's own actions. Mirrors the header's hover
/// controls so both routes stay in sync. A host's loose sessions are not a folder
/// project — agents don't belong in `$HOME` (they get a real project or the scoped
/// scratch directory), and Finder actions are about a project's directory — so a
/// host section's menu is `hostMenuItems`.
@MainActor
func projectMenuItems(store: TermioStore, settings: AppSettings, project: Project) -> [SidebarMenuItem] {
    // `TermioStore.addSession` routes a project on another machine to the remote
    // path itself, so the verbs read the same wherever the checkout lives.
    let addSession: (AgentPreset) -> Void = { preset in
        store.addSession(to: project.id, agent: preset)
    }
    // A project on another machine has one place its sessions can run, so the
    // verb names it outright instead of offering a device submenu whose rows
    // would all be wrong but one. Every verb that reads this Mac's disk is absent
    // rather than disabled — Clone to (the folder to clone from
    // isn't here), Reveal in Finder — because there is nothing on this Mac for
    // them to act on. Filing and removal are bookkeeping about the row, so they stay.
    if store.isOnAnotherDevice(project) {
        var items: [SidebarMenuItem] = [
            .action(localized("New Terminal")) { addSession(.terminal) },
            .submenu(localized("New Agent Tab"), enabledAgentPresets(settings)
                .filter { $0 != .terminal }
                .map { preset in .agent(preset) { addSession(preset) } }),
            .separator,
            .action(project.pinned ? localized("Unpin") : localized("Pin to Top")) {
                store.togglePinned(project.id)
            },
        ]
        items.append(.action(localized("Copy Path")) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(project.path, forType: .string)
        })
        items.append(.separator)
        items.append(.action(localized("Remove Project")) { store.removeProject(project.id) })
        return items
    }
    var items: [SidebarMenuItem] = [
        newTerminalMenuItem(store: store, project: project) { addSession(.terminal) },
        .submenu(localized("New Agent Tab"), enabledAgentPresets(settings)
            .filter { $0 != .terminal }
            .map { preset in .agent(preset) { addSession(preset) } }),
    ]
    // Only for git repositories ("—" marks a non-repo folder).
    if project.branch != "—" {
        if let cloneTo = cloneToDeviceMenuItem(
            store: store, folder: project.path, project: project.id) {
            items.append(cloneTo)
        }
    }
    items.append(.separator)
    items.append(.action(project.pinned ? localized("Unpin") : localized("Pin to Top")) {
        store.togglePinned(project.id)
    })
    items.append(.action(localized("Reveal in Finder")) {
        NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: project.path)
    })
    items.append(.separator)
    items.append(.action(localized("Remove Project")) { store.removeProject(project.id) })
    return items
}

/// A session's right-click menu, on its sidebar row or on its tab.
@MainActor
func sessionMenuItems(store: TermioStore, session: Session) -> [SidebarMenuItem] {
    var items: [SidebarMenuItem] = [
        .action(localized("Open in New Window")) {
            (NSApp.delegate as? AppDelegate)?.openWindow(selecting: session.id)
        },
        .separator,
        .action(localized("Rename…")) { store.renameSession(session.id) },
        .action(localized("Copy Tab Link")) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(store.sessionLink(for: session), forType: .string)
        },
    ]
    let targets = store.groupableTargets(for: session.id)
    if store.isInSplitGroup(session.id) || !targets.isEmpty { items.append(.separator) }
    if store.isInSplitGroup(session.id) {
        items.append(.action(localized("Ungroup")) { store.detachFromSplit(session.id) })
    }
    if !targets.isEmpty {
        items.append(.submenu(localized("Group with"), targets.map { target in
            .action(store.displayTitle(for: target)) {
                store.groupSession(session.id, with: target.id)
            }
        }))
    }
    items.append(.separator)
    items.append(contentsOf: toolMenuItems(store: store, session: session))
    items.append(contentsOf: [
        .separator,
        .action(session.pinned ? localized("Unpin") : localized("Pin")) { store.toggleSessionPinned(session.id) },
        .separator,
        .action(localized("Close Tab")) { store.requestCloseSession(session.id) },
    ])
    return items
}

/// Builds an `NSMenu` from a sidebar menu spec, recursing for submenus. Each item
/// carries its own closure, so the menu needs no target kept alive beside it.
@MainActor
func sidebarMenu(_ items: [SidebarMenuItem]) -> NSMenu {
    let menu = NSMenu()
    for item in items {
        switch item {
        case .separator:
            menu.addItem(.separator())
        case let .disabled(title):
            // A nil action leaves the item greyed out and un-clickable.
            let menuItem = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            menuItem.isEnabled = false
            menu.addItem(menuItem)
        case let .action(title, handler):
            menu.addItem(ClosureMenuItem(title: title, handler: handler))
        case let .checked(title, isOn, handler):
            let menuItem = ClosureMenuItem(title: title, handler: handler)
            menuItem.state = isOn ? .on : .off
            menu.addItem(menuItem)
        case let .section(title):
            menu.addItem(.sectionHeader(title: title))
        case let .agent(preset, handler):
            let menuItem = ClosureMenuItem(title: preset.displayName, handler: handler)
            menuItem.image = agentMenuImage(for: preset)
            menu.addItem(menuItem)
        case let .submenu(title, children):
            let menuItem = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            // An empty submenu (e.g. nothing to group with) reads as a
            // disabled, un-openable parent rather than a dead-end click.
            menuItem.isEnabled = !children.isEmpty
            menuItem.submenu = children.isEmpty ? nil : sidebarMenu(children)
            menu.addItem(menuItem)
        }
    }
    return menu
}

/// One entry in a sidebar row's right-click menu — a titled action, an agent row
/// (display name plus brand icon, the File ▸ New Chat row shape), a titled
/// submenu of further entries, or a separator.
enum SidebarMenuItem {
    case action(String, @MainActor () -> Void)
    /// An action with a checkmark beside it while `isOn`.
    case checked(String, isOn: Bool, @MainActor () -> Void)
    /// A greyed heading that names the rows below it.
    case section(String)
    case agent(AgentPreset, @MainActor () -> Void)
    indirect case submenu(String, [SidebarMenuItem])
    /// A greyed-out, non-actionable row — used to explain an empty submenu inline
    /// (e.g. "No SSH hosts in ~/.ssh/config") rather than leaving a dead click.
    case disabled(String)
    case separator
}

/// A sidebar row's right-click menu, built as an AppKit `NSMenu` rather than
/// SwiftUI's `.contextMenu` — the latter rings the targeted row with an
/// un-styleable accent highlight (the blue border). A secondary-click recognizer on
/// the row's own view pops the menu, so nothing emphasizes the row. Mirrors the file
/// browser's `RowContextMenu`.
struct SidebarRowContextMenu: NSViewRepresentable {
    /// The menu's contents, built when it pops rather than when the row renders.
    /// A session row's menu asks the store real questions — which sessions this
    /// one could be grouped with, and what each of those is called — and a
    /// right-click is rare where a render is not, so the spec stays a closure the
    /// coordinator calls on demand.
    let items: () -> [SidebarMenuItem]
    /// Reports the menu opening (`true`) and closing (`false`) so the row can paint a
    /// light lift while its menu is up — the feedback the blue ring used to give,
    /// minus the ring.
    var onMenuState: (Bool) -> Void = { _ in }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        context.coordinator.owner = view
        context.coordinator.items = items
        context.coordinator.onMenuState = onMenuState
        context.coordinator.attach()
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.items = items
        context.coordinator.onMenuState = onMenuState
        context.coordinator.attach()
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.detach()
    }

    @MainActor
    final class Coordinator: NSObject, NSMenuDelegate {
        weak var owner: NSView?
        var items: () -> [SidebarMenuItem] = { [] }
        var onMenuState: (Bool) -> Void = { _ in }
        private weak var hostView: NSView?
        private var recognizer: NSClickGestureRecognizer?

        func attach() {
            DispatchQueue.main.async { [weak self] in
                guard let self, let owner = self.owner else { return }
                guard let host = Self.rowView(above: owner) else { return }
                if hostView === host, recognizer != nil { return }
                detach()
                let recognizer = NSClickGestureRecognizer(target: self, action: #selector(self.showMenu(_:)))
                recognizer.buttonMask = 0x2 // secondary (right) mouse button
                host.addGestureRecognizer(recognizer)
                self.recognizer = recognizer
                self.hostView = host
            }
        }

        func detach() {
            if let recognizer, let hostView { hostView.removeGestureRecognizer(recognizer) }
            recognizer = nil
            hostView = nil
        }

        @objc private func showMenu(_ recognizer: NSClickGestureRecognizer) {
            guard let hostView else { return }
            // A right-click does not make its window key, and the menu's commands act on
            // the active window's workspace and selection. Make this window key first,
            // which makes it active, so they act where the menu opened.
            if let window = hostView.window, !window.isKeyWindow {
                window.makeKeyAndOrderFront(nil)
                MainWindowController.all.first { $0.window === window }?.activate()
            }
            let menu = sidebarMenu(items())
            menu.delegate = self
            menu.popUp(positioning: nil, at: recognizer.location(in: hostView), in: hostView)
        }

        // NSMenuDelegate — surface the open/close so the row lifts while its menu is up.
        func menuWillOpen(_ menu: NSMenu) { onMenuState(true) }
        func menuDidClose(_ menu: NSMenu) { onMenuState(false) }

        private static func rowView(above view: NSView) -> NSView? {
            var ancestor = view.superview
            while let current = ancestor {
                if current is NSTableRowView { return current }
                ancestor = current.superview
            }
            return nil
        }
    }
}

/// The ＋ in a project header: a plus in a thin ring, as in Rex. A click pops the
/// project's add menu below it, a real `NSMenu` so its rows carry the brand icons.
private struct ProjectAddButton: View {
    let chrome: ChromeTheme?
    let items: () -> [SidebarMenuItem]
    @State private var isHovering = false
    @State private var anchor = MenuAnchor()

    var body: some View {
        Button {
            guard let view = anchor.view else { return }
            sidebarMenu(items()).popUp(
                positioning: nil, at: NSPoint(x: 0, y: view.bounds.height + 4), in: view)
        } label: {
            // A bare ＋ as in Rex, in the header label's weight like the fold chevron beside it.
            let ink = chrome?.foreground ?? .secondary
            Image(systemName: "plus")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(ink.opacity(isHovering ? 0.9 : 0.55))
            .frame(width: 22, height: 22)
            .contentShape(Rectangle())
        }
        .buttonStyle(PressShrinkStyle())
        .onHover { isHovering = $0 }
        .background(MenuAnchorView(anchor: anchor))
        .help(localized("New Agent Tab"))
    }
}

/// The inline close action on a session row: a plain ✕ in the row's ink that lifts a faint disc
/// under the pointer (`CloseHoverChip`), and shrinks a step on a press so the click registers.
private struct SessionRowCloseButton: View {
    let help: String
    let chrome: ChromeTheme?
    let action: () -> Void
    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            HugeIconView(icon: .close, size: ChromeGlyph.size(for: .close),
                         color: chrome?.foreground ?? .secondary,
                         lineWidthOverride: ChromeGlyph.lineWidth())
                .frame(width: 22, height: 22)
                .background(CloseHoverChip(isHovering: isHovering, ink: chrome?.foreground ?? .primary))
                .contentShape(Rectangle())
        }
        .buttonStyle(PressShrinkStyle())
        .onHover { isHovering = $0 }
        .help(help)
    }
}

private struct PressShrinkStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.85 : 1)
            .animation(.easeOut(duration: 0.1), value: configuration.isPressed)
    }
}

/// A session row. Hovering reveals a close button on the trailing edge (same
/// opacity-reveal pattern as the project header).
/// A one-line title that fades out at its end instead of ending in "…", as Rex's tab titles do
/// (`TabItemView.titleFadeMask`, applied only when the measured title overflows). A fade loses
/// no glyph to an ellipsis and still shows how the text goes on. `trailingClearance` is the width
/// at the end covered by controls drawn over the title; the title fades out before it. A title
/// that is cut shows in full in its tooltip.
struct FadingTitle: View {
    let text: Text
    let fullText: String
    var trailingClearance: CGFloat = 0
    static let fadeWidth: CGFloat = 20
    @State private var fullWidth: CGFloat = 0
    @State private var shownWidth: CGFloat = 0

    var body: some View {
        let visible = max(shownWidth - trailingClearance, 0)
        // Before the first layout both widths are 0: nothing is known to be cut yet.
        let isCut = shownWidth > 0 && fullWidth > visible + 0.5
        text
            .lineLimit(1)
            .fixedSize()
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { fullWidth = $0 }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { shownWidth = $0 }
            .clipped()
            // One mask that is always there, so a title crossing the edge keeps its identity and
            // its measurements. Opaque black, not a bare shape: a shape fills with the label
            // colour, whose alpha would dim the title. A title that fits gets a solid mask.
            .mask(alignment: .leading) {
                ZStack(alignment: .leading) {
                    Color.black.frame(width: isCut ? max(visible - Self.fadeWidth, 0) : nil)
                    LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing)
                        .frame(width: isCut ? min(Self.fadeWidth, visible) : 0)
                        .padding(.leading, isCut ? max(visible - Self.fadeWidth, 0) : 0)
                }
            }
            .help(isCut ? fullText : "")
    }
}

private struct SessionRow: View {
    @Environment(\.sidebarLeadingTrim) private var sidebarLeadingTrim
    @Environment(\.sidebarTrailingClearance) private var sidebarTrailingClearance
    @EnvironmentObject var store: TermioStore
    @EnvironmentObject private var window: WindowContext
    @EnvironmentObject var settings: AppSettings
    @EnvironmentObject private var sidebarDrag: SidebarDragState
    let session: Session
    let chrome: ChromeTheme?
    /// Leading inset for the row's content. Sessions sit at 16 under a project.
    var leadingIndent: CGFloat = 16
    /// This row's segment of the split-group bracket, or `nil` when the session
    /// isn't part of an adjacent run of on-screen panes (see `splitLinkMarks`).
    var splitLink: SplitLinkMark?
    /// When shown as a pinned shortcut in the top "Pinned" working set, the muted
    /// origin trail (e.g. "web-app" or "web-app/feat") that says where the real row
    /// lives. `nil` for a row in its normal tree spot.
    var breadcrumb: String? = nil
    /// Whether rows in this column carry a device mark at all. Answered once per
    /// render by the list (a machine's own workspace marks nothing), because the
    /// question is about the workspace on screen, not about this row — asking it
    /// per row scanned the workspaces once per row.
    var marksDevice: Bool = true
    /// Every member when this row stands for a split group, as Rex draws one; empty
    /// for a session alone.
    var groupMembers: [Session] = []
    @State private var isHovering = false
    /// The group's member list, shown while the pointer rests on the row or the list.
    @State private var showsMembers = false
    /// The row's frame, for placing the member card beside it.
    @State private var membersAnchor = MenuAnchor()
    @State private var membersCard = HoverCard()
    @State private var isOverMembers = false

    private var isGroup: Bool { groupMembers.count > 1 }

    /// The status the row shows: a group's most urgent member's, so a pane that needs
    /// you is never hidden behind the one in focus.
    private func rowStatus() -> SessionStatus {
        guard isGroup else { return store.status(for: session.id) }
        let all = groupMembers.map { store.status(for: $0.id) }
        for status in [SessionStatus.needsAttention, .working, .done] where all.contains(status) {
            return status
        }
        return .idle
    }

    /// The group's panes and their split: what the member card draws.
    private var membersLayout: [AnyHashable] {
        [AnyHashable(groupMembers.map(\.id)), AnyHashable(store.splitGroups.first { $0.contains(session.id) })]
    }

    private func presentMembers() {
        // A group that dissolved under the card takes the card with it.
        guard showsMembers, isGroup, let row = membersAnchor.view else {
            if showsMembers { showsMembers = false }
            return membersCard.hide()
        }
        membersCard.show(
            SidebarGroupMembers(members: groupMembers,
                                layout: store.splitGroups.first { $0.contains(session.id) }) { id in
                showsMembers = false
                // The card's panel never activates its window, and the selection is the active
                // window's: bring the row's window forward first, or the click selects in another.
                membersAnchor.view?.window?.makeKeyAndOrderFront(nil)
                store.selectedSessionID = id
            }
            .onHover { isOverMembers = $0; updateMembers() }
            .environmentObject(store)
            .environmentObject(settings),
            beside: row)
    }

    /// Shows the member list once the pointer has rested, and takes it down once it has
    /// left both the row and the list.
    private func updateMembers() {
        guard isGroup else { return }
        let wanted = isHovering || isOverMembers
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(wanted ? 350 : 200))
            if (isHovering || isOverMembers) == wanted, showsMembers != wanted { showsMembers = wanted }
        }
    }

    /// How far the close button reaches past the row's content into the highlight's end.
    private static let closeButtonOutset: CGFloat = 6
    /// The room the title leaves for the close button on hover: the button, less the part
    /// past the content's edge, with the spacer's 4 points as the gap before it.
    private static let closeButtonReserve: CGFloat = 22 - closeButtonOutset

    /// Held over long enough that a release groups with it: drawn in the selected
    /// row's glass, the same material as the row in your hand.
    private var isDropTarget: Bool { sidebarDrag.groupTarget == session.id }
    /// In your hand, or easing into its slot: the slot stays as the gap the rows make
    /// room around, and the sidebar's floating copy draws the row.
    private var isLiftedOut: Bool {
        store.draggingSessionID == session.id || sidebarDrag.settling == session.id
    }
    private var isArming: Bool { sidebarDrag.arming == session.id }
    /// The full row's height and the content's, measured: the bracket spans the difference too.
    @State private var rowHeight: CGFloat = 0
    @State private var contentHeight: CGFloat = 0

    /// A group the in-flight session belongs to reads brighter for the length of
    /// the drag, so the group a release would pull it out of is visible before you
    /// let go. Without it the only trace is the bracket moving afterwards.
    private var marksSourceGroup: Bool {
        guard let dragged = store.draggingSessionID,
              let group = store.splitGroups.first(where: { $0.contains(dragged) })
        else { return false }
        return group.contains(session.id)
    }

    private var isSelected: Bool {
        guard let selected = window.selectedSessionID else { return false }
        return selected == session.id || groupMembers.contains { $0.id == selected }
    }

    /// The machine this row runs on, or `nil` when it runs here — or when the
    /// workspace *is* that machine, since its name is already in the toolbar band.
    /// Marking every row of a machine's own workspace repeats one fact down the
    /// whole column, which is noise, not a cue.
    private var remoteDevice: KnownDevice? {
        guard marksDevice else { return nil }
        return .running(session)
    }

    /// The row's right-click menu. Rename/Pin/Close Session are always present; the two
    /// split "type switch" items appear conditionally — "Ungroup" only when the
    /// session is already in a group (联合 → 独立), and "Group with ▸" only when
    /// there is a sibling to combine it with (独立 → 联合).
    private var menuItems: [SidebarMenuItem] {
        sessionMenuItems(store: store, session: session)
    }

    var body: some View {
        // A session whose process the device buried reads as what it is — a spent
        // row with the reason it ended — in its own place in the tree, rather than
        // being moved to a separate list. The tombstone is a fact about the row.
        // Asked with the session in hand, not its id: the id form would look the
        // session back up to reach the daemon name this row already carries.
        if let tombstone = store.termiodEndReason(for: session) {
            EndedSessionRow(session: session, tombstone: tombstone, chrome: chrome,
                            leadingIndent: leadingIndent)
        } else {
            liveBody
        }
    }

    private var liveBody: some View {
        // Read once: the glyph, the ring and the tooltip all present the same
        // status, and reading it three times is three lookups for one fact.
        let status = rowStatus()
        return HStack(spacing: 6) {
            // The leading mark is always the row's identity: the vendor's brand mark in
            // its own color, or the server glyph for an SSH terminal. The working
            // spinner rides the trailing edge instead, so the mark never swaps out.
            // The tile is the icon, as in Rex: a square plate and a one-colour glyph.
            Group {
                if isGroup {
                    // A group stacks at most three of its panes' cards straight up, as Rex
                    // does. The stack reads as one mark, so the whole of it — bands and front
                    // card — is centred on the row, not the front card alone.
                    TabIconStack(ids: [session.id] + groupMembers.map(\.id).filter { $0 != session.id },
                                 status: .idle, showsStatus: false)
                } else {
                    TabIconTile(session: session, agent: store.effectiveAgent(for: session),
                                foreground: store.foregroundCommand(for: session.id), size: 20)
                }
            }
            .frame(width: TabIconStack.tile, height: TabIconStack.tile)
            .help(store.statusDescription(for: session.id))
            // The trailing cluster sits over the title rather than beside it, so the title runs to
            // the row's end and fades under the cluster only while one of its marks shows.
            // A device mark ends the flow on a remote row, and the cluster covers the mark, not the title.
            let clearance: CGFloat = (isHovering || status.showsTrailingMark) && remoteDevice == nil
                ? Self.closeButtonReserve : 0
            let title = store.displayTitle(for: session)
            VStack(alignment: .leading, spacing: 0) {
                // The origin trail on a pinned shortcut row rides in the title's own line, so a
                // session lifted to the top working set still says which project it belongs to,
                // and the trail is what fades first when the row is tight.
                FadingTitle(
                    text: Text(title)
                        .font(settings.interfaceFont)
                        .foregroundStyle(chrome.map { AnyShapeStyle($0.foreground) } ?? AnyShapeStyle(.primary))
                        + (breadcrumb.map {
                            Text("  · \($0)").font(.system(size: 10)).foregroundStyle(.tertiary)
                        } ?? Text(verbatim: "")),
                    fullText: breadcrumb.map { "\(title) · \($0)" } ?? title,
                    trailingClearance: clearance)
                // The agent left but its wrapped shell survives ("Claude Code
                // exited — shell"): the row says what happened in its own place
                // instead of changing identity (#528). A link that is down
                // outranks it — while that is true the pane is not showing the
                // session at all.
                if let notice = store.connectionNotice(for: session.id)
                    ?? store.agentExitNotice(for: session.id) {
                    FadingTitle(
                        text: Text(notice)
                            .font(settings.interfaceFont)
                            .foregroundStyle(.secondary),
                        fullText: notice,
                        trailingClearance: clearance)
                }
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            // The machine the row runs on, when that is not this Mac. Almost
            // always the workspace's own machine — everything filed under a
            // workspace is on it — but not always: a remote terminal opened from
            // a project row is filed under that row wherever it runs. So the
            // device stays a property of the row, and the mark arrives before the
            // mistake rather than after it. Local rows carry nothing.
            if let device = remoteDevice {
                DeviceMarkView(
                    mark: DeviceMark.mark(
                        for: device, current: store.currentDevice, state: store.deviceSessions),
                    name: device.name)
            }
        }
        // The trailing edge, as in Rex: the status mark rests here and the close button takes its
        // place on hover, both over the title, which fades out beneath them (`FadingTitle`). Reordering
        // is a drag of the whole row (no separate handle), so the cluster carries no handle.
        .overlay(alignment: .trailing) {
            ZStack(alignment: .trailing) {
                // The status mark holds the close button's slot and gives it up on hover.
                // No status color: its motion already says "working", and color
                // stays reserved for the done / attention dots.
                if status == .working {
                    WorkingIndicator(tint: .sidebarWorkingInk)
                        .frame(width: 12, height: 12)
                        .frame(width: 22, height: 22)
                        .opacity(isHovering ? 0 : 1)
                        .allowsHitTesting(false)
                        .help(store.statusDescription(for: session.id))
                } else if status.showsTrailingMark {
                    StatusDot(status: status, isBadge: false)
                        .frame(width: 22, height: 22)
                        .opacity(isHovering ? 0 : 1)
                        .help(store.statusDescription(for: session.id))
                }
                SessionRowCloseButton(help: localized("Close tab"), chrome: chrome) {
                    store.requestCloseSession(session.id)
                }
                .opacity(isHovering ? 1 : 0)
                .allowsHitTesting(isHovering)
            }
            // Out past the content's trailing inset into the highlight's rounded end, where a
            // tab's close button sits in its pill.
            .padding(.trailing, -Self.closeButtonOutset)
        }
        .padding(.vertical, settings.interfaceRowPadding)
        // Indent the session content under its project header so the rows read as a child group rather than a flat sibling
        // list. The selection highlight (listRowBackground) stays full-width — the
        // standard macOS source-list look where children inset but the lift spans
        // the row.
        .padding(.leading, leadingIndent - sidebarLeadingTrim)
        .padding(.trailing, sidebarTrailingClearance)
        // The row in your hand leaves its slot empty, but not its bracket: the slot is
        // where it lands, and the bracket there is the group a release makes.
        .opacity(isLiftedOut ? 0 : 1)
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.height
        } action: { height in
            if contentHeight != height { contentHeight = height }
        }
        // Keep the bracket in the final 16-point gutter immediately before the child
        // icon. It reaches
        // past the content through the list's own row inset to the row's edge, so one
        // row's segment meets the next instead of breaking between them.
        .overlay(alignment: .leading) {
            if let splitLink {
                SplitLinkGlyph(mark: splitLink, chrome: chrome, isMarked: marksSourceGroup)
                    .frame(width: 16)
                    .padding(.vertical, -max(0, rowHeight - contentHeight) / 2)
                    .padding(.leading, max(0, leadingIndent - 16) - sidebarLeadingTrim)
            }
        }
        .modifier(SessionRowDragAndDrop(session: session,
                                         leading: leadingIndent - sidebarLeadingTrim))
        .onHover { isHovering = $0; updateMembers() }
        // The member list floats beside the row as a card, not a popover: a popover's arrow
        // was the one curved shape in a column of straight edges.
        .background(MenuAnchorView(anchor: membersAnchor))
        .onChange(of: showsMembers) { _, _ in presentMembers() }
        // A pane that closes or moves while the card is up is redrawn out of it at once, so the
        // card never offers a pane that is gone.
        .onChange(of: membersLayout) { _, _ in if showsMembers { presentMembers() } }
        .onDisappear { membersCard.hide() }
        // Click-to-select rides a *simultaneous* tap, not `.onTapGesture`: an
        // exclusive tap gesture preempts the row drag (it never starts), while a
        // simultaneous one fires only when the mouse goes down and up in place, so
        // click-select and drag-reorder coexist. List's native `selection:` binding
        // can't carry the click instead — with `.onDrag` mounted, NSTableView's
        // click-to-select doesn't commit for seconds (the drag machinery swallows
        // the mouseDown), which shipped as v0.19.0's dead sidebar clicks.
        .simultaneousGesture(TapGesture().onEnded {
            // Re-tapping the row you're already on returns to its terminal, closing its
            // open file editor. Tapping a *different* session must NOT clear here: the
            // selection didSet captures the outgoing session's inspector layout first
            // (issue #160), so clearing pre-capture would drop its open file.
            if window.selectedSessionID == session.id {
                store.openFileURL = nil
            }
            store.selectedSessionID = session.id
            // Re-tapping the row you're already on still clears a resting
            // done/attention dot (the selection didSet only reacts to a change).
            store.markSeen(session.id)
        })
        // NSMenu rather than SwiftUI's `.contextMenu` so right-click leaves no blue
        // accent ring on the row (see `SidebarRowContextMenu`).
        .background(SidebarRowContextMenu(items: { menuItems }))
        // The group target takes the selection's glass rather than a cue of its own:
        // selected, in your hand and "into this" are one material.
        .listRowBackground(
            SidebarRowHighlight(isSelected: (isSelected && !isLiftedOut) || isDropTarget,
                                isHovering: isHovering && !isLiftedOut,
                                chrome: chrome, isGlass: true, isArming: isArming)
                .padding(.trailing, sidebarTrailingClearance)
                // The row background spans the whole row, inset included: what the
                // bracket has to reach.
                .onGeometryChange(for: CGFloat.self) { proxy in
                    proxy.size.height
                } action: { height in
                    if rowHeight != height { rowHeight = height }
                }
                // Selection snaps too. A new session inserts a row and moves the old
                // selection in the same frame; List froze the 120ms fade-out mid-way on
                // the moved row, leaving a second, half-lit lift under the new one.
                .animation(nil, value: isSelected)
                .animation(nil, value: isHovering)
                // No animation on the drop cue: it must snap off the instant the drag
                // leaves or commits (VS Code's `Over` feedback is instant), otherwise
                // the lift lingers on the row while it's already moving.
                .animation(nil, value: isDropTarget)
        )
        // No animation on hover, here or on the highlight above: a fade is latency
        // on a cue whose job is to track the pointer, the same call as the file
        // tree (#466). Scrolling moves rows under a still pointer, so a 120ms fade
        // left a trail of half-lit rows behind the scroll.
        .animation(nil, value: isHovering)
    }
}

/// A row whose session the device buried. The reason is the host's word
/// (`exited` · `killed`) turned into something a person reads — the host
/// describes state and never decides presentation. A session the host lost is
/// restarted instead (`restartLostSessions`), so it never reaches this row.
///
/// It stays clickable: opening it spawns the session again under the same name,
/// which is what the user means by clicking a row that used to work.
private struct EndedSessionRow: View {
    @Environment(\.sidebarLeadingTrim) private var sidebarLeadingTrim
    @Environment(\.sidebarTrailingClearance) private var sidebarTrailingClearance
    @EnvironmentObject var store: TermioStore
    @EnvironmentObject private var window: WindowContext
    @EnvironmentObject var settings: AppSettings
    @EnvironmentObject private var sidebarDrag: SidebarDragState
    let session: Session
    let tombstone: Termiod.SessionTombstone
    let chrome: ChromeTheme?
    var leadingIndent: CGFloat = 16
    @State private var isHovering = false

    private var isSelected: Bool { window.selectedSessionID == session.id }

    /// The same group target and gap the live row draws.
    private var isDropTarget: Bool { sidebarDrag.groupTarget == session.id }
    private var isLiftedOut: Bool {
        store.draggingSessionID == session.id || sidebarDrag.settling == session.id
    }
    private var isArming: Bool { sidebarDrag.arming == session.id }

    private var reason: String {
        switch tombstone.reason {
        case "exited":
            guard let status = tombstone.exitStatus else { return localized("Ended") }
            return status == 0 ? localized("Ended") : localized("Ended — exit \(status)")
        case "killed": return localized("Closed")
        // A reason a newer daemon added and this build has no words for. The
        // fallback is the plainest true thing, never the wire word: the daemon's
        // vocabulary is protocol, and printing it puts a wire word on screen.
        default: return localized("Ended")
        }
    }

    var body: some View {
        HStack(spacing: 6) {
            TabIconTile(session: session, agent: store.effectiveAgent(for: session), size: 20)
                .saturation(0)
                .opacity(0.5)
            VStack(alignment: .leading, spacing: 0) {
                Text(store.displayTitle(for: session))
                    .font(settings.interfaceFont)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(reason)
                    .font(settings.interfaceFont)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
        }
        .padding(.vertical, settings.interfaceRowPadding)
        .padding(.leading, leadingIndent - sidebarLeadingTrim)
        .padding(.trailing, sidebarTrailingClearance)
        .opacity(isLiftedOut ? 0 : 1)
        .modifier(SessionRowDragAndDrop(session: session,
                                         leading: leadingIndent - sidebarLeadingTrim))
        .onHover { isHovering = $0 }
        .simultaneousGesture(TapGesture().onEnded { store.selectedSessionID = session.id })
        .background(SidebarRowContextMenu(items: {
            [.action(localized("Close Tab")) { store.requestCloseSession(session.id) }]
        }))
        .listRowBackground(
            SidebarRowHighlight(isSelected: (isSelected && !isLiftedOut) || isDropTarget,
                                isHovering: isHovering && !isLiftedOut, chrome: chrome, isGlass: true,
                                isArming: isArming)
                .padding(.trailing, sidebarTrailingClearance)
                .animation(nil, value: isHovering)
                // No animation on the drop cue: it must snap off the instant the
                // drag leaves or commits, as on the live row.
                .animation(nil, value: isDropTarget))
    }
}

/// The frosted-grey lift behind a session row. Selection reads as a translucent
/// "liquid glass" material (frosted, not a saturated accent fill) so the row text
/// stays primary and the eye lands on content; hover is a fainter grey, clearly
/// lighter than selection so the two states never blur together. Shared with the
/// file browser's folder drag highlight (see `FileRow`) so both side panels lift
/// rows identically.
struct SidebarRowHighlight: View {
    let isSelected: Bool
    let isHovering: Bool
    let chrome: ChromeTheme?
    /// `nil` draws the session sidebar's capsule. A radius draws a rounded rectangle instead, for
    /// the file tree's and the issue list's wide rows, where a capsule's ends read as a text field.
    var cornerRadius: CGFloat? = nil
    /// Selection in the selected tab's glass, with a neutral hover under it, rather than a fill or
    /// the theme's accent: the session sidebar's rows and the tabs above the cards are the same
    /// sessions, so selecting one reads the same in either layout.
    var isGlass = false
    /// A held drag arming to group with this row: the glass fills in over the hold, so the
    /// wait reads as progress. Snaps off when the hold ends; when it arms, `isSelected` takes over.
    var isArming = false

    var body: some View {
        if let cornerRadius {
            lift(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        } else {
            lift(Capsule(style: .continuous))
        }
    }

    @ViewBuilder
    private func lift<S: InsettableShape>(_ shape: S) -> some View {
        if isGlass {
            glass(shape)
        } else if let chrome {
            themed(chrome, shape)
        } else {
            system(shape)
        }
    }

    /// The default grey lift: selection a clear step above hover. A plain ink fill,
    /// never a material — inside a table row a material follows the row's emphasis,
    /// so it drew accent-tinted while the list had keyboard focus and grey once a
    /// click on the terminal took it, changing colour under a selection that had
    /// not moved. Fill only — no border, so the row reads as a soft highlight
    /// rather than an outlined chip.
    private func system<S: InsettableShape>(_ shape: S) -> some View {
        shape
            .fill(Color.primary.opacity(fillOpacity))
            .overlay { if isSelected { GlassRim(shape: shape) } }
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
    }

    /// The themed lift: a translucent wash of the theme's accent so the active
    /// session reads as accent-tinted (VSCode's active list item), with hover a
    /// fainter step below selection. Fill only — no border.
    private func themed<S: InsettableShape>(_ chrome: ChromeTheme, _ shape: S) -> some View {
        shape
            .fill(chrome.accent.opacity(accentOpacity))
            .overlay { if isSelected { GlassRim(shape: shape) } }
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
    }

    @ViewBuilder
    private func glass<S: InsettableShape>(_ shape: S) -> some View {
        Group {
            if isSelected {
                SelectionGlass(shape: shape)
            } else {
                shape.fill(Color.primary.opacity(isHovering ? 0.045 : 0))
                    .overlay {
                        SelectionGlass(shape: shape)
                            .opacity(isArming ? 1 : 0)
                            .animation(isArming ? .linear(duration: TermioStore.groupDwell) : nil,
                                       value: isArming)
                    }
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 1)
    }

    private var fillOpacity: Double {
        if isSelected { return 0.12 }
        if isHovering { return 0.045 }
        return 0
    }

    private var accentOpacity: Double {
        if isSelected { return 0.22 }
        if isHovering { return 0.10 }
        return 0
    }
}

/// The resting "your turn" status: green when the agent just finished, orange when it's
/// blocked on you. Working is the spinner and idle is nothing, so only those two states show
/// the dot. As a badge it sits on a mark's top-trailing corner, an overlay that never shifts
/// the layout, with a dark rim that cuts it out of the tile underneath. Otherwise it is a plain
/// dot centered in its frame, as at a sidebar row's end.
struct StatusDot: View {
    let status: SessionStatus
    var isBadge = true

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: 7, height: 7)
            .padding(1.5)
            .background(Circle().fill(Color(nsColor: .windowBackgroundColor)).opacity(isBadge ? 1 : 0))
            .offset(x: isBadge ? 3 : 0, y: isBadge ? -3 : 0)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: isBadge ? .topTrailing : .center)
            .opacity(status == .done || status == .needsAttention ? 1 : 0)
            .allowsHitTesting(false)
    }

    private var color: Color {
        status == .needsAttention ? .orange : .green
    }
}

extension SessionStatus {
    /// A sidebar row ends in a mark for these: the spinner, or the done / attention dot.
    var showsTrailingMark: Bool { self == .working || self == .done || self == .needsAttention }
}

extension Color {
    /// Pure ink for the sidebar's working spinner: `labelColor` keeps ~15%
    /// transparency and the sidebar's vibrancy lightens it again, which left even
    /// the comet's full-opacity head reading grey. Appearance-adaptive
    /// black/white punches through both. The shared `WorkingIndicator` takes its
    /// tint from the caller so iOS can pass an agent brand color instead.
    static let sidebarWorkingInk = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? .white : .black
    })
}

/// Sidebar nudge shown when agents run with the status hooks disabled. Low-alarm by
/// design — a neutral card, not an accent banner. "Enable" turns the hooks back on.
private struct AgentHooksOffBanner: View {
    let enable: () -> Void

    var body: some View {
        HStack(spacing: 9) {
            Image(systemName: "dot.radiowaves.left.and.right")
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text(localized("Live agent status is off"))
                    .font(.callout.weight(.medium))
                Text(localized("Agents won’t show as working."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            Button(localized("Enable"), action: enable)
                .buttonStyle(.borderless)
                .font(.callout.weight(.medium))
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 10)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(InkStyle.hover)
        )
        .padding(.vertical, 4)
    }
}

/// The panes a split-group row stands for, listed under the pointer as Rex lists them. One line
/// per pane: its tile, its title and folder, its status, and a map of the split with its own
/// pane lit — two panes of the same agent in the same folder are told apart by where they sit.
/// A click focuses that pane.
private struct SidebarGroupMembers: View {
    let members: [Session]
    let layout: SplitNode?
    let select: (Session.ID) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(members) { member in
                SidebarGroupMemberRow(member: member, layout: layout, select: select)
            }
        }
        .padding(Self.padding)
        .frame(width: 280)
        // Solid, not see-through glass: the card opens over the terminal, and a busy screen
        // behind the rows made them hard to read.
        .background(RoundedRectangle(cornerRadius: Self.radius, style: .continuous)
            .fill(Color(nsColor: .windowBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: Self.radius, style: .continuous)
            .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5))
    }

    static let radius: CGFloat = 12
    static let padding: CGFloat = 5
    /// A row's highlight sits `padding` inside the card, so its corner is the card's less that:
    /// the two curves then share a centre and the gap between them stays even all the way round.
    static var rowRadius: CGFloat { radius - padding }
}

private struct SidebarGroupMemberRow: View {
    @EnvironmentObject var store: TermioStore
    @EnvironmentObject var settings: AppSettings
    let member: Session
    let layout: SplitNode?
    let select: (Session.ID) -> Void
    @State private var isHovering = false

    var body: some View {
        let status = store.status(for: member.id)
        Button { select(member.id) } label: {
            HStack(spacing: 8) {
                TabIconTile(session: member, agent: store.effectiveAgent(for: member),
                            foreground: store.foregroundCommand(for: member.id), size: 20)
                HStack(spacing: 4) {
                    Text(store.displayTitle(for: member))
                        .font(settings.interfaceFont)
                        .lineLimit(1)
                    if let folder = store.titleFolder(for: member.id) {
                        Text(Self.abbreviatingHome(folder))
                            .font(settings.interfaceFont)
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                .layoutPriority(1)
                Spacer(minLength: 6)
                if status == .working {
                    WorkingIndicator(tint: .sidebarWorkingInk).frame(width: 12, height: 12)
                } else if status.showsTrailingMark {
                    StatusDot(status: status, isBadge: false).frame(width: 12, height: 12)
                }
                if let layout {
                    PaneMapGlyph(layout: layout, lit: member.id)
                        .frame(width: 18, height: 13)
                }
            }
            .padding(.horizontal, 6)
            .frame(height: 30)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: SidebarGroupMembers.rowRadius, style: .continuous)
                    .fill(Color.primary.opacity(store.selectedSessionID == member.id ? 0.12
                                                : isHovering ? 0.08 : 0)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .help(store.statusDescription(for: member.id))
    }

    private static func abbreviatingHome(_ path: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if path == home { return "~" }
        if path.hasPrefix(home + "/") { return "~" + path.dropFirst(home.count) }
        return path
    }
}

/// A split group's layout in miniature, with one pane filled: where that pane sits on screen.
/// Drawn from the group's own split tree, so it matches what the cards show.
struct PaneMapGlyph: View {
    let layout: SplitNode
    let lit: Session.ID

    var body: some View {
        Canvas { context, size in
            draw(layout, in: CGRect(origin: .zero, size: size), context: &context)
        }
    }

    private func draw(_ node: SplitNode, in rect: CGRect, context: inout GraphicsContext) {
        switch node {
        case .leaf(let id):
            let pane = Path(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), cornerRadius: 2)
            if id == lit {
                context.fill(pane, with: .color(.primary.opacity(0.85)))
            } else {
                context.stroke(pane, with: .color(.primary.opacity(0.35)), lineWidth: 1)
            }
        case .split(let branch):
            let gap: CGFloat = 1.5
            let (first, second): (CGRect, CGRect)
            if branch.direction == .horizontal {
                let width = (rect.width - gap) * branch.ratio
                first = CGRect(x: rect.minX, y: rect.minY, width: width, height: rect.height)
                second = CGRect(x: rect.minX + width + gap, y: rect.minY,
                                width: rect.width - width - gap, height: rect.height)
            } else {
                let height = (rect.height - gap) * branch.ratio
                first = CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: height)
                second = CGRect(x: rect.minX, y: rect.minY + height + gap,
                                width: rect.width, height: rect.height - height - gap)
            }
            draw(branch.first, in: first, context: &context)
            draw(branch.second, in: second, context: &context)
        }
    }
}

/// A card that floats beside a sidebar row while the pointer rests on it: a borderless child
/// window of the row's window, so it can sit over the terminal and carries no popover arrow.
@MainActor
final class HoverCard {
    private var panel: NSPanel?

    func show(_ content: some View, beside anchor: NSView) {
        guard let window = anchor.window else { return }
        let host = NSHostingView(rootView: AnyView(content))
        let size = host.fittingSize
        let panel = self.panel ?? Self.makePanel()
        panel.contentView = host
        let row = window.convertToScreen(anchor.convert(anchor.bounds, to: nil))
        // Beside the row's trailing edge, centred on it, kept on the screen: past the screen's
        // trailing edge it opens on the row's leading side instead.
        var origin = NSPoint(x: row.maxX + 14, y: row.midY - size.height / 2)
        if let visible = window.screen?.visibleFrame {
            origin.y = min(max(origin.y, visible.minY + 4), visible.maxY - size.height - 4)
            if origin.x + size.width > visible.maxX - 4 {
                origin.x = max(visible.minX + 4, row.minX - 14 - size.width)
            }
        }
        panel.setFrame(NSRect(origin: origin, size: size), display: true)
        if panel.parent == nil { window.addChildWindow(panel, ordered: .above) }
        panel.orderFront(nil)
        self.panel = panel
    }

    func hide() {
        guard let panel else { return }
        panel.parent?.removeChildWindow(panel)
        panel.orderOut(nil)
        // The hosted card's closures hold the row, and the row holds this card: let go of the
        // content, or a row that leaves keeps its panel alive.
        panel.contentView = nil
    }

    private static func makePanel() -> NSPanel {
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: true)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        // The window's shadow follows the card's rounded shape, since the rest is clear.
        panel.hasShadow = true
        panel.becomesKeyOnlyIfNeeded = true
        panel.isReleasedWhenClosed = false
        return panel
    }
}
