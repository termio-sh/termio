import AppKit
import Foundation
import SwiftUI

/// How the panes move when a split, a close, a zoom or an ungroup changes the layout. Rex animates
/// these on one setting with its sidebar; termio puts them on the sidebar slide's own curve, so a
/// card that moves always moves the same way.
///
/// Only boxes move. Each terminal keeps its grid while its card travels (clipped, never reflowed):
/// a viewport that changes without a drag waits out a debounce, and `withPaneMotion` declares the
/// final one as the motion lands. One resize per change, never one per frame.
enum PaneMotion {
    static let duration: TimeInterval = 0.25
    // Ease-out, not ease-in-out: the cards answer on the first frame and settle at the end.
    // Ease-in-out held still for its first frames, which read as a slow, late response.
    static let curve = (x1: 0.23, y1: 1.0, x2: 0.32, y2: 1.0)

    /// Current animation style mirrored from `AppSettings.animationStyle`.
    @MainActor static var style: AnimationStyle = .snappy

    /// Effective style, honouring macOS Reduce Motion.
    @MainActor static var effectiveStyle: AnimationStyle {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? .off : style
    }

    /// `nil` when Off or under Reduce Motion: the layout changes in one frame.
    @MainActor static var animation: Animation? {
        switch effectiveStyle {
        case .snappy:
            return .timingCurve(curve.x1, curve.y1, curve.x2, curve.y2, duration: duration)
        case .natural:
            return .spring(duration: 0.36, bounce: 0.16)
        case .off:
            return nil
        }
    }

    /// AppKit timing parameters for the sidebar collapse/expand slide, or `nil` when Off.
    @MainActor static var sidebarTiming: (duration: TimeInterval, curve: (x1: Double, y1: Double, x2: Double, y2: Double))? {
        switch effectiveStyle {
        case .snappy:
            return (duration, curve)
        case .natural:
            return (0.34, (x1: 0.22, y1: 1.12, x2: 0.36, y2: 1.0))
        case .off:
            return nil
        }
    }

    /// Reflow curve for dragged sidebar rows and horizontal tabs.
    @MainActor static var reflow: Animation? {
        switch effectiveStyle {
        case .snappy:
            return .smooth(duration: 0.2)
        case .natural:
            return .spring(duration: 0.28, bounce: 0.16)
        case .off:
            return nil
        }
    }

    /// Drop-slot highlight glide during pane and sidebar drags.
    @MainActor static var dropSlot: Animation? {
        switch effectiveStyle {
        case .snappy:
            return .timingCurve(0.2, 0.9, 0.3, 1.0, duration: 0.16)
        case .natural:
            return .spring(duration: 0.22, bounce: 0.15)
        case .off:
            return nil
        }
    }

    /// Motions still moving: pane changes and the sidebar slide, which can overlap. Only the last
    /// to land declares the sizes. The stream view reports its viewport from its moving frame, so a
    /// flush while another motion still runs would declare a size from mid-flight.
    @MainActor private static var inFlight = 0

    @MainActor static var isActive: Bool { inFlight > 0 }

    @MainActor static func begin() { inFlight += 1 }

    /// Ends one motion. Every `begin` needs exactly one `end`.
    @MainActor static func end(flush: () -> Void) {
        inFlight = max(0, inFlight - 1)
        if inFlight == 0 { flush() }
    }
}

/// Split-pane actions. The groups themselves live on the store as `splitGroups`
/// and the on-screen layout is the derived `splitRoot` (see `TermioStore.swift`);
/// everything here is a small, pure-tree mutation plus the session bookkeeping
/// around it.
extension TermioStore {
    /// The sessions the terminal area is showing right now: the selected
    /// session's group, or just the selected session when it is ungrouped.
    /// `TerminalPane` mounts and reveals exactly these.
    var visiblePaneIDs: [Session.ID] {
        if let root = splitRoot { return root.leafIDs }
        return selectedSessionID.map { [$0] } ?? []
    }

    /// Whether a session has a screen in front of it right now — the same fact
    /// `ManagedTerminalSurface` reports to the daemon as it appears and
    /// disappears, asked at the one moment there is no pane to ask: while the
    /// surface is being made. Zoom is the only thing `visiblePaneIDs` does not
    /// already answer, because a zoomed pane hides its own siblings.
    func isPaneOnScreen(_ id: Session.ID) -> Bool {
        guard visiblePaneIDs.contains(id) else { return false }
        return !isPaneZoomed || selectedSessionID == id
    }

