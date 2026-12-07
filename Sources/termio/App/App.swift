import AppKit
import Combine
import GhosttyTerminal
import Sparkle
import SwiftUI
import TermioShared

/// AppKit bootstrap. We drive `NSApplication` directly (rather than the SwiftUI
/// `App` lifecycle) so a plain SwiftPM executable launches as a real foreground
/// app — `.regular` activation policy plus an explicit activate — and hosts the
/// SwiftUI tree in a window. This keeps key/focus handling reliable for the
/// terminal surface without needing an Xcode app bundle.
/// The process's SIGPIPE policy, owned here rather than inherited.
///
/// A write to a pipe whose reader exited raises SIGPIPE on the whole process,
/// and its default action kills it. `ghostty_init` happens to ignore the signal,
/// but only once the first surface exists, so anything that ran earlier ran
/// under the default action. The test process, which starts no surface until
/// late in the suite, died of it (#858). Ignored, the write fails with `EPIPE`
/// instead, which every writer already handles.
enum BrokenPipe {
    private static let installed: Void = {
        signal(SIGPIPE, SIG_IGN)
    }()

    static func ignore() {
        installed
    }
}

@main
enum Termio {
    @MainActor
    static func main() {
        // First line of Swift in the process: stamps the launch timeline, whose
        // zero is `exec` (see `LaunchTrace`).
        LaunchTrace.mark("main")
        BrokenPipe.ignore()
        let application = NSApplication.shared
        let delegate = AppDelegate()
        application.delegate = delegate
        application.setActivationPolicy(.regular)
        application.mainMenu = buildMainMenu()
        application.activate(ignoringOtherApps: true)
        application.run()
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    /// The active main window (see `MainWindowController.active`) — for code that can't
    /// hold a controller of its own (the store's reveal verb, pane focus rescue).
    static var mainWindow: NSWindow? {
        MainWindowController.active?.window ?? MainWindowController.all.first?.window
    }
    /// The active main window, where menu commands land.
    private var window: NSWindow? { Self.mainWindow }
    private let settings = AppSettings()
    private lazy var store = TermioStore.restored(settings: settings)
    private var menuBar: MenuBarController?
    /// Rebuilds the main menu when the user rebinds a shortcut in Settings.
    private var keybindingsObserver: NSObjectProtocol?
    private var companionServer: CompanionServer?
    /// The other half of what this Mac serves a phone: the session protocol,
    /// spliced onto the daemon. Exactly one of the two ever runs — see
    /// `MobileAccess.attachesDirectly`.
    private var deviceSpliceServer: DeviceSpliceServer?
    private var settingsWindow: NSWindow?
    private var settingsObserver: AnyCancellable?
    /// Starts/stops the companion server + tunnel as the Mobile Access toggle flips.
    private var mobileAccessObserver: AnyCancellable?
    private var attachModeObserver: AnyCancellable?
    // Drives in-app auto-update. Started only in release builds — a debug build has
    // no Developer-ID signature for Sparkle to validate the appcast's EdDSA against,
    // and we don't want dev runs phoning the update feed. The feed URL and public
    // key live in packaging/Info.plist (SUFeedURL / SUPublicEDKey).
    #if DEBUG
    private let updaterController = SPUStandardUpdaterController(
        startingUpdater: false, updaterDelegate: nil, userDriverDelegate: nil)
    #else
    private let updaterController = SPUStandardUpdaterController(
        startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)
    #endif
    // Folders handed to us by the `termio` CLI (via `open -b sh.termio.app <dir>`)
    // before the window exists, replayed once it does. macOS may deliver the open
    // event during a cold launch, ahead of `applicationDidFinishLaunching`.
    private var pendingOpenURLs: [URL] = []
    // The inspector, owned here and mounted in the focused card's panel of the active
    // window (see `InspectorPanelHost`).
    private var inspectorController: FileBrowserHostingController?
    // Manages the maximize host as a detail opens/closes (see the `store.objectWillChange`
    // sink in `applicationDidFinishLaunching`).
    private var overlayObserver: AnyCancellable?
    // Drives the same host straight off the maximize flag, synchronously (see
    // `store.inspectorMaximizedDidChange`), so the handoff to and from the full-window
    // position lands in the frame the flag flips in.
    private var maximizeObserver: AnyCancellable?
    // Un-collapses the inspector when the user opens a detail (see `store.detailDidOpen`).
    private var detailOpenObserver: AnyCancellable?
    // The floating panel shared by ⌘⇧O Open Quickly and ⌘⇧P Command Palette.
    // Presented as a child window (Xcode Open-Quickly style) because the
    // terminal surfaces are NSViews that draw above any SwiftUI overlay in the
    // hosting view — an in-tree palette is covered by the very terminals it
    // commands. `store.paletteMode` stays the single source of truth; this
    // observer materializes it.
    private var palettePanel: NSPanel?
    private var paletteObserver: AnyCancellable?
    private var paletteResignObserver: NSObjectProtocol?
    // The ghostty-style right-click menu over the terminal surfaces (Copy/Paste + splits);
    // owns the rightMouseDown monitor for the app's lifetime.
    private var terminalContextMenu: TerminalContextMenu?
    private var pasteInterceptor: TermiodPasteInterceptor?
    // The pane drag-to-rearrange gesture (issue #183); owns its
    // mouse monitors for the app's lifetime.
    private var paneDragRearrange: PaneDragRearrange?

    func applicationDidFinishLaunching(_ notification: Notification) {
        LaunchTrace.mark("delegate ready")
        // Dev-only: `TERMIO_TERMINAL_DEBUG=1` turns on the GhosttyTerminal
        // wrapper's own lifecycle + metrics diagnostics, printed to stdout.
        if AppChannel.isDev,
           ProcessInfo.processInfo.environment["TERMIO_TERMINAL_DEBUG"] != nil {
            TerminalDebugLog.isEnabled = true
            TerminalDebugLog.categories = [.lifecycle, .metrics]
        }
        // Dev-only: focus-independent window snapshot for automated UI debugging
        // (see DebugWindowSnapshot).
        if AppChannel.isDev {
            DebugWindowSnapshot.installTrigger()
            DebugSimulatorPointer.installTrigger()
            // Dev-only: opens the inspector on a pane by name, as choosing it
            // from the pane menu does — for an automated session that cannot
            // reach the menu (see DebugSimulatorPointer).
            DistributedNotificationCenter.default().addObserver(
                self, selector: #selector(debugShowInspectorPane(_:)),
                name: Notification.Name("termio.dev.inspector"), object: nil,
                suspensionBehavior: .deliverImmediately)
        }
        // Sweep up session processes a previous instance stranded (crash,
        // force-quit, dev rebuild's kill -9) before this run adds its own.
        StraySessionReaper.reapStrayOrphans()
        // The daemon on this Mac outlives the app, so an update leaves the old
        // process running until something asks it to take on the new binary.
        // Here — before the first control channel opens and long before a pane
        // attaches — is the only moment that costs nobody their session. The
        // probe can block behind a wedged daemon, so it must never delay making
        // the first window.
        DispatchQueue.global(qos: .utility).async {
            TermioStore.reconcileLocalDaemon()
        }
        store.refreshDeviceSessions()
        LaunchTrace.mark("store restored")
        // Task-completion notifications: the delegate must be installed before a
        // notification click can arrive, so wire it before any session runs.
        TaskNotificationCenter.shared.activate(store: store)
        // Count this install as active today, and keep counting across midnight
        // for a Mac that is left running (see `Analytics`).
        Analytics.start(settings: settings)
        // Menu items cache their key equivalents at build time, so rebuild the
        // whole main menu whenever a user rebinds a shortcut in Settings.
        keybindingsObserver = NotificationCenter.default.addObserver(
            forName: .termioKeybindingsChanged, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                NSApp.mainMenu = buildMainMenu()
                // Open surfaces carry the old unbind set, so a shortcut moved onto
                // a ghostty-bound key would be swallowed until relaunch.
                self?.store.applyAppearanceToOpenSurfaces()
            }
        }
        // No inspector column: each card opens the inspector in its own panel. One controller
        // serves them all, mounted in whichever card of the active window has focus.
        let inspector = FileBrowserHostingController(store: store, settings: settings)
        inspectorController = inspector
        InspectorPanelHost.shared.controller = inspector
        let first = MainWindowController(store: store, settings: settings,
                                         selecting: store.selectedSessionID, cascadingFrom: nil)
        LaunchTrace.mark("content installed")
        first.show()
        LaunchTrace.mark("window front")
        applyChromeAppearance()

        // The user opening a detail (a file, a diff, a PR row) is the only thing that
        // un-collapses the inspector — the store raises it as an event rather than the delegate
        // inferring it from `isDetailPresented`, which also goes true when a session switch or a
        // launch restore puts a saved detail back and must not move the panel (issue #272).
        // Delivered on the next runloop so the split geometry the separator binds to is settled.
        detailOpenObserver = store.detailDidOpen
            .receive(on: RunLoop.main)
            .sink { [weak self] in
                MainActor.assumeIsolated { self?.revealInspectorForDetail() }
            }

        // The maximize button itself: applied synchronously, in the same turn the flag flips, so
        // the full-window host is already up when SwiftUI drops the inspector's docked copy. Going
        // through `objectWillChange` below instead would land a runloop late, and the inspector's
        // always-mounted file tree — normally covered by the detail — showed through the gap.
        maximizeObserver = store.inspectorMaximizedDidChange
            .sink { [weak self] maximized in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    MainWindowController.active?.setDetailMaximized(maximized && self.store.isDetailPresented)
                }
            }

