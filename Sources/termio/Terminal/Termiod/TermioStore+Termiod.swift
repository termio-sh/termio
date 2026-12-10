import AppKit
import Foundation
import GhosttyTerminal
import GhosttyTheme
import GhosttyVt
import TermioShared
import TermioStream

/// Session plumbing: sessions run inside a termiod daemon — the local one, or
/// one reached over SSH — and this app is an attach client. Kept beside the
/// protocol client so the whole backend lives in one folder.
extension TermioStore {
    /// Builds the attach channel for a session about to be surfaced. The
    /// termiod session is *named* with the app session's stable UUID, which is
    /// what makes relaunch reattachment work: `attach` with
    /// `create_if_missing` resolves the name first, so a session that survived
    /// the last app quit is rejoined — same process, same pid — and only a
    /// session with no live counterpart spawns fresh.
    /// `viewport` is this attachment's opening declaration — how much of the
    /// session the screen behind it could show. A pane's own geometry replaces
    /// it on the first layout pass; a relay with no screen of its own passes a
    /// zero, which the daemon reads as "no viewport at all" and never sizes by.
    /// `rendering` is the other half of the same question: whether anyone is in
    /// front of that screen yet. Two facts, two fields — a hidden pane keeps a
    /// viewport it gets back when it is shown, and a window that has not laid
    /// out has none to get back.
    /// `command` is the *unwrapped* launch line (`resolveLaunch`'s answer,
    /// before `launchArgv` folds it into this Mac's login shell). A remote
    /// session hands it to the far daemon verbatim, because the wrap is the
    /// half of the launch that belongs to the machine: which shell, and which
    /// `PATH`, are facts about the box the process runs on. Local sessions
    /// ignore it — their `argv` already carries the wrapped form.
    func makeTermiodLink(for session: Session, argv: [String], cwd: String,
                         env: [String: String],
                         command: String? = nil,
                         workstream: Termiod.WorkstreamSpecification? = nil,
                         resumeID: String? = nil,
                         fresh: Bool = false,
                         viewport: TerminalGrid? = nil,
                         rendering: Bool = true,
                         offersStream: Bool = false,
                         offersAnswers: Bool = false) -> TermiodSessionLink {
        // The session is the only source of truth for where it runs. There used
        // to be a `TERMIO_TERMIOD_REMOTE` fallback here from before the picker
        // existed, but it silently turned *every* session without an explicit
        // host — including plain "New Terminal" — into a remote one. A local
        // terminal must never become remote because of an environment variable.
        let route = TermiodRoute(sshAlias: session.termiodRemoteHost)
        let remoteHost = session.termiodRemoteHost
        // A remote session runs on the VPS, so the Mac's cwd, PATH-laden env,
        // and shell path are all wrong there — the spec carries no argv, only
        // the presentation env and, for an agent session, the base command line
        // the remote daemon resolves resume flags for and wraps in its login
        // shell. Local agent sessions send `argv = []` + `command` + `workstream`
        // too so both boxes share one resume path.
        let spawnGrid = viewport.flatMap { $0.rows > 0 && $0.cols > 0 ? $0 : nil }
            ?? TerminalGrid(rows: UInt16(clamping: lastHostGridRows), cols: UInt16(clamping: lastHostGridColumns))
        var specification = remoteHost == nil
            ? Termiod.CreateSpecification(
                cwd: cwd,
                argv: argv,
                env: env.map { [$0.key, $0.value] },
                rows: spawnGrid.rows,
                cols: spawnGrid.cols,
                command: argv.isEmpty ? command : nil,
                workstream: workstream,
                resumeId: resumeID,
                fresh: fresh)
            : Termiod.CreateSpecification(
                cwd: session.termiodRemoteCwd ?? "",
                argv: [],
                env: Self.presentationEnvironment(from: env),
                rows: spawnGrid.rows,
                cols: spawnGrid.cols,
                command: command,
                workstream: workstream,
                resumeId: resumeID,
                fresh: fresh)
        // The host files the pane where the row is, so the view and this
        // sidebar agree without the host guessing from the cwd.
        specification.place = hostPlace(for: session)
        let opening = viewport ?? spawnGrid
        return TermiodSessionLink(
            // Its uuid for a session Termio opened; the name it already had for
            // one adopted off the device's roster (see `Session.termiodSessionName`).
            sessionName: daemonSessionName(for: session),
            specification: specification,
            route: route,
            rows: Int(opening.rows),
            cols: Int(opening.cols),
            rendering: rendering,
            offersStream: offersStream,
            offersAnswers: offersAnswers
        )
    }

    /// The half of the session environment that describes *how output should
    /// look*, which belongs to the client no matter which machine the process
    /// runs on. Everything else — `PATH`, `HOME`, `SHELL`, anything naming a
    /// path on this Mac — stays behind, because it describes where the process
    /// runs and the device owns that.
    ///
    /// Withholding all of it is what made a remote agent render washed out: a
    /// program that cannot see `COLORTERM` decides the terminal is 256-colour
    /// and quantises the user's theme to the nearest palette entry, and that
    /// decision is made before a single byte reaches the client, where no
    /// amount of correct rendering can undo it. Plain `ssh` cannot fix this
    /// from the client side at all — it forwards only `TERM` plus the config's
    /// `SendEnv` whitelist, so `COLORTERM` needs `sshd` changes on the far end.
    /// Spawning the process ourselves means we simply declare it.
    ///
    /// `TERMIO_TAB` is deliberately *not* here: it is identity, not
    /// presentation, and a hook that echoes it back would be reporting to a
    /// control socket on the wrong machine.
    static func presentationEnvironment(from env: [String: String]) -> [[String]] {
        ["TERM", "COLORTERM", "TERM_PROGRAM", "FORCE_HYPERLINK"]
            .compactMap { key in env[key].map { [key, $0] } }
    }

    /// Wires the channel to the surface and registers it. Output enters the
    /// surface through `InMemoryTerminalSession.receive` — the same seam the
    /// in-process PTY read pump feeds — so there is exactly one render path.
    func attachTermiodLink(_ link: TermiodSessionLink,
                           to inMemory: InMemoryTerminalSession,
                           for session: Session) {
        let isAgentSession = session.agent != .terminal && !session.isSSH
        link.onOutput = { [weak inMemory] data in
            inMemory?.receive(data)
        }
        // The attach handshake is the cheapest device discovery there is — it was
        // going to happen anyway — so every surfaced session teaches the app which
        // machine it is on, with no extra round trip.
        link.onDevice = { [weak self] device in
            self?.adoptDevice(device, forRoute: link.route)
            // An attach that succeeded is proof the session is running now, which
            // outranks a grave dug before it. Without this, a row whose session
            // was buried and then reopened keeps reading "ended" until the next
            // roster arrives — the app disagreeing with the terminal beside it.
            self?.termiodTombstones[link.sessionName] = nil
            // The same proof outranks a close recorded before it: a name attached
            // under again must not be killed on sight by the roster sweep. On
            // this session's own route only — another machine's same-named
            // pending kill is still owed.
            self?.forgetClosedSession(named: link.sessionName, sshAlias: session.termiodRemoteHost)
        }
        // The attach reply names the daemon session it resolved to, which is
        // the earliest the row can learn its identity — a respawn under the
        // same name gets its fresh id here rather than a roster refresh later,
        // shrinking the window in which a close would journal a stale one.
        link.onDaemonSessionID = { [weak self] daemonID in
            self?.recordDaemonSessionID(daemonID, for: session.id)
            // The attach reply, not the handshake before it: a spawn the host
            // refuses fails after the handshake has already succeeded.
            self?.restartingSessionIDs.remove(session.id)
        }
        // The `events` half of the negotiated capabilities. Status is the one
        // that matters: an agent running on a VPS reports to the daemon that
        // owns its PTY, and this is the only path by which that reaches the Mac
        // — the hook socket is on the wrong machine, which is exactly why
        // `presentationEnvironment` withholds `TERMIO_TAB` from a remote.
        link.onStatus = { [weak self] status in
            self?.applyTermiodStatus(status, for: session.id)
        }
        link.onStalled = { [weak self] stall in
            self?.applyTermiodStalled(stall, for: session.id)
        }
        // Input only: the link gates its `D` frames on this. Nothing about the
        // *size* rides it any more — a pane is letterboxed at the session's grid
        // whenever the session is smaller than the pane, whoever is typing
        // (`SessionRuntime.sharedGrid`,
        // `docs/design/20260901-pty-size-is-not-the-write-token.md`).
        link.onWriter = { writer in
            Log.termiod.info("""
            session \(session.id.uuidString, privacy: .public) is now \
            \(writer ? "the writer" : "an observer", privacy: .public)
            """)
        }
        link.onSharedGrid = { [weak self] grid in
            self?.runtime(for: session.id).sharedGrid = grid
        }
        // What the device knows about the process, gated exactly where the
        // in-process PTY's own kernel poll is gated: that poll is installed only
        // on a row declared `.terminal` (a declared agent's foreground is its own
        // subprocess, and reading a `rg` it spawned as "no agent here" would
        // demote the row mid-turn), and follows the cwd only for a loose terminal,
        // whose place is wherever it wandered rather than a project root.
        let isPlainTerminal = session.agent == .terminal
        let followsWorkingDirectory = isPlainTerminal && isLooseTerminal(session.id)
        link.onInformation = { [weak self] information in
            self?.applyTermiodInformation(
                information, for: session.id,
                identifiesAgent: isPlainTerminal,
                followsWorkingDirectory: followsWorkingDirectory)
        }
        link.onStartRefused = { [weak self, weak inMemory] message in
            self?.applyTermiodStartRefused(for: session.id, message: message, surface: inMemory)
        }
        link.onSizesByPolicy = { [weak self] byPolicy in
            self?.runtime(for: session.id).sizesByPolicy = byPolicy
        }
        // A new link starts on the embedded surface until its handshake says
        // otherwise; the previous one's terminal must not stay on screen.
        runtime(for: session.id).streamLink = nil
        link.onStreaming = { [weak self, weak link] streaming in
            guard let self, let link else { return }
            let runtime = runtime(for: session.id)
            if streaming {
                // Only the session's current link may take the pane.
                if termiodLinks[session.id] === link { runtime.streamLink = link }
            } else if runtime.streamLink === link {
                runtime.streamLink = nil
            }
        }
        link.onStreamSignal = { [weak self] signal in
            self?.noteStreamSignal(signal, for: session.id)
        }
        if let colors = streamTheme(dark: NSApp.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua) {
            link.setStreamTheme(colors)
        }
        link.setStreamScrollback(bytes: streamScrollbackBytes)
        if let answers = hostAnswers() { link.setHostAnswers(answers) }
        link.onConnectionLost = { [weak self, weak inMemory] attempts in
            self?.applyTermiodConnectionLost(
                for: session.id, attempts: attempts, surface: inMemory)
        }
        link.onReattached = { [weak self] in
            self?.applyTermiodReattached(for: session.id)
        }
        link.onExit = { [weak self, weak inMemory] code, runtimeMilliseconds, information in
            self?.applyTermiodExit(
                for: session.id, code: code, runtimeMilliseconds: runtimeMilliseconds,
                information: information, isAgentSession: isAgentSession,
                isPlainTerminal: isPlainTerminal, surface: inMemory)
        }
        termiodLinks[session.id] = link
        link.start()
    }