    /// Runs a layout change as one pane motion, then declares each pane's landed size at once
    /// instead of after the debounce.
    @discardableResult
    func withPaneMotion<Result>(_ change: () -> Result) -> Result {
        guard let animation = PaneMotion.animation else { return change() }
        PaneMotion.begin()
        return withAnimation(animation, completionCriteria: .logicallyComplete, change) { [weak self] in
            // Next turn, once SwiftUI has laid the panes out at their final size.
            DispatchQueue.main.async { PaneMotion.end { self?.flushViewports() } }
        }
    }

    /// The group `id` belongs to, as an index into `splitGroups` — a session is
    /// in at most one group, so the first hit is the only one.
    private func groupIndex(containing id: Session.ID) -> Int? {
        splitGroups.firstIndex { $0.contains(id) }
    }

    /// Whether `a` and `b` are already in one split group, where "Group with" has nothing to do.
    func sharesSplitGroup(_ a: Session.ID, _ b: Session.ID) -> Bool {
        guard let group = groupIndex(containing: a) else { return false }
        return group == groupIndex(containing: b)
    }

    /// Splits the focused pane, putting a fresh plain terminal (in the focused
    /// session's project) in the new half. A plain shell — not a second copy of
    /// the agent — because the dominant reason to split is a companion terminal
    /// beside a working agent, and silently auto-launching another agent
    /// instance is a side effect ⌘D shouldn't have; an agent can still be put
    /// there by splitting from it or grouping it later.
    ///
    /// `slot` is which half the new pane takes: `.second` is Split Right / Split
    /// Down, `.first` is Split Left / Split Up. Either way the new pane takes
    /// focus — the direction says where the pane lands, not where attention goes.
    func splitSelectedPane(_ direction: SplitDirection, slot: SplitSlot = .second) {
        withPaneMotion {
            guard let focusedID = selectedSessionID, let home = locate(focusedID) else { return }

            let siblings = roster(at: home)
            let terminalCount = siblings.filter { $0.agent == .terminal }.count
            var newSession = Session(title: "Terminal \(terminalCount + 1)")
            // The companion shell lands where the focused session's shell *is*: a pane split off one sitting in `packages/web` opens in
            // `packages/web`, so the split costs no `cd` (#497). Ghostty states the
            // same rule as `split-inherit-working-directory`, on by default.
            newSession.spawnDirectory = liveWorkingDirectory(for: focusedID)
            // …and "where it works" includes *which machine*. Splitting a session
            // that runs on another device must not silently hand back a shell on
            // this Mac: the pane sits beside its origin and reads as the same
            // place, so it has to be the same place.
            newSession.inheritDevice(from: session(focusedID))
            // The directory rule holds over there too. `inheritDevice` carried the
            // directory the origin was *started* in; the daemon on that box says
            // where its shell has since walked to.
            if let remote = remoteWorkingDirectory(for: focusedID) {
                newSession.termiodRemoteCwd = remote
            }
            // Beside the session it splits, not at the end of the project — the
            // sidebar then reads the split group as adjacent rows, which is what lets
            // it draw the VS Code-style ┌/└ group bracket (see `splitLinkMarks`). The
            // row order follows the layout, so a leading split lists above its origin.
            let sessionIndex = home.sessionIndex
            insertSession(newSession, at: home.atSession(slot == .first ? sessionIndex : sessionIndex + 1))

            if let group = groupIndex(containing: focusedID) {
                splitGroups[group] = balancedIfEnabled(
                    splitGroups[group].splitting(leaf: focusedID, direction: direction, adding: newSession.id, slot: slot))
            } else {
                splitGroups.append(.split(SplitBranch(
                    direction: direction, ratio: 0.5,
                    first: .leaf(slot == .first ? newSession.id : focusedID),
                    second: .leaf(slot == .first ? focusedID : newSession.id))))
            }
            // The new pane takes focus; it is a member of the (possibly new) group,
            // so the derived `splitRoot` keeps showing this layout.
            selectedSessionID = newSession.id
            isPaneZoomed = false
        }
    }

