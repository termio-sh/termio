import AppKit
import SwiftUI

// MARK: - Git pane

/// The git pane, split into two tabs after GitHub Desktop: **Changes** (the working
/// tree's files; clicking a row opens its diff over the terminal) and **History** (past
/// commits and their diffs). Committing and pushing are deliberately left to the
/// terminal — the GUI is for reviewing and reading, not authoring commits. The mode
/// tabs sit at the top (they answer "what am I looking at"); the bottom bar carries the
/// list's totals and refresh (it answers "how much"). The list rows match the file tree
/// (same interface font and `SidebarRowHighlight`). All state lives in `GitPanelModel`.
struct GitChangesView: View {
    @EnvironmentObject var store: TermioStore
    @Environment(\.gitDetail) private var gitDetail
    private var detail: GitDetailRoute { GitDetailRoute(store: store, tile: gitDetail) }
    @EnvironmentObject var settings: AppSettings
    @Environment(\.colorScheme) private var colorScheme

    let repoRoot: String
    /// The machine `repoRoot` is a path on, when it is not this Mac. A device
    /// checkout reads: the pane subscribes to that box's git status and asks it
    /// for diffs, and offers no action it cannot honestly perform there (see
    /// `docs/rfcs/remote-git-plane.md` — the mutation tier is staged separately).
    var device: TermiodRoute? = nil
    /// Lifted up to `FileBrowserView` so the switcher's Changes badge stays in step.
    @Binding var changeCount: Int

    @StateObject private var model: GitPanelModel

    /// Which of the two tabs is showing.
    @State private var mode: GitPaneMode = .changes

    /// Slides the mode switch's selection pill from the old segment to the new one.
    @Namespace private var pillNamespace

    /// Fixed height of the pane's top bar, shared with the diff overlay's file header
    /// (`GitDiffView`) so the two bars — and their bottom hairlines — line up across
    /// the terminal | inspector split.
    static let topBarHeight: CGFloat = 34

    /// The files a "Discard Changes…" action is waiting to confirm — non-nil while the
    /// destructive alert is up, so the actual `git restore`/delete only fires on "OK".
    @State private var pendingDiscard: [GitChange]?

    /// A failed ignore action must not look successful merely because the list reloads.
    @State private var gitignoreErrorMessage: String?

    /// The list's selected rows, by path. Exactly one selected row opens its diff;
    /// several become the targets of the batch context-menu actions.
    @State private var selection = Set<String>()

    /// The last working-tree diff opened from this list. Closing the overlay releases
    /// `selection` (so clicking the same row reopens it), but this row keeps the
    /// selected grey — back from a full-screen diff, the list still shows which file
    /// it was (the Issues list's rule).
    @State private var lastOpenedPath: String?

    init(
        repoRoot: String,
        device: TermiodRoute? = nil,
        changeCount: Binding<Int>,
        isPaneVisible: (() -> Bool)? = nil
    ) {
        self.repoRoot = repoRoot
        self.device = device
        self._changeCount = changeCount
        self._model = StateObject(
            wrappedValue: GitPanelModel(
                repoRoot: repoRoot, device: device, isPaneVisible: isPaneVisible))
    }

    private var chrome: ChromeTheme? { settings.chromeTheme(for: colorScheme) }