    /// How much of a session this pane could show, measured from the pane
    /// itself. The daemon sizes the session to the viewport of the screen being
    /// used, and a pane that just changed shape is one somebody has their hands
    /// on — so this is both the Mac's declaration and its claim to the size.
    func reportViewport(_ grid: TerminalGrid, for id: Session.ID) {
        let onScreen = isPaneOnScreen(id)
        let dragging = GeometryDragTracker.shared.isActive
        let animating = PaneMotion.isActive
        // Keep the remembered full-pane grid fresh on `vt_stream` too, so new
        // tabs spawn at the window's real dimensions instead of a stale cached size.
        if !animating, !openPanels.contains(id),
           splitGroups.allSatisfy({ !$0.contains(id) }) {
            rememberHostGrid(columns: Int(grid.cols), rows: Int(grid.rows))
        }
        // Sampled here, on the main thread, at the moment the pane measured:
        // whether a person is dragging is an AppKit fact, and the link's work
        // queue reads it a scheduling hop later, when the drag may be over.
        termiodLinks[id]?.setViewport(
            rows: Int(grid.rows), cols: Int(grid.cols),
            userDriven: onScreen && dragging)
        // Settled, non-animated geometry changes (tab mount, panel toggle, font
        // resize, window snap, Reduce Motion) flush on the next runloop turn once
        // the current layout pass finishes instead of stalling for 400 ms.
        guard onScreen, !dragging, !animating else { return }
        if pendingViewportFlushIDs.insert(id).inserted {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.pendingViewportFlushIDs.remove(id)
                guard !PaneMotion.isActive, !GeometryDragTracker.shared.isActive else { return }
                self.termiodLinks[id]?.flushViewport()
            }
        }
    }

    /// Sends every pane's pending viewport now — the end of a drag.
    ///
    /// A drag streams on a leading edge, so its final size is usually still on
    /// a timer when the user lets go, and the pane would hold a grid the
    /// session no longer has for the rest of that window. Broadcast rather than
    /// aimed at one link because a single divider moves both sides of a split.
    func flushViewports() {
        for link in termiodLinks.values { link.flushViewport() }
    }

    /// Whether this pane is on screen. A hidden pane keeps its viewport and
    /// stops counting, so a window left open on another workspace never sizes a
    /// session nobody is looking at there — zellij's rule for unviewed tabs.
    ///
    /// Each window's pane area reports as its own `viewer`, and the session counts
    /// as on screen while any of them shows it: a second window must not hide a
    /// session the first is still showing.
    func reportRendering(_ showing: Bool, for id: Session.ID, viewer: AnyHashable,
                         viewport: TerminalGrid? = nil) {
        var viewers = renderingViewers[id] ?? []
        if showing { viewers.insert(viewer) } else { viewers.remove(viewer) }
        renderingViewers[id] = viewers.isEmpty ? nil : viewers
        let visible = !viewers.isEmpty
        let immediate = visible && !PaneMotion.isActive && !GeometryDragTracker.shared.isActive
        termiodLinks[id]?.setRendering(visible, viewport: viewport, immediate: immediate)
    }

    // MARK: - Host-reported workstream status

    /// Lands the device's one `stalled` signal on the watch plane (device
    /// architecture §4.7). The session's own status is untouched: from outside
    /// an agent a quiet long build and a wedged loop are indistinguishable,
    /// which is exactly why this plane signals and never kills — no new
    /// `SessionStatus` case, and the sidebar and menu bar do not move.
    ///
    /// The default `termio tab watch` filter is done + needs-you, so this
    /// stays opt-in behind `--state stalled`. The evidence sentence is worded
    /// here rather than on the device, because it is prose a person reads.
    func applyTermiodStalled(_ stall: Termiod.StalledPayload, for id: Session.ID) {
        guard let session = session(id), let project = project(for: id) else { return }
        let minutes = max(1, Int(stall.workingSeconds / 60))
        let grown = Int(stall.transcriptLinesGrown)
        let growth = "transcript +\(grown) line" + (grown == 1 ? "" : "s")
        var event = SessionWatchEvent(
            projectID: project.id,
            link: sessionLink(for: session),
            status: "stalled",
            title: displayTitle(for: session),
            cwd: runtimes[id]?.workingDirectory ?? "")
        event.evidence = "working \(minutes)m, no repo change, \(growth)"
        SessionWatchHub.shared.broadcast(event)
    }

    /// Lands an `E status` event on the session's row. The vocabulary is the
    /// protocol's; the mapping to a dot, a spinner, or a notification mirrors
    /// `applyStatusReport` arm for arm, so a session behaves the same whether
    /// its status came from a local hook or from the daemon.
    func applyTermiodStatus(_ report: Termiod.StatusPayload, for id: Session.ID) {
        guard session(id) != nil else { return }

        // Everything from here to the state switch used to sit behind the app's
        // own hook socket and reach only agents on this Mac. One report path
        // means a device agent gets it too.
        if let candidate = report.promptTitle {
            recordPromptTitle(candidate, for: id)
        }
        // The workstream title is the agent's own label for what it is doing.
        // It shares `liveTitle` with the OSC 0/2 channel — same field, last
        // writer wins — because both answer the same question about the row.
        if let title = report.title, !title.isEmpty { setLiveTitle(title, for: id) }

        // Remember the session's transcript address whenever a report carries it,
        // so `sessions send` can hand it back as the place to read the response.
        let carriedTranscript = report.transcriptPath.flatMap { $0.isEmpty ? nil : $0 }
        if let path = carriedTranscript {
            transcriptPaths[id] = path
        }
        // Conversation identity moves only at a turn boundary: a working-state
        // payload embeds prompt and tool content on stdin, where a colliding
        // field name could be mined as the id by mistake, while SessionStart and
        // Stop payloads are the agent's own minimal envelope.
        //
        // Whether the report named this session exactly is no longer checked.
        // The hook path had to, because a global socket left it matching by cwd;
        // a report now arrives addressed by the daemon that owns the PTY.
        if report.status != "working" {
            if let path = carriedTranscript {
                // A carried path can name a *new* conversation id in its filename
                // (after `/clear`), so advance the resume pin to match — a no-op
                // unless it actually rotated.
                reconcileResumeID(id, transcriptPath: path)
            }
            if let conversation = conversationToken(report.conversationID) {
                // An identity-bearing report names the live conversation outright.
                // On a rotation without a carried transcript, drop the stale path
                // that described the discarded conversation; the resolve below
                // re-learns it against the new pin.
                if adoptConversationID(conversation, for: id), carriedTranscript == nil {
                    transcriptPaths[id] = nil
                }
            } else if report.status == "done" {
                // Identity-blind turn end: for a discovered-id agent, re-scan its
                // store in case the conversation rotated in-process (`/new`).
                rediscoverConversation(for: id)
            }
        }
        if transcriptPaths[id] == nil, let path = resolveTranscriptPath(for: id) {
            // No report carried a path (a pre-hook Claude session never will), so
            // learn it from the agent's own on-disk transcript instead — same
            // result, just discovered.
            transcriptPaths[id] = path
        }

        // A host that is speaking for this session is exactly the condition the
        // screen-driven promotion stands down for (`hookQuietWindow`): the
        // precise signal outranks the heuristic that exists in its absence.
        if ["working", "idle", "needs_you", "done", "failed"].contains(report.status) {
            lastHookReportAt[id] = Date()
            // Any addressed report is the agent speaking — an agent that came
            // back and finished a turn reports done/idle without ever passing
            // through working — which outranks whatever the foreground sampler
            // concluded about its exit (§D2).
            agentExitStreaks[id] = nil
            if runtimes[id]?.agentExitNotice != nil { runtimes[id]?.agentExitNotice = nil }
        }
        // `done` and `idle` are the same fact seen from two sides, and which one
        // a row shows depends on whether *this* window is looking at it — the
        // one piece of status arbitration that stays with the viewer (device
        // architecture §4.1: selection is the viewer's). A `done` the agent
        // itself reported means done everywhere and is left alone; a turn the
        // device concluded from a screen, a title or a progress marker is judged
        // here.
        if report.turnEnded, report.status == "idle" {
            clearWorking(id)
            setStatus(isViewing(id) ? .idle : .done, for: id)
            return
        }
        switch report.status {
        case "working":
            // No "is this really an agent row?" guard, deliberately: an
            // addressed report is itself the proof an agent is running there.
            // Guarding would discard every status a remote agent sends, since a
            // remote row is a plain `.terminal` — the agent runs on the far
            // machine — and would drop a local one whenever the foreground poll
            // had not caught up yet.
            setStatus(.working, for: id)
            setCurrentTool(report.tool, for: id)
            // Remember when work was last seen, so a turn that ends abnormally
            // (the agent crashed and never sent `done`) can be swept back to calm
            // instead of spinning forever.
            lastWorkingAt[id] = Date()
        case "needs_you":
            // The agent is blocked waiting on the user. This is an observable
            // blocking condition, so its dot survives a click — but only when
            // the device says the condition has a resolving transition. A bell
            // does not, and gets a dot a click clears.
            clearWorking(id)
            if report.blocking ?? true {
                flagBlockingAttention(for: id)
            } else if !isViewing(id) {
                setStatus(.needsAttention, for: id)
            }
        case "done":
            // Always leave a "ready for you" green dot, even on the session the
            // user is looking at, so a finished agent stays on the menu-bar
            // roster instead of blinking off the instant it stops.
            clearWorking(id)
            setStatus(.done, for: id)
        case "idle":
            clearWorking(id)
            setStatus(.idle, for: id)
        case "failed":
            // Not `.done`: a green "ready for you" dot on a run that failed
            // reads as success. Not `flagBlockingAttention` either — a failure
            // has no resolving transition, so its dot should clear when the user
            // looks at the row, which is what a plain `.needsAttention` does.
            clearWorking(id)
            setStatus(isViewing(id) ? .idle : .needsAttention, for: id)
        default:
            // `unknown` is the daemon's default for a session nobody has
            // reported on. Writing it would overwrite what the local signals
            // worked out, so it is left alone.
            break
        }
    }

    // MARK: - Host-reported process facts

    /// Lands a roster push on the session's row.
    ///
    /// The host reports what the process *is*; what that means is decided here, by
    /// the same consumers the in-process PTY's kernel poll feeds, so a session
    /// behaves the same whether the syscalls ran in this process or on a VPS.
    ///
    /// Every absence stands down — "the device did not say" is not evidence, so a
    /// daemon too old to sample, or a process the kernel refused, must leave the
    /// row exactly as the screen-derived signals left it.
    /// - Parameters:
    ///   - identifiesAgent: whether this row's identity follows its foreground.
    ///     False for a declared agent, whose foreground is its own subprocess.
    ///   - followsWorkingDirectory: whether this row owns its cwd. A separate flag
    ///     rather than a consequence of the first, because the local producer gates
    ///     the two separately.
    func applyTermiodInformation(_ information: Termiod.SessionInformation,
                                 for id: Session.ID,
                                 identifiesAgent: Bool,
                                 followsWorkingDirectory: Bool) {
        guard session(id) != nil else { return }
        // The daemon's own id for the process behind this row, remembered so a
        // later close can journal it — the identity the roster sweep matches a
        // pending kill by (`journalClaims`).
        recordDaemonSessionID(information.id, for: id)
        if let resumeID = conversationToken(information.resumeID) {
            adoptConversationID(resumeID, for: id)
        }
        if let path = information.transcriptPath, !path.isEmpty {
            transcriptPaths[id] = path
        }
        // `nil` argv is *unanswered*, so it never reaches `noteForegroundAgent` —
        // which reads its own `nil` as "a shell is in front now" and demotes.
        // An answered argv that matches nothing is that demotion, correctly.
        if identifiesAgent, let argv = information.foregroundArgv {
            noteForegroundAgent(AgentCatalog.shared.agent(forForegroundArguments: argv), for: id)
            let command = CommandIconCatalog.shared.icon(forForegroundArguments: argv)
            if runtime(for: id).foregroundCommand != command {
                runtime(for: id).foregroundCommand = command
            }
        } else if !identifiesAgent {
            // A declared row's identity never follows its foreground, but its
            // *liveness* does (§D2): an agent that ran as a child of a shell that
            // didn't exec leaves no exit event when it quits, and the foreground
            // sampler reporting that shell is the only signal the agent is gone.
            noteDeclaredAgentForeground(information.foregroundArgv, for: id)
        }
        // The daemon's equivalent of the local kernel poll, landing in the same
        // place it does. (The shell's own OSC 7 reaches `noteWorkingDirectory`
        // ungated, from the surface — that channel is the program volunteering
        // where it is, which is a different thing from termio going and looking.)
        if followsWorkingDirectory, let cwd = information.childCwd, !cwd.isEmpty {
            noteWorkingDirectory(cwd, for: id)
        }
    }

    /// The wrapped-tree half of agent exit (RFC 20260830 §D2). A declared agent
    /// launched as `zsh -ilc "exec claude"` whose `exec` didn't replace the
    /// shell (a function or alias shim is enough) leaves the daemon session
    /// alive when the agent quits, so `applyTermiodExit` never fires. The
    /// foreground sampler reporting the login shell for a stable streak is that
    /// exit: the row transitions **in place** to idle with a notice saying what
    /// happened — tmux's `remain-on-exit` with a live shell. Identity is
    /// untouched: the row stays its declared agent and never re-files, and the
    /// promotion asymmetry (`identifiesAgent`) is unchanged.
    func noteDeclaredAgentForeground(_ argv: [String]?, for id: Session.ID) {
        guard let session = session(id), session.agent != .terminal, !session.isSSH else { return }
        var streak = agentExitStreaks[id] ?? AgentExitStreak()
        let verdict = streak.observe(foregroundArgv: argv)
        agentExitStreaks[id] = streak
        switch verdict {
        case .hold:
            break
        case .agentReturned:
            runtime(for: id).agentExitNotice = nil
        case .demote:
            clearWorking(id)
            setStatus(.idle, for: id)
            runtime(for: id).agentExitNotice =
                localized("\(session.agent.displayName) exited — shell")
        }
    }

    /// A daemon-hosted session's process is gone. Named rather than inlined in the
    /// link callback so the wiring from "the device said the binary moved" to "the
    /// pane relaunches" is reachable without a daemon.
    ///
    /// - Parameters:
    ///   - information: the device's final word, from the exit event. Never a
    ///     roster row — `childExecutableReplaced` is computed on the exit path,
    ///     and a poll that ran seconds earlier answers a different question.
    ///   - isAgentSession: snapshotted when the link was wired, so a row promoted
    ///     mid-life still exits as what it was launched as.
    /// The daemon answered and refused: a cwd that no longer exists, a rejected
    /// handshake, a spawn it would not perform.
    ///
    /// Not a lost connection — the daemon is right there — and not an exit,
    /// because nothing ever started. The distinction matters on screen: saying
    /// "the session is still running there" about a session that was never
    /// created would be a different lie from the one this path exists to fix.
    /// The daemon's own words are shown, since they name the cause.
    func applyTermiodStartRefused(for id: Session.ID, message: String,
                                  surface: InMemoryTerminalSession?) {
        termiodLinks[id] = nil
        // A restart nobody asked for that cannot happen leaves nothing to show:
        // the tab goes, and the log keeps the device's reason.
        if restartingSessionIDs.remove(id) != nil {
            Log.termiod.error("""
            \(id.uuidString, privacy: .public) could not be restarted, closing its tab: \
            \(message, privacy: .public)
            """)
            closeSession(id)
            return
        }
        // The one outcome retrying cannot fix, so the row stops claiming it is
        // being worked on: the daemon's own words below are what to act on.
        runtimes[id]?.connectionNotice = nil
        Log.termiod.error("""
        \(id.uuidString, privacy: .public) was refused by the device: \
        \(message, privacy: .public)
        """)
        surface?.receive(Data((
            "\r\n\u{1B}[31m"
            + localized("This tab couldn’t be started.")
            + "\u{1B}[0m\r\n" + message + "\r\n").utf8))
    }

    /// The transport died under a session that is still running.
    ///
    /// Deliberately not `applyTermiodExit`: no exit policy runs, because there
    /// was no exit — running it would park the pane over an error that does not
    /// exist, and for a plain terminal `.close` would take the row away while
    /// the shell it names is still alive on the device.
    ///
    /// Nothing about the session is touched: no tombstone, no status change, no
    /// row removal — and, unlike every other failure path here, **the link is
    /// kept**. It is the thing reconnecting (`scheduleReattachLocked`), and
    /// dropping it would take the retry loop with it and leave the pane waiting
    /// for a person. This used to tell the user to close the session and open
    /// it again, which was both the destroy verb and, because the surface cache
    /// hands a re-selected session the same dead surface, not even true: the
    /// only way back was quitting the app (#658).
    ///
    /// - Parameter attempts: consecutive failed attach attempts. The first one
    ///   is what reaches the screen; the ones after it only revise the row's
    ///   wording once the fast burst has clearly not been enough.
    func applyTermiodConnectionLost(for id: Session.ID, attempts: Int,
                                    surface: InMemoryTerminalSession?) {
        guard let session = session(id) else { return }
        let place = session.termiodRemoteHost ?? localized("this Mac")
        // The row says which of the two it is, because they want different
        // things from the user: nothing at all, or a look at the box.
        runtime(for: id).connectionNotice = attempts <= Self.reconnectBurstAttempts
            ? localized("Reconnecting…")
            : localized("Can’t reach \(place)")
        guard attempts == 1 else { return }
        Log.termiod.error("""
        lost the connection to \(session.id.uuidString, privacy: .public) on \
        \(place, privacy: .public); the session keeps running there — reconnecting
        """)
        // Said on the screen the user is looking at, because a pane that simply
        // stops updating is indistinguishable from an agent that went quiet.
        // One line, not two: the reattach repaints this screen from the
        // daemon's snapshot, and the less of the session's own output this
        // scrolled away in the meantime, the better.
        surface?.receive(Data((
            "\r\n\u{1B}[33m"
            + localized("Lost the connection to \(place). The session is still running there — reconnecting…")
            + "\u{1B}[0m\r\n").utf8))
    }

    /// How long the row stays hopeful. Matches `ReconnectPolicy`'s fast burst:
    /// past it the retries are a 30s heartbeat, and a pane that has been saying
    /// "Reconnecting…" for half a minute is no longer describing a blip.
    static let reconnectBurstAttempts = 6

    /// A retry got back in. The pane is live again — the attach snapshot has
    /// already repainted it — so the only thing left is to stop saying it isn't.
    func applyTermiodReattached(for id: Session.ID) {
        guard runtimes[id]?.connectionNotice != nil else { return }
        runtimes[id]?.connectionNotice = nil
        Log.termiod.info("reattached \(id.uuidString, privacy: .public)")
    }

    /// The user is back in front of the app, which beats any timer as evidence
    /// that a box might be reachable again: every link that is currently down
    /// drops its backoff and tries immediately. Links that are fine do nothing.
    func retryLostSessionsNow() {
        for link in termiodLinks.values { link.retryNow() }
    }

    func applyTermiodExit(for id: Session.ID,
                          code: Int32,
                          runtimeMilliseconds: UInt64,
                          information: Termiod.SessionInformation?,
                          isAgentSession: Bool,
                          isPlainTerminal: Bool,
                          surface: InMemoryTerminalSession?) {
        termiodLinks[id] = nil
        // Whatever the link was in the middle of saying about the connection,
        // the session it named has ended — the row must not keep offering to
        // reconnect to it.
        runtimes[id]?.connectionNotice = nil
        // The same policy the in-process PTY runs, on the same three inputs. The
        // self-update check is no longer missing here: the app cannot pin a
        // process it does not own, but the daemon that owns it can, and the exit
        // event carries its answer.
        let outcome = TermioStore.sessionExit(
            code: code,
            isAgentSession: isAgentSession,
            isPlainTerminal: isPlainTerminal,
            executableReplaced: information?.childExecutableReplaced == true)
        switch outcome {
        case .relaunch:
            relaunchSession(id)
            return
        case .revertToShell:
            revertSessionToShell(id)
            return
        case .close, .park:
            break
        }
        surface?.finish(exitCode: UInt32(bitPattern: code),
                        runtimeMilliseconds: runtimeMilliseconds)
        if outcome == .close {
            closeSession(id)
        }
    }

    // MARK: - Device identity

    /// Backfills the identity a handshake just revealed: everything reached over
    /// `route` runs on `device`, so record that on the sessions and containers
    /// that took it.
    ///
    /// This is the a-priori → a-posteriori transition. State is authored against
    /// an SSH alias because that is all the app has before it connects: a
    /// container must exist the instant a session is created, and most aliases in
    /// a `~/.ssh/config` have never been reached. The first `hello_ok` is the only
    /// moment that alias becomes a machine, and this is where the machine is
    /// written down.
    ///
    /// It does **not** merge two containers that turn out to be one device. That
    /// rule is specified in §9.5 of docs/design/20260805-termiod-device-architecture.md and
    /// left unexecuted on purpose — merging is a step to add once the identities
    /// are recorded, not a rewrite, and it must not happen before the conflict
    /// case (a cloned VM carrying a duplicate `host_id`) has an answer.
    func adoptDevice(_ device: TermiodDevice, forRoute route: TermiodRoute) {
        let alias = route.sshAlias
        // Identities this alias used to answer with. A machine that re-mints its
        // `host_id` — a reboot that took a pre-0.48 `host.id` with it — comes back
        // as a device nothing is keyed under, and every clone on it would read as
        // "not cloned yet" while sitting right there. The alias reaching the same
        // box is the same evidence the workspace loop below already re-keys on.
        let superseded = alias.map { alias in
            workspaces
                .filter { $0.deviceAlias == alias }
                .compactMap(\.deviceID)
                .filter { $0 != device.id }
        } ?? []
        for index in projects.indices {
            // A checkout recorded before checkouts were device-keyed sits under
            // the alias. Promote it the moment the alias resolves, so an old state
            // file keeps working and stops being old.
            if let alias, let legacy = projects[index].remoteCheckouts[alias],
               projects[index].remoteCheckouts[device.id] == nil {
                projects[index].remoteCheckouts[device.id] = legacy
                projects[index].remoteCheckouts[alias] = nil
            }
            for old in superseded {
                guard let stale = projects[index].remoteCheckouts[old] else { continue }
                if projects[index].remoteCheckouts[device.id] == nil {
                    projects[index].remoteCheckouts[device.id] = stale
                }
                // An alias is only a route, not proof that its old device and the
                // one answering now have the same filesystem. Keep the recorded
                // fact under its old identity: it is inert for this device's
                // lookup, while deleting it makes an alias repoint unrecoverable.
            }
            // What the checkout itself is sitting on is not recorded here: a
            // project takes its machine from the workspace that owns it, and the
            // workspace loop below is where that is written down.
            for sessionIndex in projects[index].sessions.indices
            where projects[index].sessions[sessionIndex].termiodRemoteHost == alias
                && projects[index].sessions[sessionIndex].deviceID != device.id {
                projects[index].sessions[sessionIndex].deviceID = device.id
            }
        }
        for index in workspaces.indices {
            // A machine's fallback workspace keeps being matched by alias — that
            // is B's contract and it is untouched here. This only records what the
            // alias turned out to reach, which is what a later merge will read.
            if workspaces[index].deviceAlias == alias, workspaces[index].deviceID != device.id {
                workspaces[index].deviceID = device.id
            }
            for sessionIndex in workspaces[index].looseSessions.indices
            where workspaces[index].looseSessions[sessionIndex].termiodRemoteHost == alias
                && workspaces[index].looseSessions[sessionIndex].deviceID != device.id {
                workspaces[index].looseSessions[sessionIndex].deviceID = device.id
            }
        }
    }

    // MARK: - The current device's roster

    /// Asks the **current device** what is running on it, and publishes the answer.
    ///
    /// This is the only source of the session list a device's world is drawn from.
    /// It is a `list` over that device's own control channel — for this Mac a Unix
    /// socket, for anything else `ssh <alias> termio stdio` — so the same code
    /// path serves every machine and this Mac is not a special case. What comes
    /// back includes sessions this app never opened, which is the difference
    /// between reading a device's state and filtering your own.
    ///
    /// Runs off the main thread (an SSH round trip is 216–292 ms cold) and drops
    /// its reply if the user has moved on to another device meanwhile.
    /// How long one device's answer stands in for the next ask. Long enough to
    /// absorb the several asks a single gesture makes, short enough that a user
    /// who switches deliberately gets a fresh list.
    private static let rosterCoalescingWindow = Duration.milliseconds(500)

    func refreshDeviceSessions() {
        let span = Trace.device.begin("roster request")
        defer { Trace.device.end(span) }
        let device = currentDevice
        let route = device.route
        let key = route.description

        // Two paths can ask this device the same question back to back, and
        // neither can see the other, so the second ask is dropped here — the one
        // already in flight is for this same route and its reply is still
        // wanted, which is why the generation is deliberately not bumped.
        //
        // A reply that landed a moment ago counts too, but only while the
        // published answer is still that route's: after switching away and back
        // the screen holds another machine's sessions, and reusing the timestamp
        // would leave them there under this machine's name.
        let fetch = rosterFetches[key] ?? RosterFetch()
        let settledRecently = fetch.settledAt.map {
            $0.duration(to: .now) < Self.rosterCoalescingWindow
        } ?? false
        if fetch.inFlight
            || (settledRecently && deviceSessionsRoute == key && deviceSessions.sessions != nil) {
            Trace.device.report("roster coalesced", "route=\(key)", since: span.started)
            return
        }

        let persistedNames = Set(projects.flatMap { project in
            project.sessions.map(daemonSessionName(for:))
        })
        deviceSessionsGeneration += 1
        let generation = deviceSessionsGeneration
        rosterFetches[key, default: RosterFetch()].inFlight = true
        // Only when there is nothing of this machine's to show. A switch back to
        // a device whose roster is already on screen keeps it there for the
        // length of the round trip rather than blanking the column to a spinner
        // and filling it back in with the same rows.
        if deviceSessionsRoute != key || deviceSessions.sessions == nil {
            deviceSessions = .loading
        }
        let requested = ContinuousClock.now
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let outcome: Result<(Termiod.SessionsPayload, Termiod.HostView?), Error> =
                Trace.device.measure("roster fetch", "route=\(route.description)") {
                do {
                    return .success(try Termiod.rosterAndView(route: route))
                } catch {
                    return .failure(error)
                }
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    // Field by field: replacing the whole record here would drop
                    // the cached answer this route is about to be compared with.
                    self.rosterFetches[key, default: RosterFetch()].inFlight = false
                    self.rosterFetches[key, default: RosterFetch()].settledAt = .now
                    // The counter drops a reply from a device the user has left.
                    // The route is the second half of that question and the one
                    // that survives coalescing: an ask that stood down behind
                    // this request bumped no counter, so the counter can name a
                    // later request while this reply is still the right answer
                    // for the machine on screen. Only one request per route is
                    // ever out, so there is no older reply to overtake a newer.
                    guard self.deviceSessionsGeneration == generation
                        || self.currentDevice.route.description == key else {
                        Trace.device.report("roster dropped", "route=\(key)", since: requested)
                        return
                    }
                    Trace.device.report("roster round trip", "route=\(key)", since: requested)
                    self.applyRoster(outcome, from: device, route: route,
                                     persisted: persistedNames)
                }
            }
        }
    }

    private func applyRoster(
        _ outcome: Result<(Termiod.SessionsPayload, Termiod.HostView?), Error>,
        from device: KnownDevice,
        route: TermiodRoute,
        persisted: Set<String>
    ) {
        let span = Trace.device.begin("roster apply")
        defer { Trace.device.end(span) }
        let key = route.description
        switch outcome {
        case .failure(let error):
            let message = error.localizedDescription
            // A daemon this app asked to stop is between builds, not gone. The
            // column keeps its spinner; the loop refreshes it when it is done.
            if upgradingRoutes.contains(key) {
                deviceSessions = .loading
                deviceSessionsRoute = key
                return
            }
            // The last good answer is no longer this device's answer, so it
            // cannot stand in for the next reply: a machine that comes back must
            // repaint even if it comes back holding exactly what it held before.
            rosterFetches[key]?.answer = nil
            // An unreachable machine fails the same way every time it is asked.
            // Saying so once is the report; saying so on every switch is noise
            // in the log and a sidebar rebuild for news that hasn't changed.
            if case .failed(message) = deviceSessions, deviceSessionsRoute == key {
                Trace.device.report("roster unchanged", "route=\(key)", since: span.started)
                return
            }
            deviceSessions = .failed(message)
            deviceSessionsRoute = key
            Log.termiod.error("""
            roster of \(key, privacy: .public) failed: \
            \(message, privacy: .public)
            """)
        case .success(let (payload, view)):
            let live = payload.sessions.filter(\.alive)
            let answer = DeviceSessions(live: live, tombstones: payload.tombstones)
            let unchanged = rosterFetches[key]?.answer == answer
            rosterFetches[key, default: RosterFetch()].answer = answer
            // The graveyard is the other half of the answer, and the half that
            // explains an empty list. Recorded before anything reads the rows so
            // `termiodEndReason` is populated by the time the sidebar asks why a
            // row it restored has no session behind it.
            let lost = recordTombstones(payload.tombstones, live: live, persisted: persisted)
            // Settled on every successful refresh, before the unchanged guard: a
            // pending kill whose first attempt failed leaves the roster looking
            // exactly as it did, and that is precisely when it must be retried.
            // Before the sweep, so a session it adopts lands in the project the
            // host placed it in, and that project already has a row.
            if let view {
                viewlessHosts.remove(device.id)
                applyHostView(view, from: device, route: route, live: live)
            } else {
                viewlessHosts.insert(device.id)
            }
            reconcileExternalSessions(live, from: device, route: route)
            // After the host view, so a project another client removed has
            // already lost its tabs and none of them is started again.
            restartLostSessions(named: lost, tombstones: payload.tombstones, on: route)
            // Published only when it would say something different. The sidebar
            // rebuilds on every publish, and a device that answers what it
            // answered last time — a switch back into a machine nothing has
            // happened on — should cost nothing.
            if deviceSessionsRoute != key || deviceSessions.sessions != answer {
                deviceSessions = .ready(answer)
                deviceSessionsRoute = key
            }
            // Everything below writes to the tree or to the log, and an identical
            // answer has nothing to write: the alias already resolved to this
            // machine, and repeating the roster line by line buries the changes
            // that matter under the ones that don't.
            guard !unchanged else {
                Trace.device.report("roster unchanged", "route=\(key)", since: span.started)
                return
            }
            // The handshake `roster` just performed recorded this route's device;
            // naming it here is the visible proof that the app knows *which
            // machine* it is talking to, not just a socket.
            if let identified = TermiodDeviceRegistry.shared.device(for: route) {
                adoptDevice(identified, forRoute: route)
                Log.termiod.info("""
                device \(identified.id, privacy: .public) \
                running \(identified.daemonVersion, privacy: .public) \
                reachable via \(route.description, privacy: .public); \
                known routes: \
                \(identified.routes.map(\.description).joined(separator: ", "), privacy: .public)
                """)
            }
            for information in live {
                let verdict = persisted.contains(information.name)
                    ? "has a row here" : "opened elsewhere"
                Log.termiod.info("""
                live session on \(device.name, privacy: .public): \
                name=\(information.name, privacy: .public) \
                pid=\(information.pid, privacy: .public) \
                status=\(information.status, privacy: .public) — \
                \(verdict, privacy: .public)
                """)
            }
            if live.isEmpty {
                Log.termiod.info("no live sessions on \(device.name, privacy: .public)")
            }
        }
    }

    // MARK: - Tombstones

    /// Files the daemon's graveyard, and says out loud what happened to any row
    /// this app restored whose session did not survive.
    ///
    /// Merged rather than replaced, because each device buries its own dead and a
    /// switch must not erase what the machine you just left told you. A name that
    /// came back **live** in this reply loses its tombstone: the session was
    /// restarted under the same name, so the grave is stale.
    ///
    /// Only names that map to a session this app knows are kept — another
    /// client's sessions are not this app's story to tell, and the host caps the
    /// list at 100 anyway.
    ///
    /// A session the host lost is not filed. Nobody ended it, so its tab starts
    /// it again instead of showing a grave: the names come back for
    /// `restartLostSessions`.
    @discardableResult
    func recordTombstones(
        _ tombstones: [Termiod.SessionTombstone],
        live: [Termiod.SessionInformation],
        persisted: Set<String>
    ) -> Set<String> {
        for information in live { termiodTombstones[information.name] = nil }
        let liveNames = Set(live.map(\.name))
        var lost: Set<String> = []
        // Newest first, so the first tombstone for a name is the one to keep.
        // Lost names are not limited to `persisted`, which holds project tabs
        // only: a loose terminal is restarted too.
        for tombstone in tombstones.reversed() where !liveNames.contains(tombstone.name) {
            if Self.lostReasons.contains(tombstone.reason) {
                termiodTombstones[tombstone.name] = nil
                lost.insert(tombstone.name)
                continue
            }
            lost.remove(tombstone.name)
            guard persisted.contains(tombstone.name) else { continue }
            // A grave that is already filed is not news. Without this, every
            // roster reply repeats the whole graveyard into the log.
            guard termiodTombstones[tombstone.name] != tombstone else { continue }
            termiodTombstones[tombstone.name] = tombstone
            Log.termiod.info("""
            termiod session name=\(tombstone.name, privacy: .public) ended: \
            \(tombstone.reason, privacy: .public) \
            (status \(tombstone.status, privacy: .public), \
            exit \(tombstone.exitStatus.map(String.init) ?? "unknown", privacy: .public))
            """)
        }
        return lost
    }

    /// The host's words for a session that ended under it rather than by anyone's
    /// choice: the daemon crashed, or was stopped while the session ran.
    static let lostReasons: Set<String> = ["daemon_lost", "daemon_stopped"]

    /// Copies durable resume and shell-directory metadata from a lost tombstone
    /// onto `id` before `restartLostSessions` spawns the replacement session.
    /// Plain shells adopt only their last directory — never a command to re-run.
    func adoptLostTombstoneMetadata(
        _ tombstone: Termiod.SessionTombstone,
        for id: Session.ID
    ) {
        guard let session = session(id) else { return }
        if let resumeID = conversationToken(tombstone.resumeID), session.resumeID == nil {
            adoptConversationID(resumeID, for: id)
        }
        if let transcript = tombstone.transcriptPath, !transcript.isEmpty,
           transcriptPaths[id] == nil {
            transcriptPaths[id] = transcript
        }
        guard session.agent == .terminal, !session.isSSH, !tombstone.cwd.isEmpty else {
            return
        }
        if session.termiodRemoteHost != nil {
            updateSession(id) { $0.termiodRemoteCwd = tombstone.cwd }
        } else if let directory = Self.existingDirectory(tombstone.cwd) {
            updateSession(id) { $0.lastWorkingDirectory = directory }
        }
    }

    /// Starts again each tab on `route` whose session the host lost, the way it
    /// would start if the person clicked it: same name, same cwd, and the agent's
    /// resume arguments resolved by `termiod`. A tab whose link still exists is
    /// left alone — the link is reattaching on its own. A tab that cannot start
    /// is closed by `applyTermiodStartRefused`.
    ///
    /// Matched by the daemon the tab's PTY lives in, not by the machine it is
    /// about: a plain `ssh` tab runs its PTY in this Mac's daemon.
    func restartLostSessions(
        named names: Set<String>,
        tombstones: [Termiod.SessionTombstone] = [],
        on route: TermiodRoute
    ) {
        guard !names.isEmpty else { return }
        var lostByName: [String: Termiod.SessionTombstone] = [:]
        for tombstone in tombstones where Self.lostReasons.contains(tombstone.reason) {
            if lostByName[tombstone.name] == nil {
                lostByName[tombstone.name] = tombstone
            }
        }
        for session in allSessions
        where names.contains(daemonSessionName(for: session))
            && TermiodRoute(sshAlias: session.termiodRemoteHost).description == route.description
            && termiodLinks[session.id] == nil {
            let name = daemonSessionName(for: session)
            if let tombstone = lostByName[name] {
                adoptLostTombstoneMetadata(tombstone, for: session.id)
            }
            // A surface without a link is a pane parked over the exit the host
            // caused when it stopped. Nothing runs under the name any more, so
            // the pane is dropped without the kill `relaunchSession` sends —
            // that kill could land after the respawn and end it.
            if surfaces[session.id] != nil {
                surfaces[session.id] = nil
                monitors[session.id] = nil
                processSpawnedAt[session.id] = nil
                runtimes[session.id]?.agentExitNotice = nil
                runtimes[session.id]?.connectionNotice = nil
                // `surfaces` is not published; the pane rebuilds on this poke.
                objectWillChange.send()
            }
            restartingSessionIDs.insert(session.id)
            Log.termiod.info("""
            restarting tab \(session.id.uuidString, privacy: .public) \
            whose session the host lost
            """)
            let current = self.session(session.id) ?? session
            _ = surface(for: current)
        }
    }

    // MARK: - Adopting a session the device already had

    /// The daemon handle a roster row is addressed by — its name, or its id for
    /// the rare row without one.
    nonisolated static func daemonKey(_ information: Termiod.SessionInformation) -> String {
        information.name.isEmpty ? information.id : information.name
    }

    /// Takes a session the **device** reports but this app has no row for, and
    /// gives it one — unprompted, from the roster sweep (§D3). A session started
    /// from `termiod` on the box, or left behind by another install that quit,
    /// is a session on that device, and a viewer of that device should reach it
    /// as an ordinary row. The row keeps the name the device gave it
    /// (`termiodSessionName`) instead of being renamed to a fresh uuid, because
    /// the name is how the daemon is asked for that exact PTY.
    ///
    /// Filed in the project whose checkout on this device contains its cwd, else
    /// as a loose terminal — the machine's fallback workspace for another
    /// device, the current workspace's Terminals for this Mac. The selection is
    /// deliberately not moved: nobody clicked anything.
    func adoptDeviceSession(_ information: Termiod.SessionInformation, on device: KnownDevice) {
        var session = Session(title: information.displayLabel, agent: .terminal)
        session.givenTitle = information.givenName
        session.termiodSessionName = Self.daemonKey(information)
        session.termiodDaemonID = information.id.isEmpty ? nil : information.id
        session.termiodRemoteHost = device.alias
        session.deviceID = device.deviceID
        session.termiodRemoteCwd = information.cwd.isEmpty ? nil : information.cwd
        if let projectIndex = hostPlacedProjectIndex(of: information, on: device)
            ?? adoptionProjectIndex(forCwd: information.cwd, on: device) {
            projects[projectIndex].sessions.append(session)
            return
        }
        // A session on this Mac is filed under This Mac, never under the host the
        // selection happens to be on.
        let workspaceID = device.alias.map { deviceWorkspace(for: $0, deviceID: device.deviceID) }
            ?? workspaceForThisMac.id
        guard let index = workspaces.firstIndex(where: { $0.id == workspaceID }) else {
            Log.termiod.error("""
            adopting \(information.name, privacy: .public) found no workspace to file it under
            """)
            return
        }
        workspaces[index].looseSessions.append(session)
    }

    // MARK: - The host's view

    /// Records a host's view and draws the sidebar from it.
    ///
    /// A host that offers `view_import` is drawn from (`drawFromHostView`),
    /// this Mac's own host included. Until its view is seeded, this app seeds
    /// it from its own tree first, so no row is lost.
    ///
    /// An older host that has a view only gets rows: each project registered
    /// on a box, by `termio .` there or by another client, gets one in that
    /// machine's workspace. On this Mac such a host adds nothing.
    func applyHostView(
        _ view: Termiod.HostView, from device: KnownDevice, route: TermiodRoute,
        live: [Termiod.SessionInformation] = [], fromArrangement: Bool = false
    ) {
        let floorKey = Self.floorKey(device, route: route)
        if let floor = hostViewFloors[floorKey], view.revision < floor {
            Log.termiod.info("""
            ignored view \(view.revision, privacy: .public) of \
            \(route.description, privacy: .public): older than \(floor, privacy: .public)
            """)
            return
        }
        hostViews[device.id] = view
        // A view is never older than one already drawn: a roster read before
        // a change this app made carries a view without that change.
        hostViewFloors[floorKey] = max(hostViewFloors[floorKey] ?? 0, view.revision)
        let known = KnownDevice(
            alias: device.alias,
            deviceID: device.deviceID ?? device.alias.flatMap { _ in
                TermiodDeviceRegistry.shared.deviceID(for: route)
            })
        if view.offersImport {
            // The import's own reply stamps the rows; drawn before it, every
            // row would be matched by path alone.
            if hostImports.contains(device.id) { return }
            if view.seeded {
                drawFromHostView(view, on: known, live: live)
                // Once a run: splits made before the host kept arrangements, or
                // by a build that did not push them, reach it now.
                // Once a run, and again whenever a view arrives with changes
                // still unsent, as after a reconnect. Never from a push's own
                // reply, which would retry without end.
                if !fromArrangement, arrangementPush == nil,
                   !arrangementAsked.contains(device.id) || seedingHosts.contains(device.id)
                    || hasPendingArrangement(on: known) {
                    arrangementAsked.insert(device.id)
                    scheduleArrangementPush()
                }
            } else {
                importTree(to: known)
            }
            return
        }
        guard let alias = known.alias else { return }
        let removing = Set((hostProjectsRemoving[device.id] ?? []).map(Self.hostPathKey))
        var added = false
        for hostProject in view.projects
        where projectIndex(forHostPath: hostProject.path, on: known) == nil
            && !removing.contains(Self.hostPathKey(hostProject.path)) {
            projects.append(Project(
                workspaceID: workspace(forDevice: alias, deviceID: known.deviceID),
                name: hostProject.label,
                path: hostProject.path,
                // The same "not a repo we can read" mark `addRemoteProject`
                // gives a checkout on a box.
                branch: "—",
                sessions: []))
            added = true
            Log.termiod.info("""
            project \(hostProject.path, privacy: .public) registered on \
            \(alias, privacy: .public) has a row now
            """)
        }
        if added { persistSoon() }
    }

    // MARK: - Arrangement on the host

    /// Pushes `splitGroups` to every host a beat after the last change, so a
    /// divider drag sends one arrangement rather than one per frame.
    func scheduleArrangementPush(after delay: TimeInterval = 0.4, retry: Int = 0) {
        arrangementPush?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.arrangementPush = nil
                self?.pushArrangements(retry: retry)
            }
        }
        arrangementPush = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// How many times a push that had to leave a group out tries again. A
    /// split's new session reaches its host only once it has spawned, which
    /// can be after the push that wants it grouped.
    private static let arrangementRetries = 5

    /// Makes each host's groups match this app's split groups: the host keeps
    /// the arrangement, so another client, and this app's next launch, see the
    /// splits made here. A group whose sessions run on two machines has no
    /// host to hold it and is left out.
    func pushArrangements(retry: Int = 0) {
        var devices: [String: KnownDevice] = [:]
        var leaves: [String: [Session.ID: ArrangedLeaf]] = [:]
        // A tool tab has no pane on any host yet: its group goes up without it.
        let tools = Set(allSessions.filter(\.isTool).map(\.id))
        for session in allSessions where !session.isTool {
            let device = KnownDevice(alias: session.termiodRemoteHost, deviceID: session.deviceID)
            guard drawsFromHost(device), mayAskHost(device),
                  !hostsWithoutArrange.contains(device.id) else { continue }
            devices[device.id] = device
            leaves[device.id, default: [:]][session.id] = ArrangedLeaf(
                id: session.termiodDaemonID, name: daemonSessionName(for: session))
        }
        let pending = Set(pendingArrangement.keys)
        let stamps = pendingArrangement
        for (key, device) in devices {
            guard let onDevice = leaves[key] else { continue }
            var grouped: Set<Session.ID> = []
            var every: [WantedTree] = []
            var changed: [WantedTree] = []
            for root in splitGroups {
                // A group with a session on another machine has no host to
                // hold it, but its sessions here are not alone either.
                let here = root.leafIDs.filter { onDevice[$0] != nil }
                guard !here.isEmpty else { continue }
                grouped.formUnion(here)
                guard let tree = Self.wantedTree(root, skipping: tools,
                                                 name: { onDevice[$0] != nil ? $0.uuidString : nil })
                else { continue }
                every.append(tree)
                if !pending.isDisjoint(with: here) { changed.append(tree) }
            }
            let alone = onDevice.keys.filter { !grouped.contains($0) && pending.contains($0) }
                .map(\.uuidString)
            let byKey = Dictionary(uniqueKeysWithValues: onDevice.map { ($0.key.uuidString, $0.value) })
            let touched = stamps.filter { onDevice[$0.key] != nil }
            let route = device.route
            let (everyTree, changedTrees) = (every, changed)
            let seeding = seedingHosts.contains(key)
            Self.arrangeQueue.async { [weak self] in
                var leftOut = false
                var migrating = false
                let outcome = Result {
                    try Termiod.arrangeHost(route: route) { sessions, view in
                        let resolve = ArrangedLeaf.resolver(byKey, live: sessions.sessions)
                        // Before any client arranged here, this app's whole
                        // arrangement seeds the host; after, only its changes.
                        // A host from before the flag cannot say, and is never seeded.
                        migrating = seeding || view.arranged == false
                        let wanted = migrating ? everyTree : changedTrees
                        let resolved = wanted.compactMap { $0.renamed(resolve) }
                        let plan = HostArrangement.plan(
                            wanted: resolved, alone: alone.compactMap(resolve), in: view)
                        leftOut = resolved.count < wanted.count || !plan.complete
                        return plan.steps
                    }
                }
                let incomplete = leftOut
                let seeded = migrating
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        let failed: Bool
                        switch outcome {
                        case .success(let reply?): failed = reply.stopped
                        case .success(nil): failed = false
                        case .failure: failed = true
                        }
                        if seeded, incomplete || failed { self.seedingHosts.insert(device.id) }
                        if !incomplete, !failed {
                            // Only a seed ends a seed: a push of changes alone
                            // says nothing about the rest of the saved layout.
                            if seeded { self.seedingHosts.remove(device.id) }
                            self.arrangedHosts.insert(device.id)
                            for (session, stamp) in touched where self.pendingArrangement[session] == stamp {
                                self.pendingArrangement[session] = nil
                            }
                        } else if retry < Self.arrangementRetries, self.arrangementPush == nil {
                            // Only when no newer push is waiting: that one asks again anyway.
                            self.scheduleArrangementPush(after: Double(retry + 1), retry: retry + 1)
                        }
                        switch outcome {
                        case .success(let reply?):
                            self.applyHostView(reply.view, from: device, route: route,
                                               live: reply.sessions.sessions.filter(\.alive),
                                               fromArrangement: true)
                        case .success(nil):
                            self.hostsWithoutArrange.insert(device.id)
                        case .failure(let error):
                            Log.termiod.error("""
                            arranging \(route.description, privacy: .public) failed: \
                            \(error.localizedDescription, privacy: .public)
                            """)
                        }
                    }
                }
            }
        }
    }

    /// Whether a change made here to a session on `device` has not reached it.
    func hasPendingArrangement(on device: KnownDevice) -> Bool {
        pendingArrangement.keys.contains { id in
            session(id).map { KnownDevice(alias: $0.termiodRemoteHost, deviceID: $0.deviceID).id == device.id }
                ?? false
        }
    }

    /// Records the sessions a change to `splitGroups` touched: every leaf of a
    /// group that is new, gone, or reshaped.
    func noteArrangementChange(from old: [SplitNode]) {
        arrangementGeneration += 1
        // A tool tab has no pane on a host, so no push would ever clear its stamp.
        for tree in old where !splitGroups.contains(tree) {
            for id in tree.leafIDs where session(id)?.isTool != true {
                pendingArrangement[id] = arrangementGeneration
            }
        }
        for tree in splitGroups where !old.contains(tree) {
            for id in tree.leafIDs where session(id)?.isTool != true {
                pendingArrangement[id] = arrangementGeneration
            }
        }
    }

    /// One queue: two pushes reach a host in the order they were made, so the
    /// last arrangement wins.
    private static let arrangeQueue = DispatchQueue(label: "sh.termio.host-arrangement", qos: .userInitiated)

    /// A split group as its host should hold it, or nil when a leaf is not on
    /// that host.
    /// Leaves in `skipping` are left out, and a split that loses a whole side
    /// becomes its other side.
    static func wantedTree(_ node: SplitNode, skipping: Set<Session.ID> = [],
                           name: (Session.ID) -> String?) -> WantedTree? {
        switch node {
        case .leaf(let id):
            guard !skipping.contains(id) else { return nil }
            return name(id).map(WantedTree.session)
        case .split(let branch):
            let firstGone = branch.first.leafIDs.allSatisfy(skipping.contains)
            let secondGone = branch.second.leafIDs.allSatisfy(skipping.contains)
            if firstGone && secondGone { return nil }
            if firstGone { return wantedTree(branch.second, skipping: skipping, name: name) }
            if secondGone { return wantedTree(branch.first, skipping: skipping, name: name) }
            guard let before = wantedTree(branch.first, skipping: skipping, name: name),
                  let after = wantedTree(branch.second, skipping: skipping, name: name) else { return nil }
            return .split(id: "split:" + branch.id.uuidString.lowercased(),
                          direction: branch.direction == .horizontal ? "right" : "down",
                          ratio: branch.ratio, pinned: branch.pinned,
                          before: before, after: after)
        }
    }

    /// What a host's revision floor is keyed by: the machine once a handshake
    /// named it, so two aliases of one box share one floor, and the alias
    /// before that.
    static func floorKey(_ device: KnownDevice, route: TermiodRoute) -> String {
        guard device.alias != nil else { return device.id }
        return device.deviceID ?? TermiodDeviceRegistry.shared.deviceID(for: route) ?? device.id
    }

    /// The workspaces on `device`: for this Mac, the ones with no alias.
    func workspaceIDs(on device: KnownDevice) -> Set<Workspace.ID> {
        Set(workspaces.filter { workspace in
            if let alias = device.alias {
                return workspace.isOn(alias: alias, device: device.deviceID)
            }
            return workspace.deviceAlias == nil
        }.map(\.id))
    }

    /// This app's tree for one machine, as `view_import` takes it: the rows
    /// in `projects` and the loose sessions of `workspaces`, in sidebar order.
    /// Sessions that share a split group share a group; every other session
    /// is a group of its own.
    nonisolated static func viewImport(
        projects: [Project], workspaces: [Workspace], splitGroups: [SplitNode],
        name: (Session) -> String
    ) -> Termiod.ViewImport {
        func groups(of sessions: [Session]) -> [Termiod.ViewImport.Group] {
            let byID = Dictionary(sessions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            var grouped: Set<Session.ID> = []
            var result: [Termiod.ViewImport.Group] = []
            for session in sessions where !grouped.contains(session.id) {
                let members = splitGroups.first { $0.contains(session.id) }?
                    .leafIDs.filter { byID[$0] != nil } ?? [session.id]
                grouped.formUnion(members)
                result.append(.init(sessions: members.compactMap { byID[$0].map(name) }))
            }
            return result
        }
        return Termiod.ViewImport(
            projects: projects.map { project in
                Termiod.ViewImport.Project(
                    path: project.path, label: project.name, pinned: project.pinned,
                    groups: groups(of: project.sessions.filter { !$0.isTool }))
            },
            loose: workspaces.flatMap { groups(of: $0.looseSessions.filter { !$0.isTool }) })
    }

    /// Seeds `device`'s view from this app's tree for it, once. A host that is
    /// already seeded keeps its own view, and this app draws that instead.
    /// `state.json` is copied aside first, as the recovery path.
    func importTree(to device: KnownDevice) {
        guard mayAskHost(device), !hostImports.contains(device.id) else { return }
        hostImports.insert(device.id)
        let onDevice = workspaceIDs(on: device)
        let rows = projects.filter { onDevice.contains($0.workspaceID) }
        let tree = Self.viewImport(
            projects: rows, workspaces: workspaces.filter { onDevice.contains($0.id) },
            splitGroups: splitGroups, name: daemonSessionName(for:))
        let rowIDs = rows.map(\.id)
        let rowNames = rows.map { ($0.path, $0.name) }
        let route = device.route
        StateFile().keepCopyBeforeView()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let outcome = Result { try Termiod.importView(route: route, tree: tree) }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.hostImports.remove(device.id)
                    switch outcome {
                    case .success(let (ids, sessions, view)):
                        if let ids {
                            for ((rowID, hostID), (path, name)) in zip(zip(rowIDs, ids), rowNames) {
                                guard let index = self.projects.firstIndex(where: { $0.id == rowID })
                                else {
                                    // Removed while the import ran: Remove
                                    // Project found nothing on the host then.
                                    self.removeHostProject(
                                        path: path, hostID: hostID, name: name,
                                        closing: ([], []), quiet: true, on: device)
                                    continue
                                }
                                self.projects[index].hostProjectID = hostID
                                self.projects[index].hostSeed = view.seed
                            }
                            Log.termiod.info("""
                            seeded the view of \(route.description, privacy: .public) \
                            with \(ids.count, privacy: .public) projects
                            """)
                        } else {
                            Log.termiod.info("""
                            the view of \(route.description, privacy: .public) was already \
                            seeded; drawing the host's own
                            """)
                        }
                        self.applyHostView(
                            view, from: device, route: route,
                            live: sessions.sessions.filter(\.alive))
                    case .failure(let error):
                        Log.termiod.error("""
                        seeding the view of \(route.description, privacy: .public) failed: \
                        \(error.localizedDescription, privacy: .public)
                        """)
                    }
                }
            }
        }
    }

    /// Draws one machine's rows from its host's view. The host owns which
    /// projects exist, their order, labels and pins, and which project each
    /// live session sits in. This app keeps only what the view does not hold:
    /// each session's agent, titles and resume state, and rows for sessions
    /// that are not running.
    ///
    /// A row the host never had, such as one an older build added, is
    /// registered with `project_add` rather than dropped. A row the host had
    /// and no longer has was removed elsewhere, and goes.
    ///
    /// A live session is never moved out of a project into a loose group. No
    /// op does that before arrangement lands, and a session opened while the
    /// import ran can be placed loose by its cwd for a moment.
    func drawFromHostView(
        _ view: Termiod.HostView, on device: KnownDevice, live: [Termiod.SessionInformation]
    ) {
        let onDevice = workspaceIDs(on: device)
        let removing = Set(hostProjectsRemoving[device.id] ?? [])
        let removingPaths = Set(removing.map(Self.hostPathKey))
        let before = projects
        var rowFor: [String: Project.ID] = [:]
        var created: [Project.ID] = []

        // Ids from another seed: the view was lost and seeded again, by this
        // app or another. They say nothing about what was removed.
        for index in projects.indices
        where onDevice.contains(projects[index].workspaceID)
            && projects[index].hostProjectID != nil && projects[index].hostSeed != view.seed {
            projects[index].hostProjectID = nil
            projects[index].hostSeed = nil
            // Asked again: the answer it had belongs to the old seed.
            hostRegistrations.remove(projects[index].id)
        }

        // A row this app has not registered may be the host's project under
        // another spelling: `project_add` answers which. Until every such
        // row has asked, no row is made from the view, or it would be a
        // second row for the same folder.
        let unregistered = projects.filter {
            onDevice.contains($0.workspaceID) && $0.hostProjectID == nil
        }
        let mayCreate = unregistered.allSatisfy {
            hostRegistrations.contains($0.id) && !hostRegistrationsPending.contains($0.id)
        }
        for hostProject in view.projects
        where !removing.contains(hostProject.id)
            && !removingPaths.contains(Self.hostPathKey(hostProject.path)) {
            let wanted = Self.hostPathKey(hostProject.path)
            let index = projects.firstIndex {
                onDevice.contains($0.workspaceID) && $0.hostProjectID == hostProject.id
            } ?? projects.firstIndex {
                onDevice.contains($0.workspaceID) && $0.hostProjectID == nil
                    && Self.hostPathKey(sameFolderKey($0.path, on: device)) == wanted
            }
            if let index {
                if projects[index].hostProjectID != hostProject.id {
                    projects[index].hostProjectID = hostProject.id
                    projects[index].hostSeed = view.seed
                    // First matched: a pin set here before the host knew the
                    // row is the newer word.
                    pushPin(of: index, against: hostProject, on: device)
                }
                if projects[index].name != hostProject.label { projects[index].name = hostProject.label }
                if projects[index].pinned != hostProject.pinned {
                    projects[index].pinned = hostProject.pinned
                }
                rowFor[hostProject.id] = projects[index].id
                continue
            }
            // A project here that was cloned to the box at that path is the
            // row for the box's project; it stays filed where it is.
            if let alias = device.alias, let clone = projects.first(where: {
                $0.remoteCheckout(device: device.deviceID, alias: alias)
                    .map(Self.hostPathKey) == wanted
            }) {
                rowFor[hostProject.id] = clone.id
                continue
            }
            guard mayCreate else { continue }
            var project = Project(
                workspaceID: device.alias.map { workspace(forDevice: $0, deviceID: device.deviceID) }
                    ?? workspaceForThisMac.id,
                name: hostProject.label,
                path: hostProject.path,
                // The same "not a repo we can read" mark a plain folder gets,
                // until git is asked on this Mac.
                branch: "—",
                sessions: [])
            project.pinned = hostProject.pinned
            project.hostProjectID = hostProject.id
            project.hostSeed = view.seed
            projects.append(project)
            rowFor[hostProject.id] = project.id
            created.append(project.id)
            Log.termiod.info("""
            project \(hostProject.path, privacy: .public) on \(device.name, privacy: .public) \
            has a row now
            """)
        }

        fileLiveSessions(by: view, rowFor: rowFor, on: device, live: live)

        let hostIDs = Set(view.projects.map(\.id))
        let gone = projects.filter {
            onDevice.contains($0.workspaceID)
                && $0.hostProjectID.map { !hostIDs.contains($0) && !removing.contains($0) } == true
        }
        let liveNames = Set(live.filter(\.alive).map(Self.daemonKey))
        for project in gone {
            Log.termiod.info("""
            project \(project.path, privacy: .public) was removed from \
            \(device.name, privacy: .public); its row goes
            """)
            // A session the host did not place there is still running. It
            // keeps a row, loose, and its link.
            // A session that runs on another machine, in a project here
            // cloned there, is not this host's to end either.
            for session in project.sessions
            where liveNames.contains(daemonSessionName(for: session))
                || !isAuthored(session, for: device) {
                moveSessionLoose(session.id, from: project)
            }
            dropProjectRow(project.id)
        }

        if hostMovesInFlight[device.id, default: 0] == 0 {
            orderRows(on: onDevice, as: view.projects.compactMap { rowFor[$0.id] })
        }

        for project in projects
        where onDevice.contains(project.workspaceID) && project.hostProjectID == nil
            && !removingPaths.contains(Self.hostPathKey(project.path)) {
            registerRow(project, on: device)
        }

        if device.isLocal {
            for id in created {
                if let project = projects.first(where: { $0.id == id }) {
                    resolveBranchLabel(for: id, at: project.path)
                }
            }
        }
        if projects != before { persistSoon() }
    }

    /// Moves each live session's row into the project the host placed it in,
    /// only from one registered row of this machine to another. A session in a
    /// loose group, in a row not yet registered, or in a project here cloned
    /// to the box stays: the host placed it by its cwd, not by its row, and
    /// no op of this phase moves a pane.
    private func fileLiveSessions(
        by view: Termiod.HostView, rowFor: [String: Project.ID], on device: KnownDevice,
        live: [Termiod.SessionInformation]
    ) {
        var idByName: [String: String] = [:]
        for information in live where information.alive && !information.id.isEmpty {
            idByName[Self.daemonKey(information)] = information.id
        }
        let placed = view.projectBySession
        let onDevice = workspaceIDs(on: device)
        let registered = Set(view.projects.map(\.id))
        for session in allSessions where isAuthored(session, for: device) {
            guard let id = idByName[daemonSessionName(for: session)],
                  let hostProject = placed[id],
                  let target = rowFor[hostProject.id],
                  projects.first(where: { $0.id == target })
                    .map({ onDevice.contains($0.workspaceID) }) == true,
                  let current = projects.first(where: { $0.sessions.contains { $0.id == session.id } }),
                  onDevice.contains(current.workspaceID),
                  let currentHostID = current.hostProjectID, registered.contains(currentHostID),
                  current.id != target, currentHostID != hostProject.id
            else { continue }
            moveSession(session.id, toProject: target)
        }
    }

    /// Takes a session out of wherever it is filed and appends it to a
    /// project's sessions. The surface is keyed by the session's id and stays.
    private func moveSession(_ id: Session.ID, toProject target: Project.ID) {
        guard projects.contains(where: { $0.id == target }) else { return }
        var moved: Session?
        for index in projects.indices {
            if let at = projects[index].sessions.firstIndex(where: { $0.id == id }) {
                moved = projects[index].sessions.remove(at: at)
            }
        }
        for index in workspaces.indices {
            if let at = workspaces[index].looseSessions.firstIndex(where: { $0.id == id }) {
                moved = workspaces[index].looseSessions.remove(at: at)
            }
        }
        guard let moved, let index = projects.firstIndex(where: { $0.id == target }) else { return }
        projects[index].sessions.append(moved)
        followSelectionAcrossHosts(id)
    }

    /// A refiled tab can change host without the selection changing, so the verbs follow
    /// it here; the sidebar already does, through the window's selection.
    private func followSelectionAcrossHosts(_ id: Session.ID) {
        guard id == selectedSessionID else { return }
        enterWorkspace(of: id)
        if let host = workspace(for: id) { lastHostSelection[host.id] = id }
    }

    /// Takes a session out of a project row into its workspace's loose
    /// sessions.
    /// A session on another machine goes to a workspace on that machine.
    private func moveSessionLoose(_ id: Session.ID, from project: Project) {
        guard let row = projects.firstIndex(where: { $0.id == project.id }),
              let at = projects[row].sessions.firstIndex(where: { $0.id == id })
        else { return }
        let moving = projects[row].sessions[at]
        let owner = moving.termiodRemoteHost.map {
            workspace(forDevice: $0, deviceID: moving.deviceID)
        } ?? project.workspaceID
        guard let workspace = workspaces.firstIndex(where: { $0.id == owner }) else { return }
        workspaces[workspace].looseSessions.append(projects[row].sessions.remove(at: at))
        followSelectionAcrossHosts(id)
    }

    /// Puts the rows of one machine's workspaces in the host's order, in the
    /// slots they already take in `projects`. Rows the host does not list keep
    /// their places after the ones it does.
    private func orderRows(on onDevice: Set<Workspace.ID>, as order: [Project.ID]) {
        let slots = projects.indices.filter { onDevice.contains(projects[$0].workspaceID) }
        let rank = Dictionary(order.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        let rows = slots.map { projects[$0] }
        let ordered = rows.enumerated().sorted { left, right in
            let leftRank = rank[left.element.id] ?? Int.max
            let rightRank = rank[right.element.id] ?? Int.max
            return leftRank == rightRank ? left.offset < right.offset : leftRank < rightRank
        }.map(\.element)
        guard ordered.map(\.id) != rows.map(\.id) else { return }
        for (slot, row) in zip(slots, ordered) { projects[slot] = row }
    }

    /// Removes a row the host no longer has. The host ended its sessions when
    /// it removed the project, so nothing is killed here; the surfaces go.
    private func dropProjectRow(_ id: Project.ID) {
        guard let index = projects.firstIndex(where: { $0.id == id }) else { return }
        let removed = projects[index].sessions
        let removedIDs = Set(removed.map(\.id))
        if removed.contains(where: { $0.tool == .setup }) { setupDidClose() }
        for session in removed {
            surfaces[session.id] = nil
            monitors[session.id] = nil
            removeRuntime(for: session.id)
            processSpawnedAt[session.id] = nil
            transcriptPaths[session.id] = nil
            clearActivityTracking(for: session.id)
        }
        projects.remove(at: index)
        pruneSessionsFromSplit(removedIDs)
        if let selected = selectedSessionID, removedIDs.contains(selected) {
            selectedSessionID = sessions(inWorkspace: currentWorkspace.id).first?.id
        }
    }

    /// A row's path the way this machine's host spells it, as far as this Mac
    /// can tell: through `realpath` here, as the host does it, which keeps
    /// `/private`; as written for a box, whose links this Mac cannot see.
    private func sameFolderKey(_ path: String, on device: KnownDevice) -> String {
        guard device.isLocal, let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// Registers a row the host has never had, once per run.
    private func registerRow(_ project: Project, on device: KnownDevice) {
        guard !hostRegistrations.contains(project.id) else { return }
        hostRegistrations.insert(project.id)
        hostRegistrationsPending.insert(project.id)
        addHostProject(path: project.path, name: project.name, on: device) { [weak self] _ in
            guard let self else { return }
            self.hostRegistrationsPending.remove(project.id)
            // The reply drew the view while this row was still pending; draw
            // it again, now that every row may have asked. A turn later, so a
            // refusal answered at once never re-enters the draw that asked.
            DispatchQueue.main.async {
                MainActor.assumeIsolated { [weak self] in
                    guard let self, let view = self.hostViews[device.id] else { return }
                    self.applyHostView(
                        view, from: device, route: device.route,
                        live: self.rosterFetches[device.route.description]?.answer?.live ?? [])
                }
            }
        }
    }

    /// Whether this app draws `device`'s rows from its host's view and authors
    /// changes there.
    func drawsFromHost(_ device: KnownDevice) -> Bool {
        guard let view = hostViews[device.id] else { return false }
        return view.offersImport && view.seeded
    }

    /// Registers `path` as a project on `device`'s host and draws the row from
    /// the view that comes back. `then` gets the row, or `nil` when the host
    /// refused or could not be reached; the caller decides what that means.
    func addHostProject(
        path: String, name: String, on device: KnownDevice,
        then: @escaping @MainActor (Project.ID?) -> Void
    ) {
        guard mayAskHost(device) else {
            then(nil)
            return
        }
        let route = device.route
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let outcome = Result {
                try Termiod.addHostProject(route: route, path: path, label: name)
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    switch outcome {
                    case .success(let (hostID, sessions, view)):
                        // A row this app already has at that path takes the id
                        // first, so the view does not draw a second one.
                        let onDevice = self.workspaceIDs(on: device)
                        if let index = self.projects.firstIndex(where: {
                            onDevice.contains($0.workspaceID) && $0.hostProjectID == nil
                                && $0.path == path
                        }) {
                            self.projects[index].hostProjectID = hostID
                            self.projects[index].hostSeed = view.seed
                            if let hostProject = view.projects.first(where: { $0.id == hostID }) {
                                self.pushPin(of: index, against: hostProject, on: device)
                            }
                        }
                        self.applyHostView(
                            view, from: device, route: route,
                            live: sessions.sessions.filter(\.alive))
                        then(self.projects.first {
                            onDevice.contains($0.workspaceID) && $0.hostProjectID == hostID
                        }?.id)
                    case .failure(let error):
                        Log.termiod.error("""
                        registering \(path, privacy: .public) on \
                        \(route.description, privacy: .public) failed: \
                        \(error.localizedDescription, privacy: .public)
                        """)
                        then(nil)
                    }
                }
            }
        }
    }

    /// Pins or unpins a row on its host, and draws the view that comes back.
    /// The row flips at once; a host that refuses puts it back on the next
    /// view.
    func setHostPinned(_ project: Project, pinned: Bool, on device: KnownDevice) {
        guard mayAskHost(device), let hostID = project.hostProjectID else { return }
        let route = device.route
        // One queue: two quick toggles reach the host in the order they were
        // made, so the last one wins.
        Self.pinQueue.async { [weak self] in
            let outcome = Result {
                try Termiod.setHostProject(route: route, project: hostID, pinned: pinned)
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    switch outcome {
                    case .success(let (sessions, view)):
                        self.applyHostView(
                            view, from: device, route: route,
                            live: sessions.sessions.filter(\.alive))
                    case .failure(let error):
                        Log.termiod.error("""
                        pinning \(project.path, privacy: .public) on \
                        \(route.description, privacy: .public) failed: \
                        \(error.localizedDescription, privacy: .public)
                        """)
                    }
                }
            }
        }
    }

    /// Moves a row on its host, and draws the view that comes back. The row
    /// moves at once; a host that refuses, or is too old to take a move, puts it
    /// back on the next view.
    func setHostOrder(_ project: Project, hostID: String, before: String?, on device: KnownDevice) {
        guard mayAskHost(device) else { return }
        let route = device.route
        hostMovesInFlight[device.id, default: 0] += 1
        // The pins' queue: a pin and a move reach the host in the order they were made.
        Self.pinQueue.async { [weak self] in
            let outcome = Result {
                try Termiod.moveHostProject(route: route, project: hostID, before: before)
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    let left = self.hostMovesInFlight[device.id, default: 1] - 1
                    self.hostMovesInFlight[device.id] = left > 0 ? left : nil
                    switch outcome {
                    case .success(let (sessions, view)):
                        self.applyHostView(
                            view, from: device, route: route,
                            live: sessions.sessions.filter(\.alive))
                    case .failure(let error):
                        Log.termiod.error("""
                        moving \(project.path, privacy: .public) on \
                        \(route.description, privacy: .public) failed: \
                        \(error.localizedDescription, privacy: .public)
                        """)
                    }
                }
            }
        }
    }

    private static let pinQueue = DispatchQueue(label: "sh.termio.host-pins", qos: .userInitiated)

    /// Sends a row's pin to its host when the two disagree, and keeps the
    /// host's copy agreeing until the reply is drawn.
    private func pushPin(of index: Int, against hostProject: Termiod.HostView.Project,
                         on device: KnownDevice) {
        guard projects[index].pinned != hostProject.pinned else { return }
        setHostPinned(projects[index], pinned: projects[index].pinned, on: device)
    }

    /// The machine a row is on, when this app draws that machine's rows from
    /// its host.
    func hostDevice(of project: Project) -> KnownDevice? {
        guard let workspace = workspace(owning: project) else { return nil }
        let device = workspace.knownDevice ?? .thisMac
        return drawsFromHost(device) ? device : nil
    }

    /// Whether this process may talk to `device`'s host. Under `swift test`
    /// only a test that pointed `TERMIOD_SOCK` at its own daemon may, and only
    /// this Mac, and only with `TERMIO_TEST_OWN_DAEMON` set beside it: a test
    /// must never seed or change the user's real view.
    func mayAskHost(_ device: KnownDevice) -> Bool {
        guard AppChannel.isRunningTests else { return true }
        return device.isLocal && getenv("TERMIOD_SOCK") != nil
            && getenv("TERMIO_TEST_OWN_DAEMON") != nil
    }

    /// Where the host files a session's pane: the project of the row it sits
    /// in, or a loose group for a loose row. `nil` lets the host place it by
    /// its cwd, for a host this app does not draw from or a row it has not
    /// registered yet.
    func hostPlace(for session: Session) -> Termiod.Place? {
        let device = KnownDevice(alias: session.termiodRemoteHost, deviceID: session.deviceID)
        let row = projects.first(where: { $0.sessions.contains { $0.id == session.id } })
        guard let view = hostViews[device.id] else {
            // No view yet this run, as at launch: the id this row kept from
            // its last run says where it goes. A host without `view_import`
            // ignores `place`, and one that no longer has the project places
            // the session by its cwd.
            guard let row else { return .loose }
            guard workspaceIDs(on: device).contains(row.workspaceID) else { return nil }
            return row.hostProjectID.map(Termiod.Place.project)
        }
        guard view.offersImport else { return nil }
        guard let row else { return .loose }
        if workspaceIDs(on: device).contains(row.workspaceID) {
            return row.hostProjectID.map(Termiod.Place.project)
        }
        // A project here cloned to the box: the box's project at that path.
        guard let alias = device.alias,
              let checkout = row.remoteCheckout(device: device.deviceID, alias: alias)
        else { return nil }
        let wanted = Self.hostPathKey(checkout)
        return view.projects.first { Self.hostPathKey($0.path) == wanted }
            .map { Termiod.Place.project($0.id) }
    }

    /// A path on another machine, compared as text: `.` and `..` collapsed,
    /// repeated and trailing slashes dropped. Never through this Mac's
    /// filesystem, which knows nothing of that machine's symlinks.
    nonisolated static func hostPathKey(_ path: String) -> String {
        var parts: [Substring] = []
        for part in path.split(separator: "/", omittingEmptySubsequences: true) {
            switch part {
            case ".": continue
            case "..": if !parts.isEmpty { parts.removeLast() }
            default: parts.append(part)
            }
        }
        return "/" + parts.joined(separator: "/")
    }

    /// The project row for a checkout the host knows at `path`: a project filed
    /// on that machine at that path, or a project here that was cloned there.
    func projectIndex(
        forHostPath path: String, id hostID: String? = nil, on device: KnownDevice
    ) -> Int? {
        if let hostID {
            let onDevice = workspaceIDs(on: device)
            if let index = projects.firstIndex(where: {
                $0.hostProjectID == hostID && onDevice.contains($0.workspaceID)
            }) {
                return index
            }
        }
        guard let alias = device.alias else { return nil }
        let wanted = Self.hostPathKey(path)
        func same(_ other: String?) -> Bool {
            guard let other, !other.isEmpty else { return false }
            return Self.hostPathKey(other) == wanted
        }
        return projects.firstIndex { project in
            (same(project.path)
                && workspace(owning: project)?.isOn(alias: alias, device: device.deviceID) == true)
                || same(project.remoteCheckout(device: device.deviceID, alias: alias))
        }
    }

    /// What removing a row at `path` does to the host's project there.
    enum HostProjectRemoval: Equatable {
        /// The host has no project there.
        case none
        /// Remove this project; only sessions in `closing` are placed in it.
        case remove(String)
        /// These live sessions outside `closing` are placed in the project.
        case others(String, [String])
    }

    nonisolated static func hostProjectRemoval(
        at path: String, id hostID: String? = nil, in view: Termiod.HostView,
        live: Set<String>, closing: Set<String>
    ) -> HostProjectRemoval {
        let wanted = hostPathKey(path)
        guard let hostProject = view.projects.first(where: { $0.id == hostID })
            ?? view.projects.first(where: { hostPathKey($0.path) == wanted })
        else { return .none }
        let others = Set(hostProject.sessions).intersection(live).subtracting(closing)
        return others.isEmpty ? .remove(hostProject.id) : .others(hostProject.id, others.sorted())
    }

    /// A host's live sessions, daemon id to daemon name, and its view, read
    /// together for one decision.
    typealias HostSnapshot = (live: [String: String], view: Termiod.HostView)

    nonisolated static func liveNames(_ sessions: [Termiod.SessionInformation]) -> [String: String] {
        var names: [String: String] = [:]
        for information in sessions where information.alive {
            names[information.id] = daemonKey(information)
        }
        return names
    }

    /// The last view and roster this app has of a host.
    func hostSnapshot(of device: KnownDevice) -> HostSnapshot? {
        guard let view = hostViews[device.id] else { return nil }
        return (Self.liveNames(rosterFetches[device.route.description]?.answer?.live ?? []), view)
    }

    /// The project the host placed this session in, when the host has a view
    /// and the session's pane is inside one of its projects.
    private func hostPlacedProjectIndex(
        of information: Termiod.SessionInformation, on device: KnownDevice
    ) -> Int? {
        guard !information.id.isEmpty,
              let view = hostViews[device.id],
              let hostProject = view.projectBySession[information.id]
        else { return nil }
        return projectIndex(forHostPath: hostProject.path, id: hostProject.id, on: device)
    }

    /// Removes the host's own record of a project whose row was just removed,
    /// so the next roster does not bring the row back. `closing` names every
    /// session the user agreed to end, by daemon id and by daemon name: a row
    /// can be between ids, and the fresh roster maps its name to one.
    ///
    /// Decided on a fresh read, over the same connection as the removal. A
    /// host that knows `only` checks it again when it acts. A host from before
    /// `only` (v0.66.0) does not, and a session started on the box between the
    /// read and the removal is killed there.
    ///
    /// When other live sessions are placed in the project, the host keeps it
    /// and the row comes back with the next roster. `quiet` keeps that silent,
    /// for a caller that confirmed a larger removal; otherwise the user is
    /// told. Any other failure is logged only, as a journaled kill is.
    func removeHostProject(
        path: String, hostID: String? = nil, name: String,
        closing: (ids: Set<String>, names: Set<String>),
        quiet: Bool, on device: KnownDevice
    ) {
        let route = device.route
        let key = device.id
        let machine = device.name
        // The id too: this Mac's own host spells a path its canonical way,
        // which need not be the row's.
        guard mayAskHost(device) else { return }
        let guards = [path] + (hostID.map { [$0] } ?? [])
        hostProjectsRemoving[key, default: []].append(contentsOf: guards)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var revision: UInt64?
            var refused = false
            do {
                revision = try Termiod.removeHostProject(route: route) { sessions, view in
                    var only = closing.ids
                    for information in sessions.sessions where closing.names.contains(
                        Self.daemonKey(information)) {
                        only.insert(information.id)
                    }
                    let live = Set(sessions.sessions.filter(\.alive).map(\.id))
                    switch Self.hostProjectRemoval(
                        at: path, id: hostID, in: view, live: live, closing: only) {
                    case .none:
                        return nil
                    case .remove(let project):
                        return (project, only)
                    case .others:
                        throw Termiod.HostProjectConflict()
                    }
                }
            } catch is Termiod.HostProjectConflict {
                refused = !quiet
                Log.termiod.info("""
                kept project \(path, privacy: .public) on \(route.description, privacy: .public): \
                other live sessions are placed in it
                """)
            } catch {
                Log.termiod.error("""
                removing project \(path, privacy: .public) from \
                \(route.description, privacy: .public) failed: \
                \(error.localizedDescription, privacy: .public)
                """)
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    for entry in guards {
                        if let index = self.hostProjectsRemoving[key]?.firstIndex(of: entry) {
                            self.hostProjectsRemoving[key]?.remove(at: index)
                        }
                    }
                    if let revision {
                        let floorKey = Self.floorKey(device, route: route)
                        self.hostViewFloors[floorKey] = max(
                            self.hostViewFloors[floorKey] ?? 0, revision)
                    }
                    if refused {
                        let alert = NSAlert()
                        alert.messageText = localized("Couldn’t remove “\(name)” from \(machine)")
                        alert.informativeText = localized(
                            "Other tabs are running in this project. Close them, then remove the project again.")
                        alert.alertStyle = .warning
                        alert.runModal()
                    }
                }
            }
        }
    }

    /// The project an adopted session files under: the one whose root **on the
    /// adopting device** contains the session's cwd, deepest root winning when
    /// checkouts nest. Roots are read per device — a local project answers with
    /// its path, a project cloned to the device with its recorded
    /// checkout — because matching a device's cwd against another machine's
    /// paths is how a row lands in the wrong repo.
    private func adoptionProjectIndex(forCwd cwd: String, on device: KnownDevice) -> Int? {
        guard !cwd.isEmpty else { return nil }
        var best: (index: Int, rootLength: Int)?
        for (index, project) in projects.enumerated() {
            let projectWorkspace = workspaces.first { $0.id == project.workspaceID }
            var roots: [String] = []
            if device.isLocal {
                // A project filed under a machine's workspace names a path over
                // there, not here.
                guard projectWorkspace?.deviceAlias == nil else { continue }
                roots.append(project.path)
            } else if let alias = device.alias {
                if let checkout = project.remoteCheckout(device: device.deviceID, alias: alias) {
                    roots.append(checkout)
                }
                if projectWorkspace?.deviceAlias == alias {
                    roots.append(project.path)
                }
            }
            for root in roots where Self.path(cwd, isInside: root) {
                if root.count > (best?.rootLength ?? -1) {
                    best = (index, root.count)
                }
            }
        }
        return best?.index
    }

    /// Whether `path` is `root` itself or lives under it, by whole path
    /// components — `/code/termio-worktrees` is not inside `/code/termio`.
    nonisolated static func path(_ path: String, isInside root: String) -> Bool {
        guard !root.isEmpty, !path.isEmpty else { return false }
        let standardizedPath = (path as NSString).standardizingPath
        let standardizedRoot = (root as NSString).standardizingPath
        if standardizedPath == standardizedRoot { return true }
        let prefix = standardizedRoot.hasSuffix("/") ? standardizedRoot : standardizedRoot + "/"
        return standardizedPath.hasPrefix(prefix)
    }

    // MARK: - Name-addressed destroy (RFC 20260830 §D1)

    /// Destroys a session's daemon side. The `(daemon name, route)` pair is the
    /// destroy capability; the link is a live attachment — an optimization,
    /// never a prerequisite — so a row restored after relaunch, closed from the
    /// CLI or the phone without ever rendering, or torn down after the exit path
    /// nil'd its link, still kills the process it names. A link that is in the
    /// middle of reconnecting is retired by the kill below, so closing a session
    /// on a box that is gone stops the retrying too.
    ///
    /// `rememberClosed` writes the name into the closed-session journal first,
    /// which is what makes the kill durable: an unreachable route or a crash
    /// between the journal write and the kill is settled by the next roster
    /// sweep for that route (`reconcileExternalSessions`). A respawn-in-place
    /// passes `false` — it reuses the same daemon name, and a journaled name
    /// would have the sweep kill the replacement.
    func destroyDaemonSession(for session: Session, rememberClosed: Bool) {
        let name = daemonSessionName(for: session)
        if rememberClosed {
            journalClosedSession(
                named: name, sshAlias: session.termiodRemoteHost, deviceID: session.deviceID,
                daemonID: session.termiodDaemonID)
        }
        if let link = termiodLinks[session.id] {
            link.killAndClose(daemonID: session.termiodDaemonID)
        } else {
            Termiod.killSession(
                target: name,
                daemonID: session.termiodDaemonID,
                route: TermiodRoute(sshAlias: session.termiodRemoteHost))
        }
        termiodLinks[session.id] = nil
    }

    /// How many closed-session records are kept. Far above what a session tree
    /// can hold; the bound only stops a pathological state file from growing
    /// without limit.
    private static let closedSessionJournalCapacity = 200

    /// Records a destroyed daemon session, newest last, evicting the oldest
    /// past capacity. One record per `(name, sshAlias)` — re-closing on the
    /// same route replaces rather than duplicates, and a same-named session on
    /// another machine keeps its own record.
    func journalClosedSession(
        named name: String, sshAlias: String?, deviceID: String? = nil, daemonID: String? = nil
    ) {
        closedSessionJournal.removeAll { $0.name == name && $0.sshAlias == sshAlias }
        closedSessionJournal.append(ClosedDaemonSession(
            name: name, sshAlias: sshAlias, deviceID: deviceID, daemonID: daemonID))
        if closedSessionJournal.count > Self.closedSessionJournalCapacity {
            closedSessionJournal.removeFirst(
                closedSessionJournal.count - Self.closedSessionJournalCapacity)
        }
        persistSoon()
    }

    /// Clears a name from the closed-session journal, on its own route only —
    /// a session attached (or respawned) under a name is proof the name is
    /// live again on that machine, which outranks a close recorded before it.
    /// Another machine's same-named record still describes *its* close.
    func forgetClosedSession(named name: String, sshAlias: String?) {
        let before = closedSessionJournal.count
        closedSessionJournal.removeAll { $0.name == name && $0.sshAlias == sshAlias }
        if closedSessionJournal.count != before { persistSoon() }
    }

    // MARK: - External sessions (RFC 20260830 §D3)

    /// What becomes of one live daemon session this app has no row for.
    enum ExternalSessionResolution: Equatable {
        /// The name is in the closed-session journal: this app's own orphan —
        /// D1 should have killed it, so kill it now.
        case killOnSight
        /// Attached, unknown, **on this Mac**: a second install's live session,
        /// not ours to claim.
        case leaveAlone
        /// Unknown and adoptable: give it a row.
        case adopt
    }

    /// The §D3 verdict for a roster row no current row accounts for. Pure so the
    /// resolution is testable without a daemon or a roster.
    ///
    /// `journaled` is this route's record for the row's name, if one exists —
    /// and it claims the row only when the daemon ids agree (`journalClaims`).
    /// A same-named row with a different id is legitimate name reuse, resolved
    /// like any other stranger.
    ///
    /// The attached-client guard is local-only, deliberately: the local socket
    /// is per-uid, so an attached unknown here is another install's session.
    /// Attachment itself is read-many by design (single writer, many readers),
    /// so on a remote device it is no evidence of foreign ownership — the
    /// roster is that box's whole sidebar, and a session the phone has open is
    /// still one of the box's own sessions; skipping it would hide its work.
    nonisolated static func resolveExternalSession(
        name: String, rowID: String, attachedClients: Int, isLocal: Bool,
        journaled: ClosedDaemonSession?
    ) -> ExternalSessionResolution {
        if let journaled, journalClaims(journaled, rowID: rowID) {
            return .killOnSight
        }
        if isLocal, attachedClients > 0 { return .leaveAlone }
        return .adopt
    }

    /// Whether a journal record describes this roster row, or the row merely
    /// reuses the name. The daemon mints a fresh id per creation and never
    /// reuses one, so identity — not any clock — is the gate: a matching id is
    /// the very session the close named; a different id under the same name is
    /// a new session the close never promised to end.
    ///
    /// A record without an id (the app closed the row before any attach or
    /// roster revealed one) may match by name **only when the name is
    /// app-authored — a UUID**. Nothing else mints those, and the app's own
    /// respawn-in-place path doesn't journal, so a UUID name-match cannot hit
    /// anyone else's session. An id-less record with a device-given name
    /// ("build") proves nothing about which same-named session it meant, so it
    /// never claims: safety over kill when identity is unproven. The sweep then
    /// drops the record, and if a true orphan resurfaces it is re-adopted —
    /// whose close journals *with* the id, so the miss converges.
    nonisolated static func journalClaims(
        _ record: ClosedDaemonSession, rowID: String
    ) -> Bool {
        guard let daemonID = record.daemonID else {
            return UUID(uuidString: record.name) != nil
        }
        return daemonID == rowID
    }

    /// Settles every live daemon session against this app's rows, once per
    /// successful roster refresh: journaled names are killed on sight (the
    /// belt-and-braces that makes D1's close hold across crashes and offline
    /// routes), unknown sessions are adopted into ordinary rows, and — on this
    /// Mac only — an attached unknown is left alone as a second install's live
    /// session.
    ///
    /// A journal record belongs to this sweep when its alias matches the route
    /// **or** its device matches the machine the route resolved to — the alias
    /// half is how records written before a handshake settle, the device half
    /// is how a close made via `prod-old` still lands when the box is reached
    /// as `prod-new`. A record is dropped once it stops claiming anything on
    /// its machine: its name left the roster (the kill held, or the session
    /// died), or the name lives on under a different daemon id (name reuse —
    /// not ours, and killing it would murder someone else's session; the
    /// record's own id is gone for good, so it can never claim again).
    /// Records for other machines are untouched.
    func reconcileExternalSessions(
        _ live: [Termiod.SessionInformation], from device: KnownDevice, route: TermiodRoute
    ) {
        // The identity is re-read, not taken from the captured device: on the
        // first refresh through a new alias the capture predates the handshake
        // this very roster performed, and matching rows by the stale identity
        // would read every session authored under the machine's other aliases
        // as strangers — and adopt duplicates of them.
        let device = KnownDevice(
            alias: device.alias,
            deviceID: device.deviceID ?? TermiodDeviceRegistry.shared.deviceID(for: route))
        let sweepRecords = closedSessionJournal.filter { record in
            record.sshAlias == route.sshAlias
                || (record.deviceID != nil && record.deviceID == device.deviceID)
        }
        recordDaemonIDs(from: live, for: device)
        var claimingRecords = Set<ClosedDaemonSession>()
        for information in deviceOnlySessions(in: live, for: device) {
            let name = Self.daemonKey(information)
            let record = sweepRecords.first { $0.name == name }
            switch Self.resolveExternalSession(
                name: name, rowID: information.id,
                attachedClients: information.attachedClients,
                isLocal: device.isLocal, journaled: record) {
            case .killOnSight:
                if let record { claimingRecords.insert(record) }
                Log.termiod.info("""
                killing journaled session \(name, privacy: .public) still live on \
                \(route.description, privacy: .public)
                """)
                Termiod.killSession(target: name, route: route)
            case .leaveAlone:
                break
            case .adopt:
                adoptDeviceSession(information, on: device)
            }
        }
        // A record is kept only while it still claims a live row — the kill
        // above may fail and must be retried. Everything else this sweep could
        // see has done its job: the name is gone, or it names a session the
        // close never promised to end.
        let spent = Set(sweepRecords).subtracting(claimingRecords)
        if !spent.isEmpty {
            closedSessionJournal.removeAll { spent.contains($0) }
            persistSoon()
        }
    }

    /// Records the daemon's own id for a row — the identity the closed-session
    /// journal matches a pending kill by (`journalClaims`). The one seam every
    /// channel that reveals the id lands on: the attach reply, the information
    /// events, and the roster pass below.
    func recordDaemonSessionID(_ daemonID: String, for id: Session.ID) {
        guard !daemonID.isEmpty, let session = session(id),
              session.termiodDaemonID != daemonID else { return }
        updateSession(id) { $0.termiodDaemonID = daemonID }
    }

    /// Writes the daemon's own id onto every row the roster answers for, so a
    /// later close can journal it. This is what arms the sweep's identity gate
    /// for rows that are never surfaced this run — a restored row closed
    /// without ever being selected has no link to learn the id from, and the
    /// roster is the one channel that still names it.
    private func recordDaemonIDs(from live: [Termiod.SessionInformation], for device: KnownDevice) {
        let mine = sessions(authoredFor: device)
        guard !mine.isEmpty else { return }
        var idsByName: [String: String] = [:]
        for information in live where !information.id.isEmpty {
            idsByName[Self.daemonKey(information)] = information.id
        }
        for session in mine {
            guard let daemonID = idsByName[daemonSessionName(for: session)] else { continue }
            recordDaemonSessionID(daemonID, for: session.id)
        }
    }

    // MARK: - Remote terminals (per-session SSH host)

    /// Opens a **remote session** on `host`: a session whose termiod link runs
    /// on that SSH box (`session.termiodRemoteHost`), so the process lives on
    /// the remote and the Mac attaches over `ssh <host> termio stdio`. Unlike
    /// `addSSHSession` (a plain `ssh <host>` in a *local* PTY), this is the durable
    /// termiod path — detach-not-kill and snapshot repaint carry across the network.
    ///
    /// `agent` picks what the far daemon spawns: `.terminal` is that box's own
    /// login shell, and an agent preset is the agent's command line — resolved
    /// per-machine by `resolveLaunch` at surface time — wrapped by the daemon
    /// in the box's login shell (`CreateSpecification.command`).
    ///
    /// The whole feature depends on the opt-in daemon backend, so with the flag off
    /// it surfaces a clear message rather than silently opening a broken pane. The
    /// remote must have `termiod` installed; `ensureRemoteReady` deploys it if
    /// missing (off the main thread, with progress) before the session is created —
    /// otherwise the first `termio stdio` over SSH would fail and the pane would
    /// sit dead.
    ///
    /// `cwd` (used by "Clone to <device>…") is the remote directory the shell spawns
    /// in; `title` overrides the sidebar label (the host alias by default, or a repo
    /// name for a clone) for a session that lands in a machine's own workspace. A
    /// session that lands under a project takes that project's own naming instead —
    /// see `createRemoteTerminalSession`.
    func addRemoteTerminal(
        host: String,
        agent: AgentPreset = .terminal,
        cwd: String? = nil,
        title: String? = nil,
        project projectID: UUID? = nil
    ) {
        let host = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty else { return }

        // The checkout is resolved *after* readiness, not before, because it is
        // keyed by device and only the handshake knows which device this alias
        // reaches. Deciding from the alias is the bug the device model exists to
        // remove: the same clone, reached over `vps-wan` instead of `vps-lan`,
        // would read as "not cloned yet".
        ensureRemoteReady(host: host) { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure(let error):
                self.presentRemoteSetupFailure(host: host, message: error.message)
            case .success(let device):
                var cwd = cwd
                // Opened from a project row: the user means "this repo, on that
                // machine". The local path doesn't exist over there, so the only
                // honest answer is the checkout `Clone to <device>…` recorded.
                // Without one, say so rather than silently dropping a `$HOME`
                // shell into the Terminals bucket — that mismatch between where
                // you clicked and what you got is exactly the confusion this
                // replaces.
                if let projectID, let project = self.projects.first(where: { $0.id == projectID }) {
                    let target = KnownDevice(alias: host, deviceID: device.id)
                    guard let checkout = self.remoteCheckoutReading(for: project, on: target) else {
                        self.presentRemoteCheckoutMissing(host: host, project: project.name)
                        return
                    }
                    if case .recorded(let path) = checkout,
                       let index = self.projects.firstIndex(where: { $0.id == projectID }),
                       self.projects[index].remoteCheckouts[device.id] != path {
                        self.projects[index].remoteCheckouts[device.id] = path
                    }
                    cwd = checkout.path
                }
                self.createRemoteTerminalSession(
                    host: host, agent: agent, device: device.id, cwd: cwd, title: title,
                    project: projectID
                )
            }
        }
    }

    /// The project has never been cloned to this device, so there is nothing to
    /// `cd` into. Name the action that would fix it.
    private func presentRemoteCheckoutMissing(host: String, project: String) {
        let alert = NSAlert()
        alert.messageText = "\(project) isn't on \(host) yet"
        alert.informativeText =
            "Use \"Clone to \(host)…\" first. Termio then remembers where the "
            + "clone lives and opens future terminals on \(host) inside it."
        alert.alertStyle = .informational
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    /// Creates the remote session under the machine it runs on — that
    /// machine's fallback workspace — tagging it with the per-session remote host +
    /// cwd that `makeTermiodLink` threads through.
    ///
    /// Filed by machine, unlike the plain `ssh` shell `addSSHSession` opens: this
    /// process really does live on the box and outlive the connection to it, so the
    /// workspace holding it is telling the truth about where its work is.
    private func createRemoteTerminalSession(
        host: String,
        agent: AgentPreset = .terminal,
        device deviceID: String,
        cwd: String?,
        title: String?,
        project projectID: UUID? = nil
    ) {
        var session = Session(title: title ?? host, agent: agent)
        session.termiodRemoteHost = host
        // Known up front here, unusually: the session is only created once
        // readiness has already shaken hands with the machine. Every other session
        // learns its device on first attach.
        session.deviceID = deviceID
        session.termiodRemoteCwd = cwd
        // Selecting it below is what enters the machine (see the selection's
        // `didSet`), so a terminal opened on another device never lands in a world
        // the window is not showing.

        // A remote terminal opened from a project belongs to that project — the
        // row you clicked is the row it appears under, wherever it runs, and the
        // row's device mark is what says it is elsewhere. Everything else belongs
        // to the machine's own fallback workspace, so a remote session is never
        // filed among the loose local shells.
        if let projectID, let index = projects.firstIndex(where: { $0.id == projectID }) {
            // Named exactly like a local project's terminals (`addSession`), because
            // the header above the row already names the repo and the row's device
            // mark already names the machine — repeating both back as the label
            // (`boxlit · ukvps`) said nothing the row wasn't saying, and it pinned
            // the label: a composed name that isn't the auto convention reads as one
            // the user chose, so the row could never become `Claude Code` and then
            // follow the agent's own title the way its local twin does.
            let count = projects[index].sessions.filter { $0.agent == .terminal }.count
            session.title = agent == .terminal ? "Terminal \(count + 1)" : agent.displayName
            // Newest first, the same as a local project's sessions (`addSession`).
            projects[index].sessions.insert(session, at: 0)
            selectedSessionID = session.id
            return
        }

        let workspaceID = deviceWorkspace(for: host, deviceID: deviceID)
        guard let index = workspaces.firstIndex(where: { $0.id == workspaceID }) else { return }
        // The workspace is already named for the machine, so an unnamed session
        // numbers itself like any other terminal instead of repeating the machine
        // name down the column (`ukvps ▸ ukvps`).
        if title == nil {
            let count = workspaces[index].looseSessions.filter { $0.agent == .terminal }.count
            session.title = agent == .terminal ? "Terminal \(count + 1)" : agent.displayName
        }
        workspaces[index].looseSessions.append(session)
        selectedSessionID = session.id
    }

    /// A remote-setup outcome carrying a human message on failure (host
    /// unreachable, deploy failed) so the caller can show exactly what went wrong.
    /// Success carries the **device** that answered: readiness and identity are
    /// learned by the same handshake, so a caller never has to ask twice.
    enum RemoteSetupResult {
        case success(TermiodDevice)
        case failure(RemoteSetupError)
    }

    struct RemoteSetupError {
        /// The states the lifecycle loop can leave a machine in short of ready
        /// (RFC §8). `staged` is the one that is not a fault: the binary is in
        /// place and takes over once the sessions named in `message` close.
        enum State {
            case unreachable, staged, unhealthy, failed
        }
        let state: State
        let message: String
    }

    /// Ensures `host` runs the `termiod` this app ships before an attach, by
    /// running the daemon's own lifecycle loop against it (`termio server deploy
    /// --host`): observe, stage the binary if older, stop the old daemon if it
    /// is idle, verify the new one answers, roll back if it does not. Runs off
    /// the main thread with a borderless "Setting up host…" HUD; `completion`
    /// fires back on the main queue.
    func ensureRemoteReady(host: String, completion: @escaping (RemoteSetupResult) -> Void) {
        let hud = RemoteSetupHUD(message: "Setting up \(host)…")
        hud.show()
        // While the loop may have the daemon down, a failed roster is the restart
        // in progress, not an unreachable machine (RFC §5.5).
        let route = TermiodRoute.ssh(host)
        upgradingRoutes.insert(route.description)
        // Only the probe leaves the main actor. `completion` is the caller's
        // closure and captures main-actor state, so it must never be sent to
        // another isolation domain — it is called here, where it was formed.
        Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                Self.performRemoteReadyCheck(host: host)
            }.value
            hud.dismiss()
            guard let self else { return }
            self.upgradingRoutes.remove(route.description)
            // Whatever the caller does next, the alias has now resolved to a
            // machine — write that down before handing back, so state keyed by
            // device is addressable by the time it is read.
            if case .success(let device) = result {
                self.adoptDevice(device, forRoute: route)
            }
            if self.currentDevice.route == route {
                self.refreshDeviceSessions()
            }
            completion(result)
        }
    }

    /// The same check without the HUD, for a caller that already shows its own
    /// progress — Settings ▸ Machines runs it as the first rung of "Set up this
    /// device", where a borderless panel over the preferences window would be
    /// chrome fighting chrome.
    ///
    /// `static` because it touches nothing on the store: the device a successful
    /// check reveals is handed back rather than adopted here, so a caller that is
    /// only *inspecting* a machine does not silently rewrite the registry.
    ///
    /// `force` stops the old daemon even while its sessions have work in
    /// progress — the pane's "Update Anyway", offered with those sessions named.
    static func remoteReadyCheck(host: String, force: Bool = false) async -> RemoteSetupResult {
        await Task.detached(priority: .userInitiated) {
            performRemoteReadyCheck(host: host, force: force)
        }.value
    }

    /// The blocking half of `ensureRemoteReady`, run off-main: one process, one
    /// JSON document. The loop itself lives in the daemon (`lifecycle.rs`) so
    /// that every state a machine can be in is decided by the binary that also
    /// runs on the machine; this side only turns the report into a sentence.
    /// `nonisolated` because it is invoked from a background queue and touches
    /// only process primitives — never `TermioStore`'s main-actor state.
    private nonisolated static func performRemoteReadyCheck(
        host: String, force: Bool = false
    ) -> RemoteSetupResult {
        let localBinary = Termiod.clientBinaryPath()
        guard FileManager.default.isExecutableFile(atPath: localBinary) else {
            return .failure(RemoteSetupError(
                state: .failed,
                message: "The termio binary that deploys wasn't found at \(localBinary)."))
        }
        var arguments = ["server", "--host", host, "deploy", "--json"]
        if force { arguments.append("--force") }
        guard let run = runProcess(localBinary, arguments) else {
            return .failure(RemoteSetupError(
                state: .failed, message: "Couldn't run termio deploy."))
        }
        let report: Termiod.LifecycleReport
        do {
            report = try Termiod.LifecycleReport.decode(Data(run.standardOutput.utf8))
        } catch {
            // No report means the loop never ran to a state: the binary could
            // not start, or died. Its last words are the diagnosis.
            let detail = run.standardError
                .split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
                .last(where: { !$0.isEmpty }) ?? "termio server deploy exited \(run.exitCode)"
            return .failure(RemoteSetupError(
                state: .failed, message: "Couldn't set up termiod on \(host).\n\(detail)"))
        }
        switch report.state {
        case .current:
            guard let hostID = report.hostId, let version = report.version else {
                return .failure(RemoteSetupError(
                    state: .failed,
                    message: "termiod on \(host) answered without saying which machine it is."))
            }
            // A client that did not verify does not make the machine unusable:
            // its daemon is the build wanted and every session on it works, so
            // the machine is adopted and the trouble is logged. Refusing here
            // would block a healthy box over the CLI inside its sessions, which
            // the next deploy installs again anyway.
            if let clientTrouble = report.client {
                let summary = report.clientFailed == true
                    ? "is current, but its termio client is not"
                    : "is current; its termio client could not be checked"
                Log.termiod.error("""
                termiod on \(host, privacy: .public) \(summary, privacy: .public): \
                \(clientTrouble, privacy: .public)
                """)
            }
            return .success(TermiodDevice(
                id: hostID, daemonVersion: version, routes: [.ssh(host)],
                negotiatedProtocol: report.proto, lastSeen: Date()))
        case .staged:
            return .failure(RemoteSetupError(
                state: .staged,
                message: stagedUpdateMessage(report, on: host)))
        case .unhealthy:
            let rolledBack = report.rolledBack == true
                ? "\nThe previous termiod is back in place." : ""
            return .failure(RemoteSetupError(
                state: .unhealthy,
                message: "Updated termiod on \(host), but the new one didn't answer.\n"
                    + "\(report.message ?? "")\(rolledBack)"))
        case .unreachable:
            return .failure(RemoteSetupError(
                state: .unreachable,
                message: "Couldn't reach \(host) over SSH.\n\(report.message ?? "")"))
        case .failed:
            return .failure(RemoteSetupError(
                state: .failed,
                message: "Couldn't set up termiod on \(host).\n\(report.message ?? "")"))
        }
    }

    /// The staged rung's sentence, shared by the machines pane and the launch
    /// reconcile. Named, not counted: "1 session" is a number the user cannot
    /// act on — whether to interrupt it depends entirely on what it is doing,
    /// and only the name and the command answer that.
    private nonisolated static func stagedUpdateMessage(
        _ report: Termiod.LifecycleReport, on label: String
    ) -> String {
        let names = (report.busy ?? [])
            .map { "• \($0.label)" }
            .joined(separator: "\n")
        // The client rides this rung too, and a machine whose `termio` did not
        // install says so wherever it says anything else.
        let client = report.client.map { "\n\($0)" } ?? ""
        return "termiod \(report.desired) is ready on \(label) and takes over once "
            + "this finishes:\n\(names)\n"
            + "Update Anyway stops it now.\(client)"
    }

    // MARK: - This Mac's own daemon

    /// Puts the daemon on this Mac onto the binary this app ships.
    ///
    /// The daemon outlives the app deliberately: that is what makes a session
    /// survive quit. The cost is that updating the app replaces the binary in
    /// the bundle and leaves the *process* running whatever version it started
    /// with, indefinitely — this Mac was observed a full release behind while
    /// every box it talks to was current, because a remote is reconciled before
    /// each terminal opens (`ensureRemoteReady`) and the machine the app runs on
    /// was the one nobody asked.
    ///
    /// Launch is the right moment to bring it current: no pane has yet asked to
    /// start this app's daemon, and `deploy` leads with handoff — the daemon
    /// `execve`s the new binary keeping its pid and every PTY — so on any
    /// daemon that can hand off, being current is free and nobody is asked.
    /// Only when handoff is impossible (a daemon too old to know the verb, or a
    /// handoff that failed) does the stop rung appear, and that rung is never
    /// taken on the user's behalf: the sessions it would interrupt are named in
    /// a dialog, and stopping them is Update Anyway's click, not launch's.
    ///
    /// The rule itself stays in one place. This asks what the daemon is running
    /// and, when that is not what the bundled daemon carries, hands the decision to the
    /// same `deploy` loop every device goes through. Whether a difference is an
    /// upgrade at all is that loop's answer to give — a dev build must never
    /// stage itself over a released daemon — so this side compares for equality
    /// and nothing more.
    nonisolated static func reconcileLocalDaemon() {
        let binary = Termiod.daemonBinaryPath()
        guard FileManager.default.isExecutableFile(atPath: binary),
              let desired = daemonBuildStamp(at: binary),
              // A release stamps the bundle and termiod together. The local
              // build script leaves the plist's placeholder in place while the
              // daemon reports its commit-count fallback, so refusing that
              // mismatch keeps a dev app from deploying a binary the Rust loop
              // will correctly decline to use.
              AppInfo.bundledStamp == desired
        else { return }
        // No autostart on purpose: a daemon that is not running cannot be stale,
        // and the one the first pane starts is this bundle's own.
        guard let running = try? Termiod.probeExistingLocalDevice().daemonVersion,
              running != desired
        else { return }
        Log.termiod.info("""
        this Mac runs termiod \(running, privacy: .public) and this app ships \
        \(desired, privacy: .public); deploying it before any pane attaches
        """)
        // `--handoff-only`: nobody asked for this deploy, so it must never
        // reach the stop rung while the daemon holds any live session — an
        // idle shell included, which a plain `stop` deliberately lets through
        // for the user who clicked Update.
        let client = Termiod.clientBinaryPath()
        guard let run = runProcess(client, ["server", "deploy", "--handoff-only", "--json"]) else {
            Log.termiod.error("couldn't run \(client, privacy: .public) server deploy")
            return
        }
        guard let report = try? Termiod.LifecycleReport.decode(
            Data(run.standardOutput.utf8))
        else {
            Log.termiod.error("""
            the local termio server deploy ended without a report: \
            \(run.standardError, privacy: .public)
            """)
            return
        }
        switch report.state {
        case .current:
            // The free rung: the daemon handed off in place, same pid, every
            // PTY carried. Nothing was at risk, so nobody is asked.
            Log.termiod.info(
                "this Mac's termiod is current at \(report.version ?? desired, privacy: .public)")
            if let clientTrouble = report.client {
                let summary = report.clientFailed == true
                    ? "this Mac's termio client is not"
                    : "this Mac's termio client could not be checked"
                Log.termiod.error("\(summary, privacy: .public): \(clientTrouble, privacy: .public)")
            }
        case .staged:
            Log.termiod.info("""
            staged termiod \(report.version ?? desired, privacy: .public) for this Mac's daemon; \
            it is still running \(report.daemon ?? running, privacy: .public) and could not hand off
            """)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    offerLocalDaemonUpdate(report: report, binary: client)
                }
            }
        case .unhealthy:
            let rolledBack = report.rolledBack == true
                ? "; the previous binary is back in place" : ""
            Log.termiod.error("""
            this Mac's termiod took the new binary but did not answer: \
            \(report.message ?? "", privacy: .public)\(rolledBack, privacy: .public)
            """)
        default:
            // Never an alert for these. Version skew is negotiated at the
            // handshake, so a daemon that stays behind is a worse build, not a
            // broken app, and launch is the wrong place to argue about it.
            Log.termiod.error("""
            left this Mac's termiod on \(running, privacy: .public): \
            \(report.message ?? report.state.rawValue, privacy: .public)
            """)
        }
    }

    /// The same lifecycle loop `remoteReadyCheck` runs, aimed at this Mac — the
    /// rung Settings ▸ Server's "Set up this Mac" stands on.
    ///
    /// `reconcileLocalDaemon` above passes `--handoff-only` because nobody asked
    /// for it: an unrequested deploy must never reach the stop rung while the
    /// daemon holds live work. Here someone clicked, so the plain `deploy` is
    /// right — it may stop an idle daemon — and `force` is the pane's "Update
    /// Anyway", offered with the busy sessions named.
    ///
    /// Until this existed, this Mac's daemon was the one machine no button could
    /// bring current: every remote is reconciled before each terminal opens, and
    /// the local one was reached only by the launch pass and the alert it raises.
    static func localReadyCheck(force: Bool = false) async -> RemoteSetupResult {
        await Task.detached(priority: .userInitiated) {
            performLocalReadyCheck(force: force)
        }.value
    }

    /// The blocking half, run off-main for the same reason as its remote twin:
    /// one process, one JSON document, and the loop's own vocabulary turned into
    /// a sentence here rather than decided here.
    private nonisolated static func performLocalReadyCheck(force: Bool) -> RemoteSetupResult {
        let binary = Termiod.clientBinaryPath()
        guard FileManager.default.isExecutableFile(atPath: binary) else {
            return .failure(RemoteSetupError(
                state: .failed,
                message: "The termio binary that deploys wasn't found at \(binary)."))
        }
        var arguments = ["server", "deploy", "--json"]
        if force { arguments.append("--force") }
        guard let run = runProcess(binary, arguments) else {
            return .failure(RemoteSetupError(
                state: .failed, message: "Couldn't run termio deploy."))
        }
        let report: Termiod.LifecycleReport
        do {
            report = try Termiod.LifecycleReport.decode(Data(run.standardOutput.utf8))
        } catch {
            let detail = run.standardError
                .split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
                .last(where: { !$0.isEmpty }) ?? "termio server deploy exited \(run.exitCode)"
            return .failure(RemoteSetupError(
                state: .failed, message: "Couldn't set up termiod on this Mac.\n\(detail)"))
        }
        switch report.state {
        case .current:
            guard let hostID = report.hostId, let version = report.version else {
                return .failure(RemoteSetupError(
                    state: .failed,
                    message: "termiod on this Mac answered without saying which machine it is."))
            }
            return .success(TermiodDevice(
                id: hostID, daemonVersion: version, routes: [.local],
                negotiatedProtocol: report.proto, lastSeen: Date()))
        case .staged:
            return .failure(RemoteSetupError(
                state: .staged, message: stagedUpdateMessage(report, on: "this Mac")))
        case .unhealthy:
            let rolledBack = report.rolledBack == true
                ? "\nThe previous termiod is back in place." : ""
            return .failure(RemoteSetupError(
                state: .unhealthy,
                message: "Updated termiod on this Mac, but the new one didn't answer.\n"
                    + "\(report.message ?? "")\(rolledBack)"))
        // `unreachable` cannot happen to the machine the app runs on; it is
        // folded into `failed` rather than given a sentence nobody can read.
        case .unreachable, .failed:
            return .failure(RemoteSetupError(
                state: .failed,
                message: "Couldn't set up termiod on this Mac.\n\(report.message ?? "")"))
        }
    }

    /// The one rung that costs something, put to the user: the daemon on this
    /// Mac could not take the new binary in place, so finishing the update
    /// means stopping the sessions named here. Declining is free — the new
    /// binary stays staged, and the daemon takes it the next time it stops on
    /// its own.
    @MainActor
    private static func offerLocalDaemonUpdate(
        report: Termiod.LifecycleReport, binary: String
    ) {
        let alert = NSAlert()
        alert.messageText = localized("Finish updating Termio’s session host?")
        alert.informativeText = stagedUpdateMessage(report, on: "this Mac")
        // Not Now first so it owns both Return and Escape; the destructive
        // button takes a deliberate click.
        alert.addButton(withTitle: localized("Not Now"))
        alert.addButton(withTitle: localized("Update Anyway"))
        alert.buttons.last?.hasDestructiveAction = true
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        DispatchQueue.global(qos: .userInitiated).async {
            guard let run = runProcess(binary, ["server", "deploy", "--force", "--json"]),
                  let forced = try? Termiod.LifecycleReport.decode(
                    Data(run.standardOutput.utf8))
            else {
                Log.termiod.error("the forced local termio server deploy ended without a report")
                return
            }
            Log.termiod.info("""
            forced local termio server deploy ended \(forced.state.rawValue, privacy: .public): \
            \(forced.message ?? forced.version ?? "", privacy: .public)
            """)
        }
    }

    /// The bundled daemon's own build stamp. This is the source the deploy
    /// command compares with the running daemon, so launch must use it too.
    private nonisolated static func daemonBuildStamp(at binary: String) -> String? {
        guard let output = runProcess(binary, ["--version"]), output.exitCode == 0 else {
            return nil
        }
        return output.standardOutput
            .split(whereSeparator: \.isWhitespace)
            .dropFirst()
            .first
            .map(String.init)
    }

    /// A captured subprocess result — exit code plus drained stdout/stderr.
    private struct ProcessOutput {
        let exitCode: Int32
        let standardOutput: String
        let standardError: String
    }

    /// Runs `executable args`, draining both pipes before waiting so neither can
    /// deadlock on a full buffer. `nil` only when the process couldn't launch.
    /// `nonisolated` so the off-main `performRemoteReadyCheck` can call it.
    private nonisolated static func runProcess(_ executable: String, _ args: [String]) -> ProcessOutput? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = args
        // The same channel pinning the daemon spawn does, for the same reason:
        // a bundled app ignores an inherited `TERMIOD_SOCK` for itself, so a
        // CLI it runs must not honor one either — launched from a dev session,
        // the app would probe the release daemon and then deploy against the
        // dev socket, updating (or stopping) a daemon it never looked at.
        var environment = Termiod.clientEnvironment()
        if AppChannel.isTermioAppBundle {
            environment["TERMIOD_SOCK"] = nil
        }
        process.environment = environment
        let out = Pipe(), err = Pipe()
        process.standardOutput = out
        process.standardError = err
        do { try process.run() } catch { return nil }
        // Drain stderr concurrently so a child writing >64 KiB to stderr before
        // closing stdout cannot deadlock on the pipe buffer.
        final class DataBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value = Data()
            func set(_ data: Data) { lock.withLock { value = data } }
            func get() -> Data { lock.withLock { value } }
        }
        let errBox = DataBox()
        let errGroup = DispatchGroup()
        errGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            errBox.set(err.fileHandleForReading.readDataToEndOfFile())
            errGroup.leave()
        }
        let outData = out.fileHandleForReading.readDataToEndOfFile()
        errGroup.wait()
        process.waitUntilExit()
        return ProcessOutput(
            exitCode: process.terminationStatus,
            standardOutput: String(data: outData, encoding: .utf8) ?? "",
            standardError: String(data: errBox.get(), encoding: .utf8) ?? ""
        )
    }

    /// A remote setup/clone failure, shown verbatim so the cause (unreachable,
    /// auth, deploy) is visible rather than a silently dead pane.
    func presentRemoteSetupFailure(host: String, message: String) {
        let alert = NSAlert()
        alert.messageText = "Couldn't set up \(host)"
        alert.informativeText = message
        alert.alertStyle = .warning
        alert.runModal()
    }

    // MARK: - Clone to a device

    /// Where a finished remote clone is filed.
    ///
    /// The two cases differ in *when* the project exists. `Clone to <device>…`
    /// starts from a row that is already in the sidebar and only records the
    /// correspondence; `Open Project ▸ <device> ▸ Clone…` has no row yet, and can't
    /// make one up front — the clone's absolute path on the far machine is only
    /// known once `git clone` has run and reported it, and a project row pointing
    /// at a directory nobody has confirmed is the guess this avoids.
    enum RemoteCloneDestination {
        /// A project already in the tree: the clone is recorded as its checkout on
        /// that machine.
        case existing(Project.ID)
        /// A project made from the clone itself. It is filed by `addRemoteProject`,
        /// in a workspace on the machine the clone landed on — a checkout takes its
        /// machine from its workspace, so the destination is not the caller's to
        /// name.
        case new(name: String)
    }

    /// Clones a project's `origin` **onto** `host` (git clone runs on the remote,
    /// not an rsync from the Mac — decided with the user), then opens a remote
    /// terminal inside the freshly cloned directory. The clone is `ssh <host> 'git
    /// clone <url> <name>'`, so the remote needs git and credentials for that
    /// origin; a non-zero exit surfaces the remote's stderr verbatim (auth failure,
    /// "already exists", …). If the local branch is ahead of its upstream those
    /// commits won't be on the remote clone, so the user is warned first.
    ///
    /// `info` comes from `GitService.cloneInfo` (origin URL, derived repo name,
    /// unpushed count). The whole feature is the termiod backend, so the flag-off
    /// case explains instead of opening a dead pane.
    func cloneOnRemote(
        host: String,
        info: GitService.CloneInfo,
        into destination: RemoteCloneDestination? = nil
    ) {
        let host = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty else { return }

        // Unpushed commits live only on this Mac and won't be in a fresh clone —
        // warn before we clone what the remote can actually see, so the divergence
        // isn't a silent surprise. `nil` (no upstream) skips the warning.
        if let ahead = info.unpushedCommits, ahead > 0 {
            let warn = NSAlert()
            warn.messageText = "\(ahead) unpushed commit\(ahead == 1 ? "" : "s") won't be cloned"
            warn.informativeText = "The remote clones from \(info.originURL). "
                + "Commits you haven't pushed stay on this Mac. Clone anyway?"
            warn.alertStyle = .warning
            warn.addButton(withTitle: "Clone Anyway")
            warn.addButton(withTitle: "Cancel")
            guard warn.runModal() == .alertFirstButtonReturn else { return }
        }

        // The remote must have termiod for the terminal we open afterwards, so run
        // the same deploy-if-missing gate first; it doubles as a reachability check
        // before we attempt the (slower) clone.
        ensureRemoteReady(host: host) { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure(let error):
                self.presentRemoteSetupFailure(host: host, message: error.message)
            case .success(let device):
                self.performRemoteClone(
                    host: host, device: device.id, info: info, into: destination)
            }
        }
    }

    /// The clone half: `ssh <host> git clone <url> <name>` off the main thread with
    /// a "Cloning…" HUD, then opens a remote terminal in `~/<name>` on success.
    private func performRemoteClone(
        host: String,
        device deviceID: String,
        info: GitService.CloneInfo,
        into destination: RemoteCloneDestination? = nil
    ) {
        let hud = RemoteSetupHUD(message: "Cloning \(info.repositoryName) on \(host)…")
        hud.show()
        let name = info.repositoryName
        // Clone into `$HOME` (an explicit `cd ~` first, so the destination is
        // stable regardless of the ssh command's default directory), then print
        // the clone's absolute path on its own trailing line. termiod spawns the
        // shell with a raw `chdir` (no `~`/relative resolution — see
        // termiod/src/session.rs `Pty::spawn`), so the terminal needs an absolute
        // cwd; we capture it here rather than guess `$HOME`. Both the URL and name
        // are single-quoted for the remote shell (built on-main before dispatch;
        // `shellQuoted` is main-actor). `BatchMode=yes` stops a stuck credential
        // prompt from hanging the clone. The trailing `cd <name> && pwd` prints
        // the clone's absolute path WITHOUT re-embedding `name` unquoted — every
        // use of the URL and name is single-quoted, so a hostile origin URL whose
        // last path component carries shell metacharacters (`$(…)`, backticks)
        // cannot break out and execute code on the remote host.
        let quotedName = Self.shellQuoted(name)
        let remoteCommand = "cd ~ && git clone \(Self.shellQuoted(info.originURL)) "
            + "\(quotedName) && cd \(quotedName) && pwd"
        DispatchQueue.global(qos: .userInitiated).async {
            let sshArgs = Termiod.sshArguments(host: host)
            let clone = Self.runProcess(
                "/usr/bin/ssh",
                sshArgs + [host, remoteCommand]
            )
            DispatchQueue.main.async {
                hud.dismiss()
                guard let clone, clone.exitCode == 0 else {
                    let detail = clone.map { output in
                        (output.standardError + output.standardOutput)
                            .split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
                            .last(where: { !$0.isEmpty }) ?? "clone failed"
                    } ?? "couldn't run ssh"
                    self.presentRemoteSetupFailure(
                        host: host, message: "git clone failed on \(host).\n\(detail)")
                    return
                }
                // The last non-empty stdout line is the absolute clone path we
                // printed. termiod is already deployed (ensureRemoteReady ran), so
                // create the session directly rather than re-probing.
                let clonedPath = clone.standardOutput
                    .split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
                    .last(where: { !$0.isEmpty })
                let projectID = self.fileClone(
                    at: clonedPath, on: host, device: deviceID, into: destination)
                self.createRemoteTerminalSession(
                    host: host, device: deviceID, cwd: clonedPath, title: name, project: projectID
                )
            }
        }
    }

    /// Files a finished clone and returns the project its first terminal belongs
    /// under, or `nil` when there is none — the session then lands in the
    /// machine's own workspace, which is where a terminal with no project goes.
    ///
    /// Recording the checkout is what makes the clone a lasting link rather than a
    /// one-shot action: later remote terminals for this project land there without
    /// cloning again. Keyed by the *machine*, so reaching it by a different alias
    /// tomorrow still finds the clone.
    private func fileClone(
        at clonedPath: String?,
        on alias: String,
        device deviceID: String,
        into destination: RemoteCloneDestination?
    ) -> Project.ID? {
        guard let destination else { return nil }
        switch destination {
        case .existing(let id):
            guard let path = clonedPath,
                  let index = projects.firstIndex(where: { $0.id == id })
            else { return id }
            projects[index].remoteCheckouts[deviceID] = path
            return id
        case .new(let name):
            // No path means the clone landed somewhere we couldn't read back, and
            // a project row whose directory is a guess is worse than no row: the
            // terminal still opens on the machine, just without one.
            guard let path = clonedPath else { return nil }
            return addRemoteProject(name: name, at: path, on: alias, device: deviceID)
        }
    }
}