        // A detail (file editor, diff, PR/issue) opens in the right inspector, beside the
        // terminal. Its own window controls (hide list / maximize / close) live *in* the detail's
        // header now (see `InspectorDetailChromeButtons`) — so this observer only
        // moves the shared host and drops it once nothing is open. It catches the presentation half
        // of the state (a detail closing out from under a maximized host); the flag's own half is
        // the synchronous observer above.
        // `objectWillChange` fires before the value lands, so read the settled state next runloop.
        overlayObserver = store.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    MainWindowController.active?.setDetailMaximized(self.store.inspectorMaximized && self.store.isDetailPresented)
                    // Nothing left to render: let the host go rather than keep a document's editor
                    // (and its web view) alive behind a closed inspector.
                    if !self.store.isDetailPresented { DetailHost.shared.discard() }
                }
            }

        // Background opacity/blur only show through a non-opaque window, and the
        // window's light/dark appearance follows the selected theme, so both track
        // the settings. `objectWillChange` fires before the value lands, hence the
        // next-tick hop (mirrors the store's re-style observer).
        settingsObserver = settings.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] in
                self?.applyChromeAppearance()
            }

        // Materialize the palette mode as a floating panel. Mapping to shown/
        // hidden lets a mode *switch* (⌘⇧O while the ⌘⇧P palette is up) reuse
        // the live panel — the SwiftUI view tracks `paletteMode` itself; the
        // dedupe keeps the dismiss-path (panel close → nil → sink) from
        // re-entering.
        paletteObserver = store.$paletteMode
            .map { $0 != nil }
            .removeDuplicates()
            .sink { [weak self] shown in
                MainActor.assumeIsolated {
                    if shown { self?.presentCommandPalette() } else { self?.dismissCommandPalette() }
                }
            }

        // Installed before the context menu so the menu can hand its Paste to
        // the same interceptor rather than growing a second copy of the rule.
        pasteInterceptor = TermiodPasteInterceptor(store: store)
        terminalContextMenu = TerminalContextMenu(store: store, pasteInterceptor: pasteInterceptor)
        paneDragRearrange = PaneDragRearrange(store: store)

        menuBar = MenuBarController(store: store) { [weak self] id in
            // The tray's "come look at this" — same verb as a notification click
            // and `termio tab focus` (select + acknowledge + raise).
            self?.store.revealSession(id)
        }

        // Serve the iOS companion app: the live roster, plus PTY bridging for
        // any session the phone attaches to. Bound to localhost; a tunnel
        // fronts it for remote use.
        let companion = CompanionServer(
            rosterProvider: { [weak store] in
                store?.companionRoster() ?? CompanionRoster(projects: [])
            },
            attachSession: { [weak store] id in
                store?.companionAttachment(for: id)
            },
            startSession: { [weak store] projectID, agent in
                store?.companionStartSession(projectID: projectID, agent: agent)
            },
            stopSession: { [weak store] sessionID in
                store?.companionStopSession(sessionID: sessionID) ?? false
            },
            startScratchTerminal: { [weak store] workspaceID in
                store?.companionStartScratchTerminal(workspaceID: workspaceID)
            },
            startSSHSession: { [weak store] host, workspaceID in
                store?.companionStartSSHSession(host: host, workspaceID: workspaceID)
            }
        )
        companionServer = companion
        // Serving and publishing are one decision, so they fail as one: a
        // second instance that loses the race for the port must not leave a
        // public URL pointing at it.
        companion.onListenerFailed = {
            Log.companion.error("not serving — taking the public tunnel down")
            TunnelManager.shared.suspend()
        }
        // Mobile Access is the master switch: only serve (and resume the public
        // tunnel) when it's on. The token gate in the server is what makes
        // fronting it with a tunnel safe.
        let splice = DeviceSpliceServer()
        deviceSpliceServer = splice
        splice.onListenerFailed = {
            Log.companion.error("device splice not serving — taking the public tunnel down")
            TunnelManager.shared.suspend()
        }

        // Built-in Tailscale follows Allow Paired Devices and Direct Attach from
        // launch, not from the first time Pairing is opened: a node turned on
        // from a terminal while either is off would otherwise stay reachable.
        _ = PairingModel.shared
        BuiltInTailscale.shared.refresh()
        if MobileAccess.shared.isEnabled {
            startServing()
            TunnelManager.shared.startIfEnabled()
        }
        // React to the Settings toggle. `dropFirst` skips the value already
        // handled by the launch branch above, so we never double-start.
        mobileAccessObserver = MobileAccess.shared.$isEnabled
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] enabled in
                if enabled {
                    self?.startServing()
                    TunnelManager.shared.startIfEnabled()
                } else {
                    // Fully dark: drop live phones and kill the public URL.
                    self?.stopServing()
                    TunnelManager.shared.suspend()
                }
            }
        // Which server answers is one decision with two consequences — the port
        // the phone dials and the port the tunnel fronts — so the swap and the
        // tunnel restart happen together or the published URL points at a port
        // nothing answers on.
        attachModeObserver = MobileAccess.shared.$attachesDirectly
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] _ in
                guard MobileAccess.shared.isEnabled else { return }
                self?.stopServing()
                self?.startServing()
                TunnelManager.shared.restartIfRunning()
            }

        if !pendingOpenURLs.isEmpty {
            let urls = pendingOpenURLs
            pendingOpenURLs = []
            openProjects(at: urls)
        }

        maybePromptForSessionControl()
        LaunchTrace.mark("launched")
        LaunchTrace.whenLaunchSettles {}
    }

    /// Start whichever server the Mobile pane's Direct Attach switch selects.
    /// Exactly one: a Mac answering on both ports would be telling a phone two
    /// different stories about where its sessions live.
    private func startServing() {
        if MobileAccess.shared.attachesDirectly {
            deviceSpliceServer?.start()
        } else {
            companionServer?.start()
        }
    }

    /// Stop both, unconditionally. The switch may already have moved by the time
    /// this runs, and stopping only the server the *current* value names would
    /// leave the other one holding its port.
    private func stopServing() {
        companionServer?.stop()
        deviceSpliceServer?.stop()
    }

    /// A one-time, first-run offer to let agents coordinate. Enabling session control
    /// edits the user's global agent config (a `CLAUDE.md` note + status hooks), so we
    /// ask once rather than turn it on silently. Deferred a beat so it sheets onto a
    /// settled window. Shown only when never asked and not already on; either choice
    /// records that we've asked, so it never nags again.
    private func maybePromptForSessionControl() {
        guard !settings.sessionControlPrompted, !settings.sessionControlEnabled else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            guard let self else { return }
            let alert = NSAlert()
            alert.messageText = localized("Let your agents coordinate?")
            alert.informativeText = localized("""
                termio can teach the agents you run (Claude Code, Codex, …) a `termio \
                tab` command so they can see, drive, and read each other's tabs \
                in a project.

                Enabling adds a short note to your ~/.claude/CLAUDE.md and installs \
                status hooks. You can turn it off anytime in Settings ▸ Agents.
                """)
            alert.addButton(withTitle: localized("Enable"))
            alert.addButton(withTitle: localized("Not Now"))
            settings.sessionControlPrompted = true
            if alert.runModal() == .alertFirstButtonReturn {
                settings.sessionControlEnabled = true
            }
        }
    }

    /// termio is single-window, so terminating with the last window would make ⌘W a
    /// quit. Quitting no longer ends anything — the daemon owns the PTYs and keeps
    /// them (see `applicationWillTerminate`) — but it does tear down the mounted
    /// surfaces and stop the banners, so the app stays running with its window closed
    /// and the Dock icon brings it back (see `applicationShouldHandleReopen`). ⌘W ends
    /// the session it is aimed at, which is still the only verb that ends one.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    /// Coming back to the app is the retry a failed roster never had. A machine
    /// that refused while the user was away — asleep laptop, network change, an
    /// ssh problem they just went and fixed — stayed refused on screen until
    /// something else happened to re-ask (issue #498: the only manual path was
    /// switching devices). Scoped to the failed state on another machine, so
    /// ordinary app switching never spawns an ssh.
    func applicationDidBecomeActive(_ notification: Notification) {
        if case .failed = store.deviceSessions, !store.currentDevice.isLocal {
            store.refreshDeviceSessions()
        }
    }

    /// Dock click (or `open -b sh.termio.app`) with the window closed. The window
    /// survived its close, so it is re-shown rather than rebuilt — the sessions kept
    /// running in its view tree the whole time.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if !hasVisibleWindows { showMainWindow() }
        return true
    }

    /// Brings the main window back and repaints the terminal it reveals: a surface that
    /// spent time off-screen stops ticking and comes back unpainted until the next
    /// keystroke (the same rescue `windowDidDeminiaturize` applies).
    private func showMainWindow() {
        guard let controller = MainWindowController.active ?? MainWindowController.all.first else { return }
        controller.show()
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Shows the store's selection in a window. With every window closed there is no
    /// active one, and `revealSession` picks the window and hands it the session.
    private func revealSelection() {
        if let id = store.selectedSessionID {
            store.revealSession(id)
        } else {
            showMainWindow()
        }
    }

    /// The Dock icon's menu leads with New Window, as Terminal's and Safari's do. AppKit
    /// adds the window list and the standard items under it.
    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu()
        menu.addItem(withTitle: localized("New Window"), action: #selector(newWindow(_:)), keyEquivalent: "")
            .target = self
        return menu
    }

    /// File ▸ New Window and the Dock menu — another main window, starting on the same
    /// session as the active one. Rex's `client.window.new`: the new window becomes active,
    /// so that session's terminal moves to it and the window left behind shows where it went.
    @objc func newWindow(_ sender: Any?) {
        openWindow(selecting: store.selectedSessionID)
    }

    /// The sidebar row's Open in New Window: a new main window showing `id`.
    func openWindow(selecting id: Session.ID?) {
        MainWindowController(store: store, settings: settings, selecting: id,
                             cascadingFrom: window).show()
        NSApp.activate(ignoringOtherApps: true)
    }

    /// View ▸ Show/Hide Sidebar when no main window is key — the toggle in a main window
    /// reaches its own controller first, through the responder chain.
    @objc func toggleNavigator(_ sender: Any?) {
        MainWindowController.active?.toggleNavigator(sender)
    }

    /// View ▸ Toggle Full Screen (⌃⌘F).
    ///
    /// macOS moved its own full-screen shortcut to globe-F in Monterey and pins
    /// that onto the Enter/Exit Full Screen item AppKit inserts — so ⌃⌘F, what a
    /// decade of Mac apps taught and what ghostty binds, reaches nothing. This is
    /// ghostty's own answer, verbatim: an item AppKit will not take over, which
    /// means neither the reserved titles nor `NSWindow.toggleFullScreen(_:)`
    /// (ghostty ships "Toggle Full Screen" on `toggleGhosttyFullScreen:`).
    /// Ghostty's binding on the same key is unbound inside the surface (see
    /// `applyAppearance`), or the terminal would swallow it first.
    @objc func toggleFullScreenCommand(_ sender: Any?) {
        window?.toggleFullScreen(nil)
    }

    /// Quitting detaches; it does not end a session. The daemon owns every PTY and
    /// outlives the app (`TermiodClient.spawnDaemon` gives it its own session), so a
    /// working agent keeps working and the next launch reattaches to it. What has to
    /// happen here is the bookkeeping only the running app holds.
    /// Only a real quit reaches here; closing the window does not.
    func applicationWillTerminate(_ notification: Notification) {
        // A delivered banner taps back into a window that is going away.
        TaskNotificationCenter.shared.withdrawAll()
        // Tree edits are debounced (see `persistSoon`), so flush before the
        // process goes away or the last selection change is lost.
        store.persistNow()
        store.detachAllSessions()
        RemotePreviewStorage.cleanup()
    }


    /// Entry point for the `termio` CLI and for session deep links: macOS
    /// delivers both the folder passed to `open -b sh.termio.app <dir>` and any
    /// clicked `termio:tab_…` link here. Because termio is single-instance, an
    /// already-running app receives this in place, so the project opens in the
    /// existing window rather than spawning a second one.
    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls where url.scheme == AppChannel.urlScheme {
            store.openSessionLink(url)
        }
        let directories = urls.filter { $0.scheme != AppChannel.urlScheme }
        if !directories.isEmpty { openProjects(at: directories) }
    }

    /// Adds each directory as a project in the one shared store and brings the
    /// window forward. Called before the window exists buffers into `pendingOpenURLs`.
    private func openProjects(at urls: [URL]) {
        guard window != nil else {
            pendingOpenURLs.append(contentsOf: urls)
            return
        }
        let directories = urls.filter {
            (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        }
        guard !directories.isEmpty else { return }
        for url in directories {
            store.addProject(at: url)
        }
        NSApp.activate(ignoringOtherApps: true)
        revealSelection()
    }

    /// Applies the user's appearance mode. `.system` leaves every surface tracking
    /// the OS (termio keeps a separate terminal theme per appearance, and libghostty
    /// switches between them in step); `.light`/`.dark` pin a fixed `NSAppearance`
    /// app-wide, which the title bar, traffic lights, scrollbars, and the terminal's
    /// effective appearance (hence its light/dark theme) all follow together.
    private func applyChromeAppearance() {
        let appearance: NSAppearance?
        switch settings.appearanceMode {
        case .system: appearance = nil
        case .light: appearance = NSAppearance(named: .aqua)
        case .dark: appearance = NSAppearance(named: .darkAqua)
        }
        NSApp.appearance = appearance
        for controller in MainWindowController.all { controller.window.appearance = appearance }
        settingsWindow?.appearance = appearance
        // Behind the transparent title bar, so the header band is the page's colour.
        settingsWindow?.backgroundColor = settings.terminalBackgroundColor
    }

    /// Opens (or refocuses) the preferences window. Reached via the responder
    /// chain from the menu item, which targets `nil`. The window is kept alive
    /// (not released on close) so reopening preserves nothing-to-rebuild state.
    /// ⌘, lands on whatever tab the user last had open (the platform convention
    /// — Safari, Xcode), falling back to the first tab on a fresh install;
    /// deep-linked opens (`openSettings(initialTab:)`) still pick their own.
    @objc func showSettings(_ sender: Any?) {
        // "mobile" was a tab of its own; its controls now live in Server.
        let remembered = UserDefaults.standard.string(forKey: SettingsTab.lastOpenKey)
            .flatMap { $0 == "mobile" ? .server : SettingsTab(rawValue: $0) }
        openSettings(initialTab: remembered ?? .general)
    }

    /// Opens the pairing QR (RFC §D9) from the menu bar or the command palette.
    /// The QR is a sheet over this Mac's Pairing section, so the request waits
    /// for that section to come on screen and open it.
    @objc func pairPhone(_ sender: Any?) {
        PairingModel.shared.showsSheet = true
        openSettings(initialTab: .server)
    }

    private static let settingsMinSize = NSSize(width: 720, height: 540)
    private static let settingsMaxSize = NSSize(width: 900, height: 750)

    /// Opens (or refocuses) the preferences window on a specific tab. The content
    /// view is rebuilt each call so the requested tab takes effect even when the
    /// window is reused — harmless because every control binds straight to
    /// `AppSettings`, so there is no transient UI state to preserve.
    func openSettings(initialTab: SettingsTab) {
        if settingsWindow == nil {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 900, height: 680),
                styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                backing: .buffered,
                defer: false
            )
            window.title = localized("Settings")
            // System Settings–style chrome: a unified toolbar carries the sidebar
            // separator and the detail pane's title/subtitle. The window is
            // resizable so short panes don't force a fixed slab of empty space.
            window.toolbarStyle = .unified
            // No band or rule of its own: each surface runs up behind the title.
            window.titlebarAppearsTransparent = true
            window.titlebarSeparatorStyle = .none
            // The header draws the page's name itself, after the Back and Forward
            // buttons. The window keeps its title for the Window menu and VoiceOver.
            window.titleVisibility = .hidden
            window.isReleasedWhenClosed = false

            // A bounded window, like System Settings: the pages are columns of
            // rows, and past this size a row is a label and a control with an
            // empty stretch between them.
            let minSize = Self.settingsMinSize
            let maxSize = Self.settingsMaxSize
            window.minSize = minSize
            window.contentMinSize = minSize
            window.maxSize = maxSize
            window.contentMaxSize = maxSize

            // Remember the user's size/position across launches. The restore path
            // uses setFrame:, which ignores minSize, so clamp any stale tiny frame.
            let restored = window.setFrameAutosaveName("TermioSettingsWindow")
            let frame = window.frame
            let fitted = NSSize(
                width: min(max(frame.width, minSize.width), maxSize.width),
                height: min(max(frame.height, minSize.height), maxSize.height))
            if fitted != frame.size {
                var clamped = frame
                clamped.size = fitted
                window.setFrame(clamped, display: false)
            }
            if !restored { window.center() }
            window.backgroundColor = settings.terminalBackgroundColor
            settingsWindow = window
        }
        // The same bounds on the root: NSHostingView writes the SwiftUI tree's
        // minimum and maximum into the window's content limits, replacing the
        // ones set above.
        settingsWindow?.contentView = NSHostingView(rootView: SettingsView(
            settings: settings,
            store: store,
            initialTab: initialTab,
            onSSHConnect: { [weak self] host in
                guard let self else { return }
                self.store.addSSHSession(host: host)
                // The new session is selected in the store; surface the main
                // window over Settings so the connection is immediately visible.
                self.revealSelection()
            },
            onSetUpKey: { [weak self] host, publicKey in
                guard let self else { return }
                self.store.addKeyInstallSession(host: host, publicKey: publicKey)
                // Same reason as above, and more so: this session opens on a
                // password prompt waiting to be answered.
                self.revealSelection()
            }
        ).frame(minWidth: Self.settingsMinSize.width, maxWidth: Self.settingsMaxSize.width,
                 minHeight: Self.settingsMinSize.height, maxHeight: Self.settingsMaxSize.height))
        settingsWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// File ▸ Open Project… — opens a project on the machine the current workspace
    /// belongs to: the folder picker here, a path on that box in a workspace that
    /// is a box's (see `presentOpenProjectPanel`). Reached via the responder chain
    /// (the menu item targets `nil`), the same nil-target routing the Settings
    /// item uses.
    @objc func openProject(_ sender: Any?) {
        store.presentOpenProjectPanel()
    }

    /// File ▸ New Terminal (⌘T) and the sidebar's `+` — a shell in the focused
    /// session's directory, beside that session (see `addTerminalHere`). Reached via the responder chain (the menu
    /// item targets `nil`), like the other app actions.
    @objc func newTerminalHere(_ sender: Any?) {
        store.addTerminalHere()
    }

    /// A host row of the File menu's New SSH Connection submenu (see
    /// `menuNeedsUpdate`) — opens a terminal running `ssh` to the
    /// picked alias, carried in `representedObject`, filed among This Mac's loose
    /// sessions.
    @objc func newSSHHost(_ sender: NSMenuItem) {
        guard let alias = sender.representedObject as? String else { return }
        store.addSSHSession(host: alias)
    }

    /// A row of the Connect to… submenu — first contact with a machine from
    /// `~/.ssh/config`. Opening a terminal on it is the connection: `termiod` is
    /// installed there if missing, the handshake records which device the alias
    /// reaches, and the machine becomes the current device, because reaching for a
    /// box is also saying that is where you are about to work.
    @objc func connectToDevice(_ sender: NSMenuItem) {
        guard let alias = sender.representedObject as? String else { return }
        store.addRemoteTerminal(host: alias)
    }

    /// The submenu's trailing "Add Host…" row — the same Add Host form Settings ▸
    /// SSH carries, presented as a sheet over the main window, then connecting to
    /// the host it just appended to `~/.ssh/config` (from this menu the point of
    /// adding a machine is to open it). One-off connections that shouldn't touch
    /// the config stay available as the command palette's New SSH Connection.
    @objc func addSSHHost(_ sender: Any?) {
        guard let presenter = window?.contentViewController else { return }
        let hostVC = NSHostingController(rootView: AddSSHHostSheet(
            existingAliases: Set(SSHConfigFile.hosts().map(\.alias))
        ))
        hostVC.rootView.completion = { [weak self, weak presenter, weak hostVC] alias in
            guard let hostVC else { return }
            presenter?.dismiss(hostVC)
            if let alias { self?.store.addSSHSession(host: alias) }
        }
        presenter.presentAsSheet(hostVC)
    }

    /// View ▸ Show Project Files — opens or closes the focused card's panel. Reached via the
    /// responder chain (the menu item targets `nil`), like the other app actions.
    @objc private func debugShowInspectorPane(_ note: Notification) {
        guard let name = note.object as? String, let tab = InspectorTab(rawValue: name) else { return }
        DispatchQueue.main.async { [self] in
            store.inspectorTab = tab
            if !store.inspectorVisible { toggleFilesInspector(nil) }
        }
    }

    @objc func toggleFilesInspector(_ sender: Any?) {
        store.inspectorVisible.toggle()
    }

    /// Edit ▸ Paste. File URLs copied in Finder become absolute paths at the
    /// focused terminal; everything else goes down the responder chain as a
    /// normal `paste:`. A distinct selector so forwarding `paste:` cannot
    /// re-enter this method.
    @objc func pasteFromEditMenu(_ sender: Any?) {
        if pasteInterceptor?.pasteIntoFocusedTerminal() == true { return }
        NSApp.sendAction(#selector(NSText.paste(_:)), to: nil, from: sender)
    }

    /// ⌘F: broadcast so any on-screen file editor opens its find bar.
    @objc func showEditorFindBar(_ sender: Any?) {
        NotificationCenter.default.post(name: .termioShowFindBar, object: nil)
    }

    /// ⌘G / ⇧⌘G: step the open find bar through its matches. Broadcast the way ⌘F is, so they
    /// work with the keyboard in the find field or in the document.
    @objc func findNextMatch(_ sender: Any?) {
        NotificationCenter.default.post(name: .termioFindNext, object: nil)
    }

    @objc func findPreviousMatch(_ sender: Any?) {
        NotificationCenter.default.post(name: .termioFindPrevious, object: nil)
    }

    /// ⌘E: the editor's selection becomes the find query.
    @objc func useSelectionForFind(_ sender: Any?) {
        NotificationCenter.default.post(name: .termioUseSelectionForFind, object: nil)
    }

    /// Opens the focused card's panel for a freshly opened detail, at the width it last had.
    private func revealInspectorForDetail() {
        if !store.inspectorVisible { store.inspectorVisible = true }
    }


    /// Termio ▸ Check for Updates… — hands off to Sparkle's standard update flow.
    /// Reached via the responder chain (the menu item targets `nil`), the same
    /// nil-target routing the other app-menu items use.
    @objc func checkForUpdates(_ sender: Any?) {
        updaterController.checkForUpdates(sender)
    }

    // MARK: - Split panes & palettes (View menu / ⌘⇧O / ⌘⇧P)

    /// View ▸ Open Quickly… (⌘⇧O) — the *things* palette: jump to any session.
    /// Pressing it while the Command Palette is up switches modes in place.
    @objc func toggleOpenQuickly(_ sender: Any?) {
        store.paletteMode = store.paletteMode == .openQuickly ? nil : .openQuickly
    }

    /// View ▸ Command Palette… (⌘⇧P) — the *verbs* palette: run an app action
    /// (see `presentCommandPalette`).
    @objc func toggleCommandPalette(_ sender: Any?) {
        store.paletteMode = store.paletteMode == .commands ? nil : .commands
    }

    /// Floats the palette as a borderless key panel, top-centered over the main
    /// window and attached as a child so it rides window moves. No backdrop —
    /// the panel just floats, Spotlight-style. Clicking anywhere else (the
    /// panel resigning key) dismisses it.
    private func presentCommandPalette() {
        guard palettePanel == nil, let window else { return }
        let size = CommandPaletteView.panelSize
        let panel = KeyBorderlessPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isMovable = false
        let hosting = NSHostingView(rootView: CommandPaletteView(onClose: { [weak self] in
            self?.store.paletteMode = nil
        }).environmentObject(store))
        panel.contentView = Self.paletteBackdrop(around: hosting)

        let frame = window.frame
        panel.setFrameOrigin(NSPoint(
            x: frame.midX - size.width / 2,
            y: frame.maxY - 140 - size.height
        ))
        window.addChildWindow(panel, ordered: .above)
        panel.makeKeyAndOrderFront(nil)
        // The shadow shape is computed before the masked backdrop renders,
        // leaving a square shadow slab poking out at the corners; recompute
        // it after the first frame.
        DispatchQueue.main.async { panel.invalidateShadow() }
        palettePanel = panel

        // Click-away/⌘-tab dismissal: losing key closes the palette. The store
        // flag is the source of truth, so route through it (the observer then
        // calls `dismissCommandPalette` exactly once).
        paletteResignObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification, object: panel, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.store.paletteMode = nil }
        }
    }

    /// The palette's translucent backdrop. It must live here in AppKit:
    /// SwiftUI materials only sample content *within their own window*, and
    /// the palette panel contains nothing but the palette, so they render as
    /// an opaque grey slab.
    ///
    /// Liquid Glass on macOS 26: `cornerRadius` alone only rounds the glass
    /// "lens" — the window-server backdrop stays a square slab poking out at
    /// the corners; `clipsToBounds = true` is what actually clips it.
    /// Pre-26 fallback: `NSVisualEffectView`, where `maskImage` (not layer
    /// corner rounding) is the one mechanism that clips the backdrop region
    /// and the window shadow to the rounded shape.
    static func paletteBackdrop(around hosting: NSView) -> NSView {
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView()
            glass.cornerRadius = 18
            glass.clipsToBounds = true
            glass.contentView = hosting
            return glass
        }
        let effect = NSVisualEffectView()
        effect.material = .popover
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.maskImage = roundedRectMask(cornerRadius: 18)
        hosting.translatesAutoresizingMaskIntoConstraints = false
        effect.addSubview(hosting)
        NSLayoutConstraint.activate([
            hosting.leadingAnchor.constraint(equalTo: effect.leadingAnchor),
            hosting.trailingAnchor.constraint(equalTo: effect.trailingAnchor),
            hosting.topAnchor.constraint(equalTo: effect.topAnchor),
            hosting.bottomAnchor.constraint(equalTo: effect.bottomAnchor),
        ])
        return effect
    }

    /// A stretchable rounded-rect alpha mask for `NSVisualEffectView.maskImage`.
    /// Cap insets keep the corners pixel-exact at any panel size.
    private static func roundedRectMask(cornerRadius: CGFloat) -> NSImage {
        let edge = cornerRadius * 2 + 1
        let image = NSImage(size: NSSize(width: edge, height: edge), flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect, xRadius: cornerRadius, yRadius: cornerRadius).fill()
            return true
        }
        image.capInsets = NSEdgeInsets(
            top: cornerRadius, left: cornerRadius, bottom: cornerRadius, right: cornerRadius)
        image.resizingMode = .stretch
        return image
    }

    private func dismissCommandPalette() {
        guard let panel = palettePanel else { return }
        if let observer = paletteResignObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        paletteResignObserver = nil
        window?.removeChildWindow(panel)
        panel.orderOut(nil)
        palettePanel = nil
        // Hand key back to the main window — but not when the palette closed
        // because the whole app deactivated (a ⌘-tab away must not be undone).
        if NSApp.isActive { window?.makeKeyAndOrderFront(nil) }
    }

    /// View ▸ Split Right (⌘D) — splits the focused pane side-by-side, opening a
    /// fresh terminal in the same project.
    @objc func splitPaneRight(_ sender: Any?) {
        store.splitSelectedPane(.horizontal)
    }

    /// View ▸ Split Left — side-by-side, with the new terminal on the leading side.
    @objc func splitPaneLeft(_ sender: Any?) {
        store.splitSelectedPane(.horizontal, slot: .first)
    }

    /// View ▸ Split Down (⌘⇧D) — splits the focused pane stacked.
    @objc func splitPaneDown(_ sender: Any?) {
        store.splitSelectedPane(.vertical)
    }

    /// View ▸ Split Up — stacked, with the new terminal above.
    @objc func splitPaneUp(_ sender: Any?) {
        store.splitSelectedPane(.vertical, slot: .first)
    }

    /// View ▸ Ungroup — collapses the focused pane out of the layout. The session
    /// itself stays alive in the sidebar; ending it is ⌘W. Ships unbound, so this
    /// only runs from the menu or a key the user assigned.
    @objc func ungroupPane(_ sender: Any?) {
        let frontmost = CloseCommand.frontmost(mainWindow: window, palettePanel: palettePanel)
        guard CloseCommand.actsOnTerminal(frontmost) else { return }
        store.ungroupSelectedPane()
    }

    /// File ▸ Close Session (⌘W) — Chrome's Close Tab: it ends the focused session,
    /// collapsing its pane if it held one. With no session on screen it falls
    /// through to closing the window, the way Chrome's last tab does; that close is
    /// just a close, with the app and every remaining session still running (#242).
    @objc func closeSelectedSession(_ sender: Any?) {
        performClose(sender, closingSession: store.selectedSessionID != nil)
    }

    /// File ▸ Close Window (⌘⇧W) — closes the frontmost window regardless of what
    /// is selected, so it dismisses Settings when Settings is what's in front.
    @objc func closeMainWindow(_ sender: Any?) {
        performClose(sender, closingSession: false)
    }

    /// Shared body of the two close keys. Menu actions hang off the app delegate
    /// rather than a window, so the target is resolved here (see `CloseCommand`):
    /// without it, ⌘W pressed in Settings reaches past it and ends a session in
    /// the terminal behind.
    private func performClose(_ sender: Any?, closingSession: Bool) {
        let frontmost = CloseCommand.frontmost(mainWindow: window, palettePanel: palettePanel)
        switch CloseCommand.action(for: frontmost, closingSession: closingSession) {
        case .nothing:
            break
        case .dismissPalette:
            // The store flag owns the palette's presentation; the observer tears
            // the panel down (see `presentCommandPalette`).
            store.paletteMode = nil
        case .closeKeyWindow:
            NSApp.keyWindow?.performClose(sender)
        case .closeSession:
            guard let id = store.selectedSessionID else { break }
            store.requestCloseSession(id)
        case .closeMainWindow:
            window?.performClose(sender)
        }
    }

    /// View ▸ Zoom Split (⌘⇧↩) — maximise the focused pane, or restore the split.
    @objc func toggleSplitZoom(_ sender: Any?) {
        store.toggleSelectedPaneZoom()
    }

    // Font size drives the persisted `fontSize` setting, so a bump survives
    // relaunch and re-styles every open surface at once (the store's settings
    // observer reapplies appearance). Clamped to the Appearance stepper's range.
    @objc func increaseFontSize(_ sender: Any?) {
        settings.fontSize = min(32, (settings.fontSize + 1).rounded())
    }

    @objc func decreaseFontSize(_ sender: Any?) {
        settings.fontSize = max(8, (settings.fontSize - 1).rounded())
    }

    @objc func resetFontSize(_ sender: Any?) {
        settings.fontSize = 13
    }

    @objc func focusPaneLeft(_ sender: Any?) { store.focusPane(.left) }
    @objc func focusPaneRight(_ sender: Any?) { store.focusPane(.right) }
    @objc func focusPaneUp(_ sender: Any?) { store.focusPane(.up) }
    @objc func focusPaneDown(_ sender: Any?) { store.focusPane(.down) }

    // Session ▸ Next/Previous — cycles the sidebar selection in its visual
    // order, wrapping at the ends (see `selectAdjacentSession`).
    @objc func nextSession(_ sender: Any?) { store.selectAdjacentSession(1) }
    @objc func previousSession(_ sender: Any?) { store.selectAdjacentSession(-1) }

    /// The Session menu rows currently marked working, so the comet timer can
    /// advance them while the menu is open (see `menuWillOpen`). Rebuilt on
    /// every `fillSessionMenu`.
    private var sessionMenuWorkingItems: [NSMenuItem] = []
    private var sessionMenuCometTimer: Timer?
    private var sessionMenuCometPhase: Double = 0

    /// A row of the Session menu's jump list (see `fillSessionMenu`).
    @objc func revealSessionFromMenu(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let id = UUID(uuidString: raw) else { return }
        store.revealSession(id)
    }

    /// The selected session's project when it's a real git folder — the target
    /// of the Branch menu's verbs, GitHub Desktop's "current repository". A loose
    /// session (no project) and a non-repo folder ("—" branch) don't qualify, so
    /// the Branch menu dims for them.
    private var currentBranchProject: Project? {
        guard let id = store.selectedSessionID,
              let project = store.project(for: id),
              project.branch != "—" else { return nil }
        return project
    }

    /// File ▸ New Pull Request — GitHub Desktop's browser hand-off, verbatim:
    /// opens the forge's compare page for the project's current branch. termio never authors the PR —
    /// committing and pushing stay in the terminal — so an unpushed branch gets
    /// an explainer, not a push.
    @objc func newPullRequest(_ sender: Any?) {
        guard let project = currentBranchProject else { return }
        let dir = project.path
        Task { @MainActor in
            if let url = await GitService.newPullRequestPage(in: dir) {
                NSWorkspace.shared.open(url)
            } else {
                let alert = NSAlert()
                alert.messageText = localized("Couldn’t open a pull request page")
                alert.informativeText = localized("Push the current branch to the repository’s remote first, then try again. (The remote also needs to be a forge Termio recognizes: GitHub, GitLab, Bitbucket, or Gitea.)")
                alert.alertStyle = .warning
                alert.runModal()
            }
        }
    }
}