    var body: some View {
        VStack(spacing: 0) {
            if model.isRepository {
                topBar
                switch mode {
                case .changes: changesBody
                case .compare: GitCompareView(model: model, repoRoot: repoRoot, device: device, chrome: chrome, font: settings.interfaceFont)
                case .history: GitHistoryView(model: model, repoRoot: repoRoot, device: device, chrome: chrome, font: settings.interfaceFont)
                }
                // Only Changes has a real total to report ("N files +A −D"). History's
                // count would just echo the fetch limit — meaningless, so no bar.
                if mode == .changes { bottomBar }
            } else {
                notARepository
            }
        }
        .task(id: repoRoot) {
            // Resume the remembered inner mode, then let an open overlay override it:
            // the detail dictates the list it sits over (the Issues pane's rule), so a
            // restored History diff never sits on a Changes list. Re-selecting the
            // working-tree row is the mount-time half of the `openDiff` follow below,
            // which only fires on change and so misses a diff that was already open.
            if let remembered = store.gitPaneModes[repoRoot] { mode = remembered }
            if let request = detail.diff, request.repoRoot == repoRoot {
                if request.range != nil {
                    mode = .compare
                } else if request.commit != nil {
                    mode = .history
                } else {
                    mode = .changes
                    selection = [request.change.path]
                    lastOpenedPath = request.change.path
                }
            }
            await model.load()
        }
        .task(id: mode) { if mode == .history { await model.loadHistory() } }
        .onChange(of: mode) { _, mode in store.gitPaneModes[repoRoot] = mode }
        // Replay any refresh that arrived while the inspector was collapsed, the
        // moment the pane is actually shown again (either signal can fire first
        // depending on how the view was re-attached).
        .onAppear { model.flushDeferredRefresh() }
        .onDisappear { model.stopDeviceWatch() }
        .onChange(of: gitDetail?.isVisible ?? store.inspectorVisible) { _, visible in
            if visible {
                model.flushDeferredRefresh()
                model.startDeviceWatch()
            } else {
                // A hidden pane stops watching: the device retires an unwatched
                // resource on its own, so nothing keeps running over there for a
                // pane nobody can see.
                model.stopDeviceWatch()
            }
        }
        .onChange(of: model.changes.count) { _, count in changeCount = count }
        .onChange(of: selection) { _, selected in
            if selected.count == 1, let change = model.changes.first(where: { $0.path == selected.first }) {
                // A selection that merely mirrors the working-tree diff already on screen is the
                // echo of the `store.openDiff` mirror below — a session switch restoring a saved
                // diff lands here — not a click. Re-opening it would count as a fresh open and
                // un-collapse an inspector the user closed (issue #272). Closing the overlay
                // releases the selection, so clicking the same row still reopens it. The saved
                // request carries the sibling list it was captured with, so hand the pane's
                // current one over — that keeps the ← / → walk honest without re-opening.
                let showing = detail.diff
                guard showing?.commit != nil || showing?.change.path != change.path else {
                    detail.refreshSiblings(model.changes)
                    return
                }
                open(change)
            } else if selected.count > 1, detail.diff != nil {
                // A multi-selection has no single diff to show — drop the overlay.
                detail.show(nil)
            }
        }
        // Follow the overlay both ways: ← / → walks inside it, so the list's selection
        // chases the shown file; on close, re-read (the user may have just acted on it)
        // and release a lone selection so clicking the same row reopens its diff. The
        // `openFileURL` guards keep a diff↔preview hand-off from reading as a close.
        .onChange(of: detail.diff) { _, request in
            // Only a working-tree diff belongs to this list; a commit's or a branch
            // comparison's file rows live in their own tab and must not move the
            // Changes selection under them.
            if let request, request.commit == nil, request.range == nil {
                lastOpenedPath = request.change.path
                if selection != [request.change.path] { selection = [request.change.path] }
            }
            if request == nil, detail.file == nil {
                Task { await model.load() }
                if selection.count == 1 { selection.removeAll() }
            }
        }
        .onChange(of: detail.file) { _, url in
            if url == nil, detail.diff == nil, selection.count == 1 { selection.removeAll() }
        }
        .alert(localized("Discard Changes?"), isPresented: discardAlertPresented, presenting: pendingDiscard) { changes in
            Button(localized("Discard Changes"), role: .destructive) { performDiscard(changes) }
            Button(localized("Cancel"), role: .cancel) { pendingDiscard = nil }
        } message: { changes in
            Text(discardMessage(changes))
        }
        .alert(
            localized("Couldn’t update .gitignore"),
            isPresented: gitignoreErrorPresented
        ) {
            Button(localized("OK")) { gitignoreErrorMessage = nil }
        } message: {
            Text(gitignoreErrorMessage ?? localized("The ignore rule couldn’t be added."))
        }
    }