/// Evidence that a declared agent's wrapped shell has outlived it (RFC 20260830
/// §D2): consecutive foreground samples showing a login shell where the agent
/// should be. The same evidence bar as the device's status-promotion streak
/// (`StatusEngine::note_output`) — two consecutive samples, ~4s at the 2s
/// cadence — and the same stand-down rule as every other host-reported fact: an
/// unanswered sample (`nil` argv) is not evidence and leaves the streak alone.
/// A plain value type so the verdict logic is testable without the store.
struct AgentExitStreak: Equatable {
    private(set) var shellSamples = 0
    /// Latches after one demotion so a shell that stays in front doesn't re-fire
    /// every sample; reset by anything that isn't the shell taking the
    /// foreground back.
    private(set) var fired = false

    static let demotionThreshold = 2

    /// The login shells a session wrapper can leave behind. Matched by leaf name
    /// with the login `-` stripped, the same normalization the agent catalog
    /// applies to its own commands.
    private static let shellNames: Set<String> = [
        "zsh", "bash", "sh", "fish", "dash", "csh", "tcsh", "ksh", "nu",
    ]

    static func isShell(_ argv: [String]) -> Bool {
        guard let first = argv.first(where: { !$0.isEmpty }) else { return false }
        var name = (first as NSString).lastPathComponent.lowercased()
        if name.hasPrefix("-") { name.removeFirst() }
        return shellNames.contains(name)
    }