/// Items whose shape depends on how many devices exist are found by tag when
/// the File menu opens, and everything around them has to survive the refresh, so the item is reconfigured
/// in place rather than the menu rebuilt.
enum DeviceMenuTag {
    static let newTerminal = 7301
    static let connectTo = 7303
}

/// The "Connect to… ▸" parent item — the verb that reaches a machine used before,
/// filled the same lazy way as the others with the `~/.ssh/config` aliases no
/// device answers to yet. Hidden while there are none (see `refreshDeviceItems`):
/// a row listing nothing is the dead end this replaces.
@MainActor
private func makeConnectToItem() -> NSMenuItem {
    let item = NSMenuItem(title: localized("Connect to…"), action: nil, keyEquivalent: "")
    item.tag = DeviceMenuTag.connectTo
    let submenu = NSMenu(title: localized("Connect to…"))
    submenu.delegate = NSApp.delegate as? AppDelegate
    item.submenu = submenu
    return item
}

/// The "New SSH Connection ▸" parent item, filled by the AppDelegate on open.
/// Its submenu lists the connectable `Host` aliases from `~/.ssh/config`, filled on
/// every open, so a config edit shows up without any change-notification plumbing.
@MainActor
private func makeNewSSHItem() -> NSMenuItem {
    let item = NSMenuItem(title: localized("New SSH Connection"), action: nil, keyEquivalent: "")
    let submenu = NSMenu(title: localized("New SSH Connection"))
    submenu.delegate = NSApp.delegate as? AppDelegate
    item.submenu = submenu
    return item
}