    /// Adds a session to a project and drops it in **beside** a visible pane as a
    /// split, instead of replacing the view the way `addSession` does. This is the
    /// path the CLI / an agent spawning a sibling takes (`termio tab spawn`):
    /// there the whole point is to *see* the new agent next to the one you were
    /// watching, not to have it hijack the terminal area and push its predecessor
    /// off to a sidebar row.
    ///
    /// The anchor is the caller's own pane when one is passed (a CLI spawn from a
    /// sibling agent lands beside that agent, wherever the user is looking), else
    /// the pane you're looking at when it belongs to this project, else the
    /// project's last session (a cross-project selection is ignored, so a
    /// background agent's sibling never gets dragged into another project's group).
    /// A lone anchor opens side by side; further spawns land on the *far side*
    /// of the anchor's divider, stacked on the cross axis — the anchor (the
    /// agent you're watching) keeps its full pane and its companions tile up
    /// opposite it, instead of the anchor being carved smaller on every spawn.
    /// With no pane to anchor to (an empty project) it falls back to a plain
    /// `addSession`.
    ///
    /// With `takeFocus` false the selection stays where the user put it: the new
    /// pane is mounted invisibly instead (see `activateInBackground`), so its
    /// surface still attaches and can take a queued prompt.
    ///
    /// `direction` and `ratio` are the caller's placement request (`spawn
    /// --direction down --ratio 0.25`): a direction splits the anchor's own
    /// pane on that axis instead of taking the opposite-stack rule, and a
    /// ratio is the new pane's share of the split — stated, so it pins the
    /// divider against later equalization. Both absent means the automatic
    /// placement above, with the group re-equalized after the insert.
    @discardableResult
    func addSplitSession(
        in scope: ControlScope, agent: AgentPreset = .terminal,
        anchor: Session.ID? = nil, takeFocus: Bool = true,
        direction: SplitDirection? = nil, ratio: Double? = nil
    ) -> Session.ID? {
        withPaneMotion {
            addSplitSessionNow(in: scope, agent: agent, anchor: anchor, takeFocus: takeFocus,
                               direction: direction, ratio: ratio)
        }
    }

    private func addSplitSessionNow(
        in scope: ControlScope, agent: AgentPreset, anchor: Session.ID?, takeFocus: Bool,
        direction: SplitDirection?, ratio: Double?
    ) -> Session.ID? {
        // An agent starts inside a project, never loose: loose rows run at
        // `$HOME`, where an agent can read and write `~/.ssh`.
        guard scope.project != nil || agent == .terminal else { return nil }
        let inScope = Set(scope.sessions.map(\.id))
        let anchorID = anchor.flatMap { inScope.contains($0) ? $0 : nil }
            ?? selectedSessionID.flatMap { inScope.contains($0) ? $0 : nil }
            ?? scope.sessions.last?.id

        guard let anchorID, let anchorHome = locate(anchorID) else {
            // Nothing to split against. A project still takes a normal add; a
            // loose scope with no rows left falls back to a scratch shell.
            guard let project = scope.project else {
                addScratchSession()
                return selectedSessionID
            }
            return addSession(to: project.id, agent: agent, takeFocus: takeFocus)
        }

        let title = agent == .terminal
            ? "Terminal \(scope.sessions.filter { $0.agent == .terminal }.count + 1)"
            : agent.displayName
        var newSession = Session(title: title, agent: agent)
        // A *shell* follows the anchor down to wherever it has `cd`'d, the
        // way ⌘D does. An agent does not: where an agent is turned loose is a
        // decision about what it may read and write, and it is made by the
        // project, never by wherever a neighbouring shell wandered.
        if agent == .terminal {
            newSession.spawnDirectory = liveWorkingDirectory(for: anchorID)
        }
        // And the anchor's device, for the same reason: a split of a session on
        // another machine stays on that machine.
        newSession.inheritDevice(from: session(anchorID))
        if agent == .terminal, let remote = remoteWorkingDirectory(for: anchorID) {
            newSession.termiodRemoteCwd = remote
        }
        // Adjacent to the anchor, so the sidebar reads the group as neighbouring
        // rows and draws its ┌/└ bracket (see `splitLinkMarks`).
        insertSession(newSession, at: anchorHome.atSession(anchorHome.sessionIndex + 1))

        // A lone anchor opens side by side; an anchor that already has a
        // neighbour keeps its full pane, with the newcomer stacked into the
        // opposite side of its divider (see `splitting(oppositeLeaf:adding:)`).
        // An explicit direction overrides the stack rule — the caller said
        // where the pane goes relative to itself, so its own leaf splits.
        if let group = groupIndex(containing: anchorID) {
            if let direction {
                splitGroups[group] = splitGroups[group]
                    .splitting(leaf: anchorID, direction: direction, adding: newSession.id,
                               newShare: ratio)
            } else if splitGroups[group].branchDirection(childLeaf: anchorID) != nil {
                splitGroups[group] = splitGroups[group]
                    .splitting(oppositeLeaf: anchorID, adding: newSession.id, newShare: ratio)
            } else {
                splitGroups[group] = splitGroups[group]
                    .splitting(leaf: anchorID, direction: .horizontal, adding: newSession.id,
                               newShare: ratio)
            }
            splitGroups[group] = balancedIfEnabled(splitGroups[group])
        } else {
            splitGroups.append(.split(SplitBranch(direction: direction ?? .horizontal,
                                                  adding: .leaf(newSession.id), at: .second,
                                                  share: ratio, to: .leaf(anchorID))))
        }
        if takeFocus {
            selectedSessionID = newSession.id
            isPaneZoomed = false
        } else {
            activateInBackground(newSession.id)
        }
        return newSession.id
    }