    enum Verdict: Equatable {
        /// Nothing to act on — evidence still gathering, unanswered, or already acted on.
        case hold
        /// Something other than the shell took the foreground back after a
        /// demotion: the notice is stale.
        case agentReturned
        /// The shell has held the foreground long enough — demote the row now.
        case demote
    }

    mutating func observe(foregroundArgv: [String]?) -> Verdict {
        guard let argv = foregroundArgv else { return .hold }
        guard Self.isShell(argv) else {
            let hadFired = fired
            shellSamples = 0
            fired = false
            return hadFired ? .agentReturned : .hold
        }
        shellSamples += 1
        guard shellSamples >= Self.demotionThreshold, !fired else { return .hold }
        fired = true
        return .demote
    }
}

/// A small borderless "Setting up host…" panel shown while a remote deploy/clone
/// runs off the main thread — a spinner plus one line, centered on the key window.
/// Not an `NSAlert` (which is modal and would block the runloop the work reports
/// back on); a floating panel that the completion handler dismisses.
@MainActor
final class RemoteSetupHUD {
    private let panel: NSPanel
    private let message: String

    init(message: String) {
        self.message = message
        panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 260, height: 84),
            styleMask: [.titled, .fullSizeContentView],
            backing: .buffered, defer: true
        )
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isMovableByWindowBackground = true
        panel.level = .floating
        panel.hidesOnDeactivate = false
    }

    func show() {
        let spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.startAnimation(nil)
        spinner.translatesAutoresizingMaskIntoConstraints = false

        let label = NSTextField(labelWithString: message)
        label.alignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false

        let stack = NSStackView(views: [spinner, label])
        stack.orientation = .vertical
        stack.spacing = 10
        stack.alignment = .centerX
        stack.translatesAutoresizingMaskIntoConstraints = false

        let content = panel.contentView ?? NSView()
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: content.centerYAnchor),
        ])
        panel.center()
        panel.orderFrontRegardless()
    }

    func dismiss() {
        panel.orderOut(nil)
    }
}