extension AppDelegate: NSMenuDelegate {
    /// Serves every menu this delegate is attached to, told apart by title. Most
    /// are filled from scratch on each open — the Session menu, New SSH Connection,
    /// Connect to…. The File menu instead holds a few device-aware items among items
    /// this delegate does not own, so they are refreshed in place.
    func menuNeedsUpdate(_ menu: NSMenu) {
        // The File menu is refreshed in place: it holds items this delegate
        // doesn't own, so emptying it would take the rest of the menu with it.
        switch menu.title {
        case localized("File"):
            refreshDeviceItems(in: menu)
            return
        default:
            break
        }
        menu.removeAllItems()
        switch menu.title {
        case localized("Tab"):
            fillSessionMenu(menu)
        case localized("New SSH Connection"):
            fillNewSSHMenu(menu)
        case localized("Connect to…"):
            fillConnectToMenu(menu)
        default:
            break
        }
    }

    /// Reshapes every device-aware item this menu carries, each time it opens, so
    /// a machine that came or went since the last look is reflected without any
    /// change-notification plumbing.
    private func refreshDeviceItems(in menu: NSMenu) {
        // AppKit runs this during its key-equivalent sweep as well as on open, so
        // the roster is read once per pass rather than once per item — reading
        // `~/.ssh/config` for "Connect to…" is the expensive half.
        let known = DeviceRoster.known(in: store)
        for item in menu.items {
            switch item.tag {
            case DeviceMenuTag.newTerminal:
                refreshNewTerminalItem(item, command: .newTerminal)
            case DeviceMenuTag.connectTo:
                item.isHidden = DeviceRoster.unusedAliases(known: known).isEmpty
            default:
                continue
            }
        }
    }