    /// The `kind` tab that `anchorID` would open: the one in its group for the same
    /// folder, or for the Simulator, which there is one of per Mac, the one anywhere.
    func openToolTab(_ kind: ToolKind, for anchorID: Session.ID) -> Session.ID? {
        if session(anchorID)?.tool == kind { return anchorID }
        guard kind.readsFolder else {
            return allSessions.first { $0.tool == kind }?.id
        }
        guard let group = groupIndex(containing: anchorID) else { return nil }
        let place = checkout(forSession: anchorID)
        return splitGroups[group].leafIDs.first { id in
            session(id)?.tool == kind && checkout(forSession: id) == place
        }
    }

    /// Opens a new tool tab to the right of `anchorID`; every call opens one more. The
    /// Simulator is the exception: there is one device, so the tab already open comes
    /// forward. A tool that reads a folder takes the anchor's checkout: the same project
    /// slot, the folder its shell is in, and its machine.
    @discardableResult
    func openTool(_ kind: ToolKind, beside anchorID: Session.ID) -> Session.ID? {
        guard let anchor = session(anchorID), let home = locate(anchorID) else { return nil }
        if !kind.readsFolder, let existing = openToolTab(kind, for: anchorID) {
            selectedSessionID = existing
            isPaneZoomed = false
            return existing
        }
        var tool = Session(title: kind.title)
        tool.tool = kind
        if kind.readsFolder {
            let place = checkout(forSession: anchorID)
            tool.inheritDevice(from: anchor)
            // A plain `ssh` terminal names its machine here, not in the device fields.
            tool.sshHost = anchor.sshHost
            if anchor.isTool {
                tool.spawnDirectory = anchor.spawnDirectory
            } else {
                // The root `openToolTab` matches on, so the next toggle finds this tab.
                tool.spawnDirectory = place?.localRoot ?? liveWorkingDirectory(for: anchorID)
                if let place, place.isOnAnotherDevice, let root = place.root { tool.termiodRemoteCwd = root }
            }
        }
        insertSession(tool, at: home.atSession(home.sessionIndex + 1))
        if let group = groupIndex(containing: anchorID) {
            splitGroups[group] = balancedIfEnabled(
                splitGroups[group].splitting(leaf: anchorID, direction: .horizontal, adding: tool.id, slot: .second))
        } else {
            splitGroups.append(.split(SplitBranch(
                direction: .horizontal, ratio: 0.5,
                first: .leaf(anchorID), second: .leaf(tool.id))))
        }
        selectedSessionID = tool.id
        isPaneZoomed = false
        return tool.id
    }

    /// Opens the first-run walkthrough beside the selected tab, or selects it where it
    /// is already open. With no tab at all it starts a terminal first, so the
    /// walkthrough always has a shell beside it.
    func openSetup() {
        if let existing = allSessions.first(where: { $0.tool == .setup }) {
            selectedSessionID = existing.id
            isPaneZoomed = false
            return
        }
        if selectedSessionID == nil { addTerminalHere() }
        guard let anchor = selectedSessionID else {
            Log.app.error("setup walkthrough not opened: no tab to open it beside")
            return
        }
        // The stored step is also the mark of an open walkthrough, which brings it
        // back at the next launch until it is finished.
        if UserDefaults.standard.string(forKey: SetupStep.storageKey) == nil {
            UserDefaults.standard.set(SetupStep.welcome.rawValue, forKey: SetupStep.storageKey)
        }
        settings.setupFinished = false
        openTool(.setup, beside: anchor)
    }