/// The `vt_stream` client stack, the default on the Mac
/// (docs/design/20261024-client-vt-follows-the-stream.md, phase 4). Setting the
/// hidden `TermioStreamTerminal` default to NO keeps every pane on keyframes,
/// the path a host without `vt_stream` and the phone still use.
extension TermioStore {
    /// Offered only where this Mac can draw it: a link that negotiated the
    /// plane with no renderer behind it would show nothing at all.
    static var streamTerminalEnabled: Bool {
        (UserDefaults.standard.object(forKey: "TermioStreamTerminal") as? Bool ?? true)
            && TermiodStreamRenderer.isAvailable
    }

    /// Prompt themes draw icons from Nerd Fonts' private-use codepoints, which most
    /// fonts lack; without this face CoreText answers them with `?` boxes (#825).
    static let symbolsFontFamily: String = {
        let url = Bundle.termioResources.url(forResource: "SymbolsNerdFont-Regular", withExtension: "ttf")
        var error: Unmanaged<CFError>?
        if let url {
            if !CTFontManagerRegisterFontsForURL(url as CFURL, .process, &error) {
                let reason = error.map { CFErrorCopyDescription($0.takeRetainedValue()) as String } ?? "unknown"
                Log.termiod.error("symbols font not registered: \(reason, privacy: .public)")
            }
        } else {
            Log.termiod.error("symbols font is missing from the resource bundle")
        }
        return "Symbols Nerd Font"
    }()