    /// Points one "new terminal" item at the current device. Always a plain verb,
    /// however many machines are known: New Terminal opens on the device the
    /// selection is on — that already made the choice, and asking again turns
    /// one decision into two. It also kept the count of known machines visible in a
    /// menu that is about starting a shell, not about picking a computer.
    private func refreshNewTerminalItem(_ item: NSMenuItem, command: KeyCommandID?) {
        item.submenu = nil
        item.action = #selector(newTerminalHere(_:))
        item.target = self
        if let command { item.applyShortcut(for: command) }
    }

    /// Fills the Session menu: the cycling and close verbs, then a live jump
    /// list — one submenu per project holding its session rows, mirroring the
    /// sidebar's hierarchy (the user's choice over Chrome's flat tab list).
    /// Rows keep the tray roster's vocabulary (brand mark or working comet,
    /// trailing green/amber dot, checkmark on the selected session); since a
    /// submenu hides its dots until hovered, each project row rolls up its most
    /// urgent resting cue (amber outranks green) and wears the checkmark for a
    /// selection it contains. Rebuilt on every open so the list, the dots, and
    /// the rebindable shortcuts are always current. Flattened order matches
    /// `selectAdjacentSession`'s cycling exactly.
    private func fillSessionMenu(_ menu: NSMenu) {
        sessionMenuWorkingItems.removeAll()
        menu.addItem(
            withTitle: localized("Next Tab"),
            action: #selector(nextSession(_:)),
            command: .nextSession
        )
        menu.addItem(
            withTitle: localized("Previous Tab"),
            action: #selector(previousSession(_:)),
            command: .previousSession
        )

        let groups = store.sidebarSessionGroups
        // With more than one machine, a project header names its machine too.
        let manyHosts = store.hasMultipleWorkspaces
        var previousTier: SessionGroup.Tier?
        for group in groups {
            let sessions = group.sessions
            // A host's loose sessions and its projects are different tiers, as in
            // the sidebar — a divider at each tier change keeps them read apart
            // (and the first one separates the whole list from the verbs above).
            if group.tier != previousTier { menu.addItem(.separator()) }
            previousTier = group.tier
            let header = group.header(namesHost: manyHosts)
            let projectItem = NSMenuItem(title: header, action: nil, keyEquivalent: "")
            let submenu = NSMenu(title: header)
            for session in sessions {
                let status = store.status(for: session.id)
                let title = store.displayTitle(for: session)
                let item = NSMenuItem(
                    title: title,
                    action: #selector(revealSessionFromMenu(_:)),
                    keyEquivalent: ""
                )
                item.target = self
                item.representedObject = session.id.uuidString
                // A working row swaps the brand mark for the sidebar's comet;
                // the timer started in `menuWillOpen` spins it while the menu
                // is open, exactly as the tray's roster does.
                if status == .working {
                    item.image = sessionCometImage(phase: sessionMenuCometPhase)
                    sessionMenuWorkingItems.append(item)
                } else {
                    item.image = agentMenuImage(for: session.agent)
                }
                item.attributedTitle = sessionMenuRowTitle(title, status: status)
                if session.id == store.selectedSessionID { item.state = .on }
                submenu.addItem(item)
            }
            projectItem.submenu = submenu
            let statuses = sessions.map { store.status(for: $0.id) }
            let rollup: SessionStatus = statuses.contains(.needsAttention) ? .needsAttention
                : statuses.contains(.done) ? .done
                : .idle
            projectItem.attributedTitle = sessionMenuRowTitle(header, status: rollup)
            if sessions.contains(where: { $0.id == store.selectedSessionID }) {
                projectItem.state = .on
            }
            menu.addItem(projectItem)
        }
    }