    /// Done, Skip, or closing the tab any other way: the walkthrough is over. It
    /// opens again only from the command palette, and then from its first step.
    func setupDidClose() {
        settings.setupFinished = true
        UserDefaults.standard.removeObject(forKey: SetupStep.storageKey)
    }

    /// Closes the `kind` tab that `id` would open (`openToolTab`), or opens one.
    func toggleTool(_ kind: ToolKind, from id: Session.ID) {
        if let existing = openToolTab(kind, for: id) { return closeSession(existing) }
        openTool(kind, beside: id)
    }

    // MARK: - Type switching (联合 ⇄ 独立)

    /// Whether `id` is currently part of a split group (联合) rather than a
    /// standalone session (独立). Drives which switch action the sidebar offers.
    func isInSplitGroup(_ id: Session.ID) -> Bool {
        groupIndex(containing: id) != nil
    }

    /// The sessions `id` can be grouped *with* — same roster, and not
    /// already grouped with `id`.
    func groupableTargets(for id: Session.ID) -> [Session] {
        guard let home = locate(id) else { return [] }
        let myGroup = groupIndex(containing: id)
        return roster(at: home).filter { other in
            other.id != id
                && !(myGroup != nil && groupIndex(containing: other.id) == myGroup)
        }
    }

    /// Pulls a pane out of its split group into a standalone session — the
    /// sidebar's "Ungroup" (联合 → 独立). The session itself is untouched (its shell
    /// keeps running, its surface stays cached); it just leaves the tree, the
    /// group dissolves when a lone pane is left, and the selection *follows* the
    /// detached pane so you see it come up on its own (the difference from
    /// `ungroupSelectedPane`, which hands focus to the neighbour it leaves behind).
    func detachFromSplit(_ id: Session.ID) {
        guard let group = groupIndex(containing: id) else { return }
        setGroup(at: group, to: splitGroups[group].removing(leaf: id))
        gatherSplitRuns()
        selectedSessionID = id
        isPaneZoomed = false
    }

    /// Groups an existing `moved` session in beside `anchor` (独立 → 联合) — VS
    /// Code's drag-a-tab-into-a-pane / "Move to Group". Unlike `splitSelectedPane`
    /// this reuses a session already in the sidebar instead of spawning a fresh
    /// one, so it's how two scattered sessions become one combined split.
    ///
    /// `moved` is first detached from any prior group (a session is a leaf in at
    /// most one tree, so it can never appear twice), then spliced beside the
    /// anchor with the axis alternated across the anchor's current one — the same
    /// tiling-WM rule `addSplitSession` uses. Finally the sidebar rows are
    /// reordered so the group reads as an adjacent run, which is what lets
    /// `splitLinkMarks` draw its bracket over them.
    ///
    /// `slot` is the side of the anchor it joins on: `.first` above it in the sidebar
    /// (and before it in the layout), `.second` below. A sidebar drag joins on the side
    /// it came from; the menu has no side to read, so it joins below.
    func groupSession(_ moved: Session.ID, with anchor: Session.ID, slot: SplitSlot = .second) {
        guard canGroup(moved, with: anchor) else { return }
        // Already sharing the anchor's group — nothing to switch.
        if let anchorGroup = groupIndex(containing: anchor),
           groupIndex(containing: moved) == anchorGroup { return }
        // No zone: the axis alternates across the anchor's current one.
        splice(moved, beside: anchor, direction: nil, slot: slot)
    }

    /// Whether `moved` may be grouped in beside `anchor`: same roster — the same rule `groupableTargets` filters the menu with, exposed so
    /// a drag can light its drop cue only where a release would actually land.
    func canGroup(_ moved: Session.ID, with anchor: Session.ID) -> Bool {
        guard moved != anchor,
              let anchorHome = locate(anchor), let movedHome = locate(moved),
              anchorHome.sharesRoster(with: movedHome)
        else { return false }
        return true
    }