    struct StreamAppearanceCacheKey: Equatable {
        let fontFamily: String
        let fontFallbacks: [String]
        let fontSize: Double
        let windowPadding: Int
        let backgroundOpacity: Double
        let characterSpacing: Int
        let characterSpacingUnit: SpacingUnit
        let terminalLineHeight: Int
        let fontFace: String
        let fontWeight: Double
        let syntheticStyles: Bool
        let ligatures: Bool
        let fontStyles: FontStyleRendering
        let boldFace: String
        let italicFace: String
        let boldItalicFace: String
        let fontThicken: Bool
        let smoothingStrength: Int
        let textBlending: TextBlending
        let cursorBlinkMilliseconds: Int?
        let displayP3: Bool
        let optionAsAlt: OptionAsAlt
    }

    struct StreamThemeCacheKey: Equatable {
        let dark: Bool
        let themeName: String
        let cursorStyle: CursorStyle
        let cursorBlink: Bool
        let improveContrast: Bool
        let forceThemePalette: Bool
    }

    /// The settings the embedded surface is configured with, in the form the
    /// stream renderer takes (`applyAppearance` is the embedded side).
    func streamAppearance() -> TermiodStreamRenderer.Appearance {
        let key = StreamAppearanceCacheKey(
            fontFamily: settings.fontFamily,
            fontFallbacks: settings.terminalFontFallbacks,
            fontSize: settings.fontSize,
            windowPadding: settings.windowPadding,
            backgroundOpacity: settings.backgroundOpacity,
            characterSpacing: settings.characterSpacing,
            characterSpacingUnit: settings.characterSpacingUnit,
            terminalLineHeight: settings.terminalLineHeight,
            fontFace: settings.fontFace,
            fontWeight: settings.fontWeight,
            syntheticStyles: settings.syntheticStyles,
            ligatures: settings.ligatures,
            fontStyles: settings.fontStyles,
            boldFace: settings.boldFace,
            italicFace: settings.italicFace,
            boldItalicFace: settings.boldItalicFace,
            fontThicken: settings.fontThicken,
            smoothingStrength: settings.smoothingStrength,
            textBlending: settings.textBlending,
            cursorBlinkMilliseconds: settings.cursorBlinkMilliseconds,
            displayP3: settings.displayP3,
            optionAsAlt: settings.optionAsAlt
        )
        if let cached = streamAppearanceCache, cached.key == key {
            return cached.value
        }
        var fallbacks = key.fontFallbacks
        fallbacks.append(Self.symbolsFontFamily)
        let chain = [key.fontFamily] + key.fontFallbacks
        if let cjk = InstalledFonts.cjkMonospaceFallback(existingChain: chain) { fallbacks.append(cjk) }
        let styles = key.fontStyles
        let blending: TermiodStreamRenderer.AlphaBlending = switch key.textBlending {
        case .native: .native
        case .linear: .linear
        case .linearCorrected: .linearCorrected
        }
        let typography = TermiodStreamRenderer.Typography(
            cellWidthAdjustment: key.characterSpacing,
            cellWidthIsPercent: key.characterSpacingUnit == .percent,
            cellHeightPercent: key.terminalLineHeight,
            regularFace: key.fontFace,
            weight: key.fontWeight,
            synthetic: key.syntheticStyles,
            ligatures: key.ligatures,
            bold: styles.drawsBold,
            italic: styles.drawsItalic,
            boldFace: key.boldFace,
            italicFace: key.italicFace,
            boldItalicFace: key.boldItalicFace,
            thicken: key.fontThicken,
            thickenStrength: key.smoothingStrength,
            alphaBlending: blending
        )
        let value = TermiodStreamRenderer.Appearance(
            fontFamily: key.fontFamily,
            fallbackFamilies: fallbacks,
            fontSize: CGFloat(key.fontSize),
            paddingX: CGFloat(key.windowPadding),
            paddingY: CGFloat(Self.terminalWindowPaddingY),
            backgroundOpacity: CGFloat(key.backgroundOpacity),
            typography: typography,
            cursorBlinkInterval: TimeInterval(key.cursorBlinkMilliseconds ?? 600) / 1000,
            displayP3: key.displayP3,
            leftOptionAsAlt: key.optionAsAlt == .left || key.optionAsAlt == .both,
            rightOptionAsAlt: key.optionAsAlt == .right || key.optionAsAlt == .both
        )
        streamAppearanceCache = (key, value)
        return value
    }