    /// While a menu is open its modal event-tracking loop stops SwiftUI's
    /// `TimelineView` clock, so the Session menu spins its working comets the
    /// way the tray does: a timer registered for the tracking run-loop mode
    /// advances one shared frame across every working row (submenu rows
    /// included — their items are live while the parent menu tracks). Started
    /// unconditionally: `menuWillOpen` can precede the `menuNeedsUpdate` fill,
    /// so the working rows may not exist yet when the menu opens.
    func menuWillOpen(_ menu: NSMenu) {
        guard menu.title == localized("Tab") else { return }
        sessionMenuCometTimer?.invalidate()
        let interval = 1.0 / 15.0
        let period = 1.1  // matches the sidebar's WorkingIndicator
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.sessionMenuWorkingItems.isEmpty else { return }
                self.sessionMenuCometPhase += interval / period
                if self.sessionMenuCometPhase >= 1 { self.sessionMenuCometPhase -= 1 }
                let frame = sessionCometImage(phase: self.sessionMenuCometPhase)
                for item in self.sessionMenuWorkingItems { item.image = frame }
            }
        }
        RunLoop.main.add(timer, forMode: .eventTracking)
        sessionMenuCometTimer = timer
    }

    func menuDidClose(_ menu: NSMenu) {
        guard menu.title == localized("Tab") else { return }
        sessionMenuCometTimer?.invalidate()
        sessionMenuCometTimer = nil
    }

    /// Fills a New SSH Connection submenu with one row per `~/.ssh/config` host —
    /// the same aliases Settings ▸ Devices lists — each connecting directly, plus a
    /// trailing "Add Host…" opening the same form as Settings' Add Host button
    /// and connecting to the machine it adds (see `addSSHHost`). With an empty
    /// config only "Add Host…" remains — the first-run path.
    private func fillNewSSHMenu(_ menu: NSMenu) {
        let hosts = SSHConfigFile.hosts()
        for host in hosts {
            let item = menu.addItem(
                withTitle: host.alias,
                action: #selector(newSSHHost(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = host.alias
        }
        if !hosts.isEmpty { menu.addItem(.separator()) }
        let add = menu.addItem(
            withTitle: localized("Add Host…"),
            action: #selector(addSSHHost(_:)),
            keyEquivalent: ""
        )
        add.target = self
    }

    /// One row per `~/.ssh/config` alias no device answers to yet. Connecting
    /// opens a terminal there, which installs `termiod` on the way
    /// (`ensureRemoteReady`) and teaches the app which machine the alias reaches —
    /// after which it is a device and moves out of this menu.
    private func fillConnectToMenu(_ menu: NSMenu) {
        let known = DeviceRoster.known(in: store)
        for alias in DeviceRoster.unusedAliases(known: known) {
            let item = menu.addItem(
                withTitle: alias,
                action: #selector(connectToDevice(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = alias
        }
    }
}

extension AppDelegate: NSMenuItemValidation {
    /// Auto-enablement for menu items targeting the delegate: the Session
    /// cycling verbs need sessions to cycle, the branch verbs a selected
    /// session inside a real git project, and Edit ▸ Paste the same
    /// enablement `paste:` would have had. Every other action stays enabled,
    /// matching the pre-validation behavior.
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(nextSession(_:)), #selector(previousSession(_:)):
            return !store.sidebarSessionGroups.isEmpty
        case #selector(newPullRequest(_:)):
            return currentBranchProject != nil
        case #selector(pasteFromEditMenu(_:)):
            return validateOrdinaryPaste(menuItem)
        default:
            return true
        }
    }

    /// Same enablement `paste:` would have had: a text field still dims when
    /// the pasteboard is empty, a terminal stays enabled, and nothing that
    /// doesn't implement `paste:` lights up just because this item is ours.
    private func validateOrdinaryPaste(_ menuItem: NSMenuItem) -> Bool {
        guard let target = NSApp.target(
            forAction: #selector(NSText.paste(_:)), to: nil, from: menuItem)
        else { return false }
        let probe = NSMenuItem(
            title: menuItem.title,
            action: #selector(NSText.paste(_:)),
            keyEquivalent: menuItem.keyEquivalent)
        if let validator = target as? NSMenuItemValidation {
            return validator.validateMenuItem(probe)
        }
        if let validator = target as? NSUserInterfaceValidations {
            return validator.validateUserInterfaceItem(probe)
        }
        return true
    }
}