    /// The session a drag is carrying, read off the drag pasteboard and cached in
    /// `draggingSessionID` for the rest of the drag.
    ///
    /// `DropInfo`'s own item providers cannot answer this: SwiftUI rebuilds them on
    /// the receiving side into `public.url` plus plain text, so a private type
    /// registered at the source never survives the trip — and loading the text back
    /// is async, while a drop delegate has to answer with the pointer still moving.
    /// The drag pasteboard holds the same payload, synchronously.
    ///
    /// Called only from the drop delegates' per-entry hooks (`validateDrop`,
    /// `dropEntered`, `performDrop`); `dropUpdated` fires at pointer rate and reads
    /// `draggingSessionID` instead. `NSPasteboard(name:)` is a round trip to the
    /// pasteboard server, and a drag cannot change what it carries between two
    /// pointer moves.
    @discardableResult
    func resolveDraggedSession() -> Session.ID? {
        let carried = NSPasteboard(name: .drag).string(forType: .string)
            .flatMap { Self.sessionID(fromLink: $0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        // A drag that carries no session link clears the cue as much as one that
        // does: dragging a file in after dragging a row out must not inherit the
        // row's lift.
        if draggingSessionID != carried { draggingSessionID = carried }
        return carried
    }

    /// Lands a session dragged out of the sidebar on the `zone` half of a visible
    /// pane: the drag counterpart of "Group with", and the reason the pane area
    /// accepts a row at all. A session already grouped with the target is only
    /// being rearranged, so it takes `dropPane`'s path — one gesture, whichever
    /// side of that line the dragged row happens to be on.
    ///
    /// Edge zones only: the pointer resolves a side through `PaneDropZone.edge`,
    /// which has no center. `.center` still reaches here from a pane-rearrange
    /// drag, where it means swap, so it is refused rather than guessed at.
    func dropSession(_ moved: Session.ID, onto target: Session.ID, zone: PaneDropZone) {
        guard let direction = zone.splitDirection, canGroup(moved, with: target) else { return }
        let movedGroup = groupIndex(containing: moved)
        if movedGroup != nil, movedGroup == groupIndex(containing: target) {
            return dropPane(moved, onto: target, zone: zone)
        }
        splice(moved, beside: target, direction: direction, slot: zone.slot)
    }

    /// Moves `moved` in beside `anchor` as a new branch. `direction` nil
    /// alternates the axis across the anchor's current one; a lone anchor (no
    /// branch yet) opens side by side either way.
    private func splice(_ moved: Session.ID, beside anchor: Session.ID,
                        direction: SplitDirection?, slot: SplitSlot) {
        // 1. Detach `moved` from any prior group, keeping the "one leaf, one tree"
        //    invariant. This may dissolve that group and shift `splitGroups`
        //    indices, so the anchor's group is (re)resolved only afterwards.
        if let previous = groupIndex(containing: moved) {
            setGroup(at: previous, to: splitGroups[previous].removing(leaf: moved))
        }

        // 2. Splice beside the anchor.
        let anchorGroup = groupIndex(containing: anchor)
        let axis: SplitDirection
        if let direction {
            axis = direction
        } else if let group = anchorGroup,
                  let current = splitGroups[group].branchDirection(childLeaf: anchor) {
            axis = current == .horizontal ? .vertical : .horizontal
        } else {
            axis = .horizontal
        }
        if let group = anchorGroup {
            splitGroups[group] = balancedIfEnabled(
                splitGroups[group].splitting(leaf: anchor, direction: axis, adding: moved, slot: slot))
        } else {
            splitGroups.append(.split(SplitBranch(
                direction: axis, ratio: 0.5,
                first: .leaf(slot == .first ? moved : anchor),
                second: .leaf(slot == .first ? anchor : moved))))
        }

        // 3. Sit `moved`'s row beside the anchor's so the sidebar reads the group
        //    as a contiguous run (see `splitLinkMarks`), on the side the pane
        //    itself landed — the row order follows the layout.
        moveSessionRow(moved, besideAnchor: anchor, slot: slot)
        selectedSessionID = moved
        isPaneZoomed = false
    }

    /// Moves `moved`'s row next to the anchor's within their shared roster,
    /// keeping a split group's sidebar rows adjacent — above the anchor for a
    /// leading pane, below it otherwise. The anchor index is read *after* the
    /// removal so it stays valid regardless of which row came first.
    private func moveSessionRow(_ moved: Session.ID, besideAnchor anchor: Session.ID,
                                slot: SplitSlot) {
        guard let home = locate(moved) else { return }
        var sessions = roster(at: home)
        let row = sessions.remove(at: home.sessionIndex)
        let anchorIndex = sessions.firstIndex { $0.id == anchor } ?? sessions.count - 1
        sessions.insert(row, at: slot == .first ? anchorIndex : anchorIndex + 1)
        setRoster(sessions, at: home)
    }

    /// Ungroups the focused *pane* — the layout operation, not the session one.
    /// The session stays alive in the sidebar (its shell keeps running, its
    /// surface stays cached); it just leaves its group, and focus moves to its
    /// layout neighbour. Killing the session outright remains "Close Tab",
    /// which prunes the groups through `pruneSessionsFromSplit`.
    func ungroupSelectedPane() {
        withPaneMotion {
            guard let focusedID = selectedSessionID,
                  let group = groupIndex(containing: focusedID) else { return }
            let neighbor = neighborPane(of: focusedID, in: splitGroups[group])
            setGroup(at: group, to: splitGroups[group].removing(leaf: focusedID))
            gatherSplitRuns()
            if let neighbor { selectedSessionID = neighbor }
            isPaneZoomed = false
        }
    }

    /// Toggles zoom on the focused pane (⌘⇧↩) — maximise it to fill the terminal
    /// area, or restore the split. A no-op with no split on screen, matching
    /// tmux/iTerm2 where zoom only means something inside a group.
    func toggleSelectedPaneZoom() {
        withPaneMotion {
            guard splitRoot != nil else { return }
            isPaneZoomed.toggle()
        }
    }

    /// Lands a dragged pane on `target` (issue #183). An edge zone
    /// re-splits the target with the dragged pane on that side — the pane
    /// leaves its old slot first, its vacated space collapsing into the
    /// sibling exactly as if it had closed, so one gesture subsumes move +
    /// re-split + orientation. The center zone trades places, same as "Move
    /// Pane". Dropping a pane on itself, or across groups, is a no-op — the
    /// self-drop guard matters, because removing the pane and then missing
    /// the (gone) target would otherwise drop it from the tree entirely.
    func dropPane(_ source: Session.ID, onto target: Session.ID, zone: PaneDropZone) {
        withPaneMotion {
            guard source != target,
                  let group = groupIndex(containing: source),
                  group == groupIndex(containing: target) else { return }
            if let direction = zone.splitDirection {
                guard let vacated = splitGroups[group].removing(leaf: source) else { return }
                splitGroups[group] = balancedIfEnabled(
                    vacated.splitting(leaf: target, direction: direction, adding: source, slot: zone.slot))
            } else {
                splitGroups[group] = splitGroups[group].swapping(source, and: target)
            }
            selectedSessionID = source
            isPaneZoomed = false
        }
    }


    /// Moves pane focus directionally (⌥⌘ arrows), scored on the visible
    /// group's normalized geometry. No-op without splits or when nothing lies
    /// that way.
    func focusPane(_ direction: PaneFocusDirection) {
        guard let root = splitRoot, let focusedID = selectedSessionID,
              let target = root.pane(direction, of: focusedID) else { return }
        selectedSessionID = target
    }

    /// Live divider drag: writes the branch's clamped ratio into the visible
    /// group (dividers only exist on screen, so the branch is always there).
    func updateSplitRatio(branchID: UUID, ratio: Double) {
        guard let selected = selectedSessionID,
              let group = groupIndex(containing: selected) else { return }
        splitGroups[group] = splitGroups[group].updatingRatio(branchID: branchID, to: ratio)
    }

    /// Drops closed sessions out of every group — called by `closeSession` /
    /// `removeProject` so a killed session never leaves a dead pane behind.
    /// Returns the pane the selection should fall back to when the closed
    /// session was the focused pane (its layout neighbor), or `nil` when no
    /// group was involved.
    @discardableResult
    func pruneSessionsFromSplit(_ removed: Set<Session.ID>) -> Session.ID? {
        // When the focused pane is among the removed, hand the selection to the
        // *surviving* member of its group nearest its old visual slot (never to
        // another removed one — removal order must not matter).
        var preferred: Session.ID?
        if let focused = selectedSessionID, removed.contains(focused),
           let group = groupIndex(containing: focused) {
            let oldLeaves = splitGroups[group].leafIDs
            if let index = oldLeaves.firstIndex(of: focused) {
                let survivors = Set(oldLeaves.filter { !removed.contains($0) })
                preferred = oldLeaves[index...].dropFirst().first(where: survivors.contains)
                    ?? oldLeaves[..<index].reversed().first(where: survivors.contains)
            }
        }

        splitGroups = splitGroups.compactMap { group in
            guard group.leafIDs.contains(where: removed.contains) else { return group }
            var pruned: SplitNode? = group
            for id in removed { pruned = pruned?.removing(leaf: id) }
            // A group needs two panes to mean anything; a lone survivor is just
            // an ungrouped session again.
            if let pruned, case .split = pruned { return balancedIfEnabled(pruned) }
            return nil
        }
        if let preferred { selectedSessionID = preferred }
        return preferred
    }

    /// Restores the invariant every split group's sidebar bracket is drawn from:
    /// a group's rows are one adjacent run (see `splitLinkMarks`). Insertion keeps
    /// the run intact by construction, but a row can still be lifted out from
    /// under it — "Ungroup" leaves the detached row wedged between its former
    /// mates, and a drag can drop a stranger into the middle. The bracket then
    /// spans only the longest surviving run, so a three-pane group reads as a
    /// two-row bracket while three panes are on screen.
    func gatherSplitRuns() {
        let groups = splitGroups.map(\.leafIDs)
        func gather(_ sessions: [Session]) -> [Session]? {
            let rows = sessions.map(\.id)
            let gathered = gatheringSplitRuns(rows, groups: groups)
            guard gathered != rows else { return nil }
            let byID = Dictionary(sessions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            return gathered.compactMap { byID[$0] }
        }
        for index in projects.indices {
            if let gathered = gather(projects[index].sessions) { projects[index].sessions = gathered }
        }
        for index in workspaces.indices {
            if let gathered = gather(workspaces[index].looseSessions) { workspaces[index].looseSessions = gathered }
        }
    }

    /// Installs a mutated group, dissolving it when fewer than two panes remain
    /// (absence of a group *is* the single-pane state). Surviving groups come
    /// back equalized when Autobalance splits is on.
    private func setGroup(at index: Int, to tree: SplitNode?) {
        if let tree, case .split = tree {
            splitGroups[index] = balancedIfEnabled(tree)
        } else {
            splitGroups.remove(at: index)
        }
    }

    private func balancedIfEnabled(_ tree: SplitNode) -> SplitNode {
        settings.autobalanceSplits ? tree.equalized() : tree
    }

    /// The leaf adjacent to `id` in visual order — where focus lands when that
    /// pane goes away. Prefers the next pane, falls back to the previous one.
    private func neighborPane(of id: Session.ID, in root: SplitNode) -> Session.ID? {
        let leaves = root.leafIDs
        guard let index = leaves.firstIndex(of: id) else { return nil }
        if index + 1 < leaves.count { return leaves[index + 1] }
        return index > 0 ? leaves[index - 1] : nil
    }
}

/// Reorders one project's session rows so each split group's members sit
/// together. A run lands where its own first member already sat and its members
/// keep their relative order, so the gesture that broke the run is what moves:
/// a detached pane, or a stranger dragged into the middle, slides just below the
/// group it interrupted. Pure and idempotent — rows already in runs come back
/// untouched, which is what lets the store call it after every such mutation.
func gatheringSplitRuns(_ rows: [Session.ID], groups: [[Session.ID]]) -> [Session.ID] {
    var groupOf: [Session.ID: Int] = [:]
    for (index, members) in groups.enumerated() {
        for id in members { groupOf[id] = index }
    }
    guard rows.contains(where: { groupOf[$0] != nil }) else { return rows }

    // Row order, not tree order: the sidebar's own order is what the user
    // arranged, and gathering must not silently re-sort a run to match the layout.
    var membersInRowOrder: [Int: [Session.ID]] = [:]
    for id in rows {
        guard let group = groupOf[id] else { continue }
        membersInRowOrder[group, default: []].append(id)
    }

    var emitted: Set<Int> = []
    var gathered: [Session.ID] = []
    for id in rows {
        guard let group = groupOf[id] else { gathered.append(id); continue }
        if emitted.insert(group).inserted {
            gathered.append(contentsOf: membersInRowOrder[group] ?? [id])
        }
    }
    return gathered
}