    /// What termiod answers a program's terminal queries with on this Mac's
    /// behalf (`vt_answers`): the embedded surface's name, and the theme and
    /// appearance the window shows, as the embedded surface would answer.
    func hostAnswers(windowAppearance: NSAppearance? = nil) -> Termiod.HostAnswers? {
        let dark: Bool
        switch settings.appearanceMode {
        case .light: dark = false
        case .dark: dark = true
        case .system:
            // The window's, as the embedded surface reports it; the app's can
            // lag it while the window's appearance observer runs.
            // `mainWindow` is nil while the app is inactive, so the observer
            // hands over the appearance it was told about.
            let appearance = windowAppearance ?? NSApp.mainWindow?.effectiveAppearance ?? NSApp.effectiveAppearance
            dark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        }
        guard let theme = streamTheme(dark: dark) else { return nil }
        func hex(_ color: GhosttyColorRgb) -> String { String(format: "%02x%02x%02x", color.r, color.g, color.b) }
        return Termiod.HostAnswers(
            xtversion: "ghostty \(embeddedGhosttyVersion())",
            foreground: hex(theme.foreground), background: hex(theme.background), cursor: theme.cursor.map(hex),
            palette: theme.palette.map(hex), dark: dark)
    }

    /// Hands every link the current answers: on a theme change, and when the
    /// window's appearance flips.
    func refreshHostAnswers(windowAppearance: NSAppearance? = nil) {
        guard let answers = hostAnswers(windowAppearance: windowAppearance) else { return }
        for link in termiodLinks.values { link.setHostAnswers(answers) }
    }