/// A borderless window can't become key by default, but the palette's search
/// field needs key status to type into — hence the one-line subclass.
private final class KeyBorderlessPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}



@MainActor
private func buildMainMenu() -> NSMenu {
    let mainMenu = NSMenu()

    let appItem = NSMenuItem()
    mainMenu.addItem(appItem)
    let appMenu = NSMenu()
    appMenu.addItem(
        withTitle: localized("Check for Updates…"),
        action: #selector(AppDelegate.checkForUpdates(_:)),
        keyEquivalent: ""
    )
    appMenu.addItem(.separator())
    appMenu.addItem(
        withTitle: localized("Settings…"),
        action: #selector(AppDelegate.showSettings(_:)),
        keyEquivalent: ","
    )
    appMenu.addItem(.separator())
    // The standard Hide block every Mac app carries and termio didn't, which is
    // why ⌘H did nothing (#612) — the Window menu's ⌘M had the same history.
    // The surface's performKeyEquivalent passes unbound ⌘-chords through, so
    // these fire from the menu with no extra key plumbing.
    appMenu.addItem(
        withTitle: localized("Hide Termio"),
        action: #selector(NSApplication.hide(_:)),
        keyEquivalent: "h"
    )
    let hideOthersItem = appMenu.addItem(
        withTitle: localized("Hide Others"),
        action: #selector(NSApplication.hideOtherApplications(_:)),
        keyEquivalent: "h"
    )
    hideOthersItem.keyEquivalentModifierMask = [.command, .option]
    appMenu.addItem(
        withTitle: localized("Show All"),
        action: #selector(NSApplication.unhideAllApplications(_:)),
        keyEquivalent: ""
    )
    appMenu.addItem(.separator())
    appMenu.addItem(
        withTitle: localized("Quit Termio"),
        action: #selector(NSApplication.terminate(_:)),
        keyEquivalent: "q"
    )
    appItem.submenu = appMenu

    let fileItem = NSMenuItem()
    mainMenu.addItem(fileItem)
    let fileMenu = NSMenu(title: localized("File"))
    // Device-aware items are reshaped on open (see `refreshDeviceItems`) — that's
    // what collapses New Terminal to a plain verb on a one-machine install and
    // grows it into a device submenu once there is a second.
    fileMenu.delegate = NSApp.delegate as? AppDelegate
    fileMenu.addItem(
        withTitle: localized("New Window"),
        action: #selector(AppDelegate.newWindow(_:)),
        command: .newWindow
    )
    fileMenu.addItem(.separator())
    // Keeps a new-terminal action reachable when the navigator, and the `+` in its control row,
    // are collapsed. ⌘T is safe: TUI programs drive off Ctrl,
    // never Cmd, so it can't shadow a key a terminal app wants.
    fileMenu.addItem(
        withTitle: localized("New Terminal"),
        action: #selector(AppDelegate.newTerminalHere(_:)),
        command: .newTerminal
    ).tag = DeviceMenuTag.newTerminal
    // New SSH Connection ▸ one row per `~/.ssh/config` host, plus Add Host… for
    // machines not in it yet (filled on open by the AppDelegate — see `makeNewSSHItem`).
    fileMenu.addItem(makeNewSSHItem())
    // Connect to… ▸ the machines in `~/.ssh/config` termio hasn't worked on yet.
    // Finder's own split: reaching a machine is a verb in a menu, while what termio
    // knows *about* a machine belongs in Settings. Hidden while there is nothing
    // left to reach.
    fileMenu.addItem(makeConnectToItem())
    fileMenu.addItem(.separator())
    // ⌘O opens a project on the machine the current workspace is on, so it stays a
    // plain verb however many machines are known (see `presentOpenProjectPanel`).
    fileMenu.addItem(
        withTitle: localized("Open Project…"),
        action: #selector(AppDelegate.openProject(_:)),
        command: .openProject
    )
    fileMenu.addItem(.separator())
    // The New Pull Request browser hand-off, on GitHub Desktop's binding. It acts
    // on the selected session's project and dims without one (see
    // `validateMenuItem`), so it lives with the project verbs.
    fileMenu.addItem(
        withTitle: localized("New Pull Request"),
        action: #selector(AppDelegate.newPullRequest(_:)),
        command: .newPullRequest
    )
    fileMenu.addItem(.separator())
    // Chrome's pair, on Chrome's keys: ⌘W closes the focused session (and the
    // window once none is left), ⌘⇧W closes the whole window. Close Session stays
    // enabled with no session selected so ⌘W still reaches the fallthrough
    // instead of being swallowed by a dimmed menu item.
    fileMenu.addItem(
        withTitle: localized("Close Tab"),
        action: #selector(AppDelegate.closeSelectedSession(_:)),
        command: .closeSession
    )
    fileMenu.addItem(
        withTitle: localized("Close Window"),
        action: #selector(AppDelegate.closeMainWindow(_:)),
        command: .closeWindow
    )
    fileItem.submenu = fileMenu

    // Standard Edit menu so copy/paste/select-all responder actions work.
    let editItem = NSMenuItem()
    mainMenu.addItem(editItem)
    let editMenu = NSMenu(title: localized("Edit"))
    editMenu.addItem(withTitle: localized("Cut"), action: #selector(NSText.cut(_:)), keyEquivalent: "x")
    editMenu.addItem(withTitle: localized("Copy"), action: #selector(NSText.copy(_:)), keyEquivalent: "c")
    // Distinct from `paste:` so a file-URL intercept can run first, then
    // forward the ordinary selector without re-entering this item.
    editMenu.addItem(
        withTitle: localized("Paste"),
        action: #selector(AppDelegate.pasteFromEditMenu(_:)),
        keyEquivalent: "v")
    editMenu.addItem(withTitle: localized("Select All"), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
    editMenu.addItem(.separator())
    // Edit ▸ Find, where every Mac app keeps it, on the keys people already have in their
    // fingers: ⌘F opens the current file's in-editor find bar, ⌘G / ⇧⌘G step through the
    // matches, ⌘E makes the selection the query. All four broadcast via notification so they
    // work regardless of first-responder — the terminal receives no find behaviour.
    //
    // They stay hardwired here rather than joining `KeyCommandCatalog`, which is the table of
    // rebindable *app* verbs — window, session, pane — every one of which acts whatever is on
    // screen. These four only mean anything while an editor overlay is open, they are macOS
    // standard keys nobody rebinds, and ⌘F has always lived here; splitting the family so one
    // of them is rebindable and three are not would be worse than either.
    let findItem = NSMenuItem(title: localized("Find"), action: nil, keyEquivalent: "")
    let findMenu = NSMenu(title: localized("Find"))
    findMenu.addItem(withTitle: localized("Find…"),
                     action: #selector(AppDelegate.showEditorFindBar(_:)),
                     keyEquivalent: "f")
    findMenu.addItem(withTitle: localized("Find Next"),
                     action: #selector(AppDelegate.findNextMatch(_:)),
                     keyEquivalent: "g")
    let findPreviousItem = findMenu.addItem(
        withTitle: localized("Find Previous"),
        action: #selector(AppDelegate.findPreviousMatch(_:)),
        keyEquivalent: "g")
    findPreviousItem.keyEquivalentModifierMask = [.command, .shift]
    findMenu.addItem(withTitle: localized("Use Selection for Find"),
                     action: #selector(AppDelegate.useSelectionForFind(_:)),
                     keyEquivalent: "e")
    // Target left nil before the submenu is attached: AppKit installs its own `submenuAction:`
    // and only adopts the submenu as the target when there isn't one already (see
    // `SubmenuParentEnablementTests`).
    findItem.submenu = findMenu
    editMenu.addItem(findItem)
    editItem.submenu = editMenu

    let viewItem = NSMenuItem()
    mainMenu.addItem(viewItem)
    let viewMenu = NSMenu(title: localized("View"))
    // otty/Xcode's split: ⌘⇧O Open Quickly jumps to things (sessions), ⌘⇧P
    // Command Palette runs verbs (actions). ⌘⇧P is the VS Code convention; not
    // ⌘K: ghostty binds super+k to clear_screen and performs it inside the
    // surface, so the key never reaches the menu. Both shortcuts are
    // additionally unbound in the surface config (see `applyAppearance`) so
    // they can't be swallowed either.
    viewMenu.addItem(
        withTitle: localized("Open Quickly…"),
        action: #selector(AppDelegate.toggleOpenQuickly(_:)),
        command: .openQuickly
    )
    viewMenu.addItem(
        withTitle: localized("Command Palette…"),
        action: #selector(AppDelegate.toggleCommandPalette(_:)),
        command: .commandPalette
    )
    viewMenu.addItem(.separator())
    // iTerm2's split shortcuts: ⌘D right, ⌘⇧D down. The new pane opens a plain
    // terminal in the focused session's project (see `splitSelectedPane`).
    viewMenu.addItem(
        withTitle: localized("Split Right"),
        action: #selector(AppDelegate.splitPaneRight(_:)),
        command: .splitRight
    )
    viewMenu.addItem(
        withTitle: localized("Split Left"),
        action: #selector(AppDelegate.splitPaneLeft(_:)),
        command: .splitLeft
    )
    viewMenu.addItem(
        withTitle: localized("Split Down"),
        action: #selector(AppDelegate.splitPaneDown(_:)),
        command: .splitDown
    )
    viewMenu.addItem(
        withTitle: localized("Split Up"),
        action: #selector(AppDelegate.splitPaneUp(_:)),
        command: .splitUp
    )
    // ⌘⇧↩ maximises the focused pane (tmux/iTerm2 zoom), toggling back to the split.
    viewMenu.addItem(
        withTitle: localized("Zoom Split"),
        action: #selector(AppDelegate.toggleSplitZoom(_:)),
        command: .splitZoom
    )
    // Ungroup peels the focused *pane* out of the layout — the session survives
    // in the sidebar. Ending the session is ⌘W (File ▸ Close Session), and the
    // whole window is ⌘⇧W (File ▸ Close Window).
    viewMenu.addItem(
        withTitle: localized("Ungroup"),
        action: #selector(AppDelegate.ungroupPane(_:)),
        command: .ungroup
    )
    viewMenu.addItem(.separator())
    // ⌥⌘ arrows move focus between panes, scored on the split geometry.
    for (command, action) in [
        (KeyCommandID.focusPaneLeft, #selector(AppDelegate.focusPaneLeft(_:))),
        (.focusPaneRight, #selector(AppDelegate.focusPaneRight(_:))),
        (.focusPaneUp, #selector(AppDelegate.focusPaneUp(_:))),
        (.focusPaneDown, #selector(AppDelegate.focusPaneDown(_:))),
    ] {
        viewMenu.addItem(
            withTitle: KeyCommandCatalog.info(command).title,
            action: action,
            command: command
        )
    }
    viewMenu.addItem(.separator())
    // Mirrors Xcode's inspector shortcut (⌥⌘0) for the trailing file-tree panel.
    viewMenu.addItem(
        withTitle: localized("Show Project Files"),
        action: #selector(AppDelegate.toggleFilesInspector(_:)),
        command: .toggleProjectFiles
    )
    viewMenu.addItem(.separator())
    // Safari-style terminal font size: ⌘= bigger, ⌘- smaller, ⌘0 default. Drives
    // the persisted Appearance font size (ghostty's own binds are unbound in the
    // surface — see `applyAppearance`) so it survives relaunch and all panes match.
    viewMenu.addItem(
        withTitle: localized("Increase Font Size"),
        action: #selector(AppDelegate.increaseFontSize(_:)),
        command: .increaseFontSize
    )
    viewMenu.addItem(
        withTitle: localized("Decrease Font Size"),
        action: #selector(AppDelegate.decreaseFontSize(_:)),
        command: .decreaseFontSize
    )
    viewMenu.addItem(
        withTitle: localized("Reset Font Size"),
        action: #selector(AppDelegate.resetFontSize(_:)),
        command: .resetFontSize
    )
    viewMenu.addItem(.separator())
    // "Toggle Full Screen", not "Enter/Exit Full Screen": AppKit manages an item
    // carrying either reserved title (or `NSWindow.toggleFullScreen(_:)`) and
    // rewrites its key equivalent to the system shortcut. See
    // `toggleFullScreenCommand`.
    let fullScreenItem = viewMenu.addItem(
        withTitle: localized("Toggle Full Screen"),
        action: #selector(AppDelegate.toggleFullScreenCommand(_:)),
        keyEquivalent: "f"
    )
    fullScreenItem.keyEquivalentModifierMask = [.control, .command]
    viewItem.submenu = viewMenu

    // Session menu — Chrome's Tab menu for termio's own navigation unit: the
    // cycling verbs up top, then a live jump list of every open session grouped
    // by project. Filled on open by the AppDelegate (see `fillSessionMenu`);
    // an empty delegate-filled menu still resolves ⌘⇧]/⌘⇧[, because AppKit
    // runs `menuNeedsUpdate` during its key-equivalent sweep too.
    let sessionItem = NSMenuItem()
    mainMenu.addItem(sessionItem)
    let sessionMenu = NSMenu(title: localized("Tab"))
    sessionMenu.delegate = NSApp.delegate as? AppDelegate
    sessionItem.submenu = sessionMenu

    // Window menu — the standard one every Mac app has and termio didn't, which is
    // why ⌘M did nothing. These actions travel the responder chain to whichever
    // window is key (Settings included), so they need no delegate plumbing.
    // Handing the menu to `NSApp.windowsMenu` lets AppKit keep its window list in it.
    let windowItem = NSMenuItem()
    mainMenu.addItem(windowItem)
    let windowMenu = NSMenu(title: localized("Window"))
    windowMenu.addItem(
        withTitle: localized("Minimize"),
        action: #selector(NSWindow.performMiniaturize(_:)),
        keyEquivalent: "m"
    )
    windowMenu.addItem(
        withTitle: localized("Zoom"),
        action: #selector(NSWindow.performZoom(_:)),
        keyEquivalent: ""
    )
    windowMenu.addItem(.separator())
    windowMenu.addItem(
        withTitle: localized("Bring All to Front"),
        action: #selector(NSApplication.arrangeInFront(_:)),
        keyEquivalent: ""
    )
    windowItem.submenu = windowMenu
    NSApp.windowsMenu = windowMenu

    return mainMenu
}