    /// Shown instead of the whole pane — mode switch and all — when the root isn't a
    /// git work tree. Changes, Compare, and History are all equally empty there, so one
    /// honest state replaces three that would each read as "nothing to review". The
    /// pane offers no `git init`: the git pane reads, the terminal writes.
    private var notARepository: some View {
        PaneEmptyState(
            localized("Not a Git Repository"),
            icon: .gitBranch,
            message: localized("This folder isn’t tracked by Git.")
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: Chrome

    /// The pane's mode switch, pinned at the top over a hairline — GitHub Desktop's tab
    /// placement, drawn as our own capsule track with a sliding Liquid Glass selection
    /// pill.
    private var topBar: some View {
        HStack(spacing: 0) {
            modeSwitch
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8)
        .frame(height: Self.topBarHeight)
    }

    private var modeSwitch: some View {
        HStack(spacing: 0) {
            segment(localized("Changes"), .changes)
            segment(localized("Compare"), .compare)
            segment(localized("History"), .history)
        }
        // The selection pill rides behind the active segment and slides across on switch.
        .background { selectionPill }
        .padding(2.5)
        .background { trackBackground }
        // Scope the slide to this control so switching modes doesn't animate the pane
        // content swap below.
        .animation(.snappy(duration: 0.28), value: mode)
    }

    private func segment(_ title: String, _ value: GitPaneMode) -> some View {
        let active = mode == value
        // Constant weight: a semibold-on-select would re-measure the segment and make
        // the track jitter as the pill lands. Selection reads via .primary + the pill.
        return Text(title)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(active ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
            .padding(.horizontal, 10)
            .frame(height: 21)
            .matchedGeometryEffect(id: value, in: pillNamespace)
            .contentShape(.capsule)
            .onTapGesture { mode = value }
            .accessibilityAddTraits(active ? [.isButton, .isSelected] : .isButton)
            .accessibilityAction { mode = value }
    }

    // Flat track + pill on every OS, matching the Issues pane's switch (`CapsuleSwitch`): macOS 26's
    // `.glassEffect` cast an ambient drop shadow that read as stray chrome and made this switch look
    // different from the GitHub pane's, so both now use plain capsule fills with no shadow.
    private var selectionPill: some View {
        Capsule(style: .continuous)
            .fill(Color(nsColor: .controlColor))
            .matchedGeometryEffect(id: mode, in: pillNamespace, isSource: false)
    }

    private var trackBackground: some View {
        Capsule(style: .continuous).fill(InkStyle.hover)
    }

    /// Status strip under the content: what the visible list adds up to. There is no
    /// refresh control — the model watches the worktree and git dir and re-reads on
    /// its own (see `GitPanelModel.armWatcher`), the same invariant that lets IDEs
    /// ship without one.
    private var bottomBar: some View {
        HStack(spacing: 5) {
            summary
            Spacer(minLength: 8)
        }
        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .overlay(alignment: .top) {
            Rectangle().fill(InkStyle.stroke).frame(height: 1)
        }
    }

    @ViewBuilder
    private var summary: some View {
        if !model.changes.isEmpty {
            let additions = model.changes.reduce(0) { $0 + $1.additions }
            let deletions = model.changes.reduce(0) { $0 + $1.deletions }
            // The device cuts a flooded status list at its cap, so the count is
            // the head of the list rather than the whole of it. Said here
            // because this number is the one that would otherwise be a claim
            // about the working tree that isn't true — and said with the real
            // total, since "first 5,000" and "first 5,000 of 41,900" are
            // different answers.
            Text(model.deviceListTotal.map {
                localized("first \(model.changes.count) of \($0) files")
            } ?? (model.changes.count == 1
                ? localized("\(model.changes.count) file")
                : localized("\(model.changes.count) files")))
                .foregroundStyle(.secondary)
            if additions > 0 { Text("+\(additions)").foregroundStyle(.green) }
            if deletions > 0 { Text("−\(deletions)").foregroundStyle(.red) }
        }
    }

    // MARK: Changes tab

    @ViewBuilder
    private var changesBody: some View {
        if model.isLoading {
            ProgressView()
                .controlSize(.small)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let problem = model.deviceProblem {
            // The device's own words. "No Changes" would be a different claim
            // from "that directory isn't a repository", and the pane must not
            // make the second look like the first.
            PaneEmptyState(
                localized("No Changes to Show"),
                icon: .serverStack,
                message: problem
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if model.changes.isEmpty {
            // Fill the pane (like the loading state) rather than sizing to the compact empty
            // view — otherwise the enclosing `VStack` shrinks to content height and the host
            // centers the whole pane instead of pinning the header to the top.
            PaneEmptyState(
                localized("No Changes"),
                icon: .checkCircle,
                message: localized("The working tree is clean.")
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            changeList
        }
    }

    private var changeList: some View {
        // A native `List` with a `selection:` binding. Selection drives "open the diff", which is what lets each row
        // be `.draggable` at the same time: a SwiftUI tap gesture would strangle the drag,
        // but List's AppKit-level selection coexists with it. The Set binding gives ⌘- and
        // ⇧-click multi-selection for free.
        List(model.changes, selection: $selection) { change in
            GitChangeRow(
                change: change,
                fileURL: fileURL(for: change),
                font: settings.interfaceFont,
                chrome: chrome,
                // The lone last-opened row stays grey after its overlay closes; a live
                // multi-selection takes over the moment one exists.
                isSelected: selection.contains(change.path)
                    || (selection.isEmpty && lastOpenedPath == change.path),
                // Discard writes to the checkout, which a device's file plane
                // does not do. The button is absent there rather than inert.
                onDiscard: device == nil ? { pendingDiscard = [change] } : nil
            )
            .contextMenu { contextMenu(for: change) }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .environment(\.defaultMinListRowHeight, 1)
        // ← / → walk the open diff from here too — the list usually holds focus
        // (↑ ↓ walk via selection), so the overlay's own keys alone wouldn't fire.
        .onKeyPress(.leftArrow) { walkOverlay(-1) }
        .onKeyPress(.rightArrow) { walkOverlay(+1) }
    }

    private func walkOverlay(_ delta: Int) -> KeyPress.Result {
        guard let next = detail.diff?.neighbor(delta) else { return .ignored }
        detail.show(next)
        return .handled
    }

    /// The row's menu acts on the whole selection when the clicked row is part of it,
    /// and on just that row otherwise — GitHub Desktop's rule.
    @ViewBuilder
    private func contextMenu(for change: GitChange) -> some View {
        let targets = targets(for: change)
        let fileExtension = (change.path as NSString).pathExtension.lowercased()
        if targets.count == 1 {
            // Opening in the editor and revealing in the Finder are both about a
            // file on *this* Mac; for a device checkout the path names a file
            // this machine does not have.
            if device == nil {
                Button(localized("Open in Editor")) { openInEditor(change) }
                Button(localized("Reveal in Finder")) { revealInFinder(change) }
                Divider()
                Button(localized("Copy Path")) { copyPath(change) }
            }
            Button(localized("Copy Relative Path")) { copyToPasteboard(change.path) }
            Button(localized("Copy Diff")) { copyDiff(targets) }
            // GitHub Desktop's two ignore actions, verbatim — the by-extension form is
            // what clears a build-products flood one file type at a time.
            if change.isUntracked, device == nil {
                Divider()
                Button(localized("Ignore File (Add to .gitignore)")) { addToGitignore(paths: [change.path]) }
                if !fileExtension.isEmpty {
                    Button(localized("Ignore All .\(fileExtension) Files (Add to .gitignore)")) {
                        addRawPatternToGitignore("*." + fileExtension)
                    }
                }
            }
            if device == nil {
                Divider()
                Button(localized("Discard Changes…"), role: .destructive) { pendingDiscard = targets }
            }
        } else {
            Button(localized("Copy Paths")) {
                copyToPasteboard(targets.map { fileURL(for: $0).path }.joined(separator: "\n"))
            }
            Button(localized("Copy Relative Paths")) {
                copyToPasteboard(targets.map(\.path).joined(separator: "\n"))
            }
            Button(localized("Copy Diff")) { copyDiff(targets) }
            // GitHub Desktop acts on the whole selection here too.
            let untracked = targets.filter(\.isUntracked)
            if !untracked.isEmpty, device == nil {
                Divider()
                Button(localized("Ignore \(untracked.count) Selected Files (Add to .gitignore)")) {
                    addToGitignore(paths: untracked.map(\.path))
                }
            }
            if device == nil {
                Divider()
                Button(localized("Discard \(targets.count) Files…"), role: .destructive) { pendingDiscard = targets }
            }
        }
    }

    private func targets(for change: GitChange) -> [GitChange] {
        guard selection.contains(change.path), selection.count > 1 else { return [change] }
        return model.changes.filter { selection.contains($0.path) }
    }

    /// Appends a pattern exactly as given (`*.o`) — GitHub Desktop's by-extension form.
    private func addRawPatternToGitignore(_ pattern: String) {
        Task {
            let succeeded = await GitService.appendToGitignore([pattern], in: repoRoot)
            if !succeeded {
                gitignoreErrorMessage =
                    localized("Termio could not append to the repository’s .gitignore. Check its permissions and try again.")
            }
            await model.load()
        }
    }

    /// Escapes each repo-relative path into a literal rooted pattern before appending —
    /// a name containing `*`/`?`/`[` or trailing spaces must ignore exactly itself.
    private func addToGitignore(paths: [String]) {
        let encoded = paths.map { GitService.gitignorePattern(for: $0) }
        guard encoded.allSatisfy({ $0 != nil }) else {
            gitignoreErrorMessage =
                localized("Git ignore patterns cannot represent a filename containing a line break.")
            return
        }
        let patterns = encoded.compactMap { $0 }
        guard !patterns.isEmpty else { return }
        Task {
            let succeeded = await GitService.appendToGitignore(patterns, in: repoRoot)
            if !succeeded {
                gitignoreErrorMessage =
                    localized("Termio could not append to the repository’s .gitignore. Check its permissions and try again.")
            }
            await model.load()
        }
    }

    private func open(_ change: GitChange) {
        // An image/SVG/PDF has no meaningful text diff, so show the file itself in the preview
        // overlay. A deleted file is gone from disk, so fall back to the diff (its empty result
        // is the honest one). The store's overlay didSets keep the two mutually exclusive.
        let url = fileURL(for: change)
        if FileActivation.previewsRatherThanDiff(url), FileManager.default.fileExists(atPath: url.path) {
            detail.openFile(url)
        } else {
            detail.show(GitDiffRequest(
                repoRoot: repoRoot, device: device, change: change, siblings: model.changes))
        }
    }

    // MARK: Row actions

    /// Opens the file's editable buffer over the terminal (distinct from clicking the
    /// row, which shows its read-only diff).
    private func openInEditor(_ change: GitChange) {
        detail.openFile(fileURL(for: change))
    }

    private func revealInFinder(_ change: GitChange) {
        NSWorkspace.shared.activateFileViewerSelecting([fileURL(for: change)])
    }

    private func copyPath(_ change: GitChange) {
        copyToPasteboard(fileURL(for: change).path)
    }

    /// Puts the raw unified diff of every target on the pasteboard — ready to paste into
    /// an agent prompt ("fix this") or `git apply`. Order matches the list.
    private func copyDiff(_ changes: [GitChange]) {
        Task {
            var parts: [String] = []
            for change in changes {
                parts.append(await DiffSource.text(
                    for: change, in: repoRoot, device: device))
            }
            copyToPasteboard(parts.joined())
        }
    }

    private func copyToPasteboard(_ string: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(string, forType: .string)
    }

    /// Runs the confirmed discard off the main thread, closes the diff overlay if it was
    /// showing one of the discarded files, then reloads so the rows drop out of the list.
    private func performDiscard(_ changes: [GitChange]) {
        pendingDiscard = nil
        Task {
            await GitService.discard(changes, in: repoRoot)
            if let open = detail.diff, changes.contains(where: { $0.path == open.change.path }) {
                detail.show(nil)
            }
            selection.removeAll()
            await model.load()
        }
    }

    /// The alert body: one file is named outright; a batch is enumerated up to ten
    /// names before collapsing to a count (GitHub Desktop's cap).
    private func discardMessage(_ changes: [GitChange]) -> String {
        if changes.count == 1, let only = changes.first {
            return localized("All changes to “\(only.name)” will be lost. This cannot be undone.")
        }
        let listed = changes.prefix(10).map(\.name).joined(separator: "\n")
        let more = changes.count > 10 ? localized("\n…and \(changes.count - 10) more") : ""
        return localized("All changes to these \(changes.count) files will be lost. This cannot be undone.\n\n\(listed)\(more)")
    }

    private var discardAlertPresented: Binding<Bool> {
        Binding(get: { pendingDiscard != nil }, set: { if !$0 { pendingDiscard = nil } })
    }

    private var gitignoreErrorPresented: Binding<Bool> {
        Binding(
            get: { gitignoreErrorMessage != nil },
            set: { if !$0 { gitignoreErrorMessage = nil } }
        )
    }

    /// The absolute on-disk URL for a change — `git status` paths are repo-relative.
    private func fileURL(for change: GitChange) -> URL {
        URL(fileURLWithPath: repoRoot).appendingPathComponent(change.path)
    }
}

/// A single row in the changes list: a colored status letter, the file name with its
/// directory dimmed beside it (the path shrinks first; the name survives narrow widths),
/// and right-aligned `+adds −dels` — or a `binary` tag when line counts would lie — plus
/// a small dot when the change is fully staged. `.draggable` out as the file's URL.
/// Opening is the List's own `selection:` binding, not a tap gesture, which is what keeps
/// the drag immediate; the discard control is a `Button`, so it acts without triggering
/// the row's open-diff selection.
private struct GitChangeRow: View {
    let change: GitChange
    let fileURL: URL
    let font: Font
    let chrome: ChromeTheme?
    let isSelected: Bool
    /// Fires the discard confirmation for this row (owned by `GitChangesView`).
    /// `nil` where discarding is not on offer — a checkout on another machine,
    /// whose file plane reads and does not write.
    let onDiscard: (() -> Void)?

    @State private var isHovering = false

    var body: some View {
        HStack(spacing: 8) {
            Text(change.status.letter)
                .font(.system(size: 11, weight: .bold, design: .monospaced))
                .foregroundStyle(change.status.tint)
                .frame(width: 14)
            Text(change.name)
                .font(font)
                .lineLimit(1)
                .truncationMode(.middle)
                .layoutPriority(1)
                .foregroundStyle(change.status == .deleted ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary))
            if !change.directory.isEmpty {
                Text(change.directory)
                    .font(font)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(.tertiary)
            }
            Spacer(minLength: 6)
            // On hover the trailing counts give way to a single discard button — the
            // one destructive action worth a one-click affordance (everything else lives
            // in the right-click menu). The counts return when the pointer leaves.
            if isHovering, let onDiscard {
                Button(action: onDiscard) {
                    Image(systemName: "arrow.uturn.backward")
                        .font(.system(size: 11, weight: .medium))
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help(localized("Discard Changes…"))
            } else {
                HStack(spacing: 5) {
                    if change.isBinary {
                        Text(localized("binary")).foregroundStyle(.secondary)
                    } else {
                        if change.additions > 0 { Text("+\(change.additions)").foregroundStyle(.green) }
                        if change.deletions > 0 { Text("−\(change.deletions)").foregroundStyle(.red) }
                    }
                    if change.isStaged {
                        Circle()
                            .fill(.green)
                            .frame(width: 5, height: 5)
                            .help(localized("Staged — the next git commit takes this file"))
                    }
                }
                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                .opacity(0.85)
                // Counts never wrap or compress — when the row runs out of width the
                // dimmed directory is the one flexible element that gives way.
                .fixedSize()
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .background(OutlineViewFixups())
        .draggable(fileURL)
        .listRowInsets(EdgeInsets())
        .listRowSeparator(.hidden)
        .listRowBackground(
            SidebarRowHighlight(isSelected: isSelected, isHovering: isHovering, chrome: chrome)
                .animation(.easeInOut(duration: 0.12), value: isSelected)
                .animation(.easeInOut(duration: 0.12), value: isHovering)
        )
        .onHover { isHovering = $0 }
        .help(change.originalPath.map { "\($0) → \(change.path)" } ?? change.path)
    }
}

/// Where a Changes tab opens its diffs and files, in place of the panel's one
/// shared detail. Absent from the environment, the git views use the store's.
struct GitDetail {
    /// Whether the tab's card is on screen; a hidden tab stops watching.
    var isVisible: Bool
    var diff: GitDiffRequest?
    var file: URL?
    var setDiff: (GitDiffRequest?) -> Void
    var openFile: (URL) -> Void
}

private struct GitDetailKey: EnvironmentKey {
    nonisolated(unsafe) static let defaultValue: GitDetail? = nil
}

extension EnvironmentValues {
    var gitDetail: GitDetail? {
        get { self[GitDetailKey.self] }
        set { self[GitDetailKey.self] = newValue }
    }
}

/// The detail a git view reads and writes: its tab's, or the panel's in the store.
@MainActor
struct GitDetailRoute {
    let store: TermioStore
    let tile: GitDetail?

    var diff: GitDiffRequest? { tile.map(\.diff) ?? store.openDiff }
    var file: URL? { tile.map(\.file) ?? store.openFileURL }

    func show(_ request: GitDiffRequest?) {
        if let tile { tile.setDiff(request) } else { store.openDiff = request }
    }

    func openFile(_ url: URL) {
        if let tile { tile.openFile(url) } else { store.openFileInEditor(url) }
    }

    /// Hands the open working-tree diff the list's current rows, so ← / → walks them.
    func refreshSiblings(_ siblings: [GitChange]) {
        guard let tile else { return store.refreshOpenDiffSiblings(siblings) }
        guard var request = tile.diff, request.commit == nil, request.siblings != siblings else { return }
        request.siblings = siblings
        tile.setDiff(request)
    }
}