    /// The embedded surface's `scrollback-limit`, which the UI speaks in
    /// megabytes.
    var streamScrollbackBytes: Int { settings.scrollbackMegabytes * 1_000_000 }

    /// The theme for one appearance as the colors a client terminal resolves
    /// against. The same choice `makeTheme` hands the embedded surface: the
    /// picked theme, else Afterglow in dark and termio's Alabaster in light.
    func streamTheme(dark: Bool) -> TermiodStreamTerminal.Theme? {
        let name = dark ? settings.darkThemeName : settings.lightThemeName
        let key = StreamThemeCacheKey(
            dark: dark,
            themeName: name,
            cursorStyle: settings.cursorStyle,
            cursorBlink: settings.cursorBlink,
            improveContrast: settings.improveContrast,
            forceThemePalette: settings.forceThemePalette
        )
        if let cached = streamThemeCache[dark], cached.key == key {
            return cached.value
        }
        var overrides: [Int: String] = [:]
        var background: String?
        let definition: GhosttyThemeDefinition?
        if !name.isEmpty, let picked = ThemeLibrary.theme(named: name) {
            definition = picked
        } else if dark {
            definition = ThemeLibrary.theme(named: "Afterglow")
        } else {
            definition = ThemeLibrary.theme(named: "Alabaster")
            background = "FFFFFF"
            overrides = [7: "4D4D4D", 15: "262626"]
        }
        guard let definition else {
            streamThemeCache[dark] = (key, nil)
            return nil
        }
        let cursorStyle = switch key.cursorStyle {
        case .block: GHOSTTY_CURSOR_STYLE_BLOCK
        case .bar: GHOSTTY_CURSOR_STYLE_BAR
        case .underline: GHOSTTY_CURSOR_STYLE_UNDERLINE
        }
        var theme = TermiodStreamTerminal.Theme(
            hexForeground: definition.foreground, background: background ?? definition.background,
            palette: definition.palette.merging(overrides, uniquingKeysWith: { $1 }),
            cursor: definition.cursorColor, cursorText: definition.cursorText,
            selectionBackground: definition.selectionBackground, selectionForeground: definition.selectionForeground,
            cursorStyle: cursorStyle, cursorBlink: key.cursorBlink,
            // `themeConfiguration`'s floor, for the same themes.
            minimumContrast: settings.minimumContrast(dark: definition.isDark),
            dark: dark
        )
        theme?.forcesPalette = key.forceThemePalette
        streamThemeCache[dark] = (key, theme)
        return theme
    }
}
