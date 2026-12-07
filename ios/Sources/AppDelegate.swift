import TermioShared
import UIKit

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    var window: UIWindow?
    private var settingsObserver: (any NSObjectProtocol)?

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        let window = UIWindow(frame: UIScreen.main.bounds)
        // iMessage-style shell: the session list is the root page; a tapped
        // session pushes its terminal.
        let root = RootContainerViewController()
        window.rootViewController = root
        window.makeKeyAndVisible()
        self.window = window

        // The Appearance setting is app-wide, same as the Mac pinning
        // NSAppearance on NSApp: the window override cascades to every
        // screen — shell, sidebar, sheets, and the terminal's theme slot.
        window.overrideUserInterfaceStyle = MobileSettings.shared.appearanceMode.uiStyle
        settingsObserver = NotificationCenter.default.addObserver(
            forName: MobileSettings.didChange, object: nil, queue: .main
        ) { [weak window] _ in
            MainActor.assumeIsolated {
                window?.overrideUserInterfaceStyle = MobileSettings.shared.appearanceMode.uiStyle
            }
        }

        // Screenshot-driven verification: `-demo sessions|terminal|drawer`
        // walks the sidebar → session → terminal states so simctl runs can
        // capture states that gestures can't reach from the CLI.
        let args = ProcessInfo.processInfo.arguments

        // `-pair-device termio://device?…` pairs with a box the way a scanned
        // QR does, through the same funnel and the same verify-before-save. It
        // exists because a simulator has no camera and cannot be tapped, and it
        // authors nothing the invite does not already carry.
        if let invite = Self.argument("-pair-device", in: args) {
            DeviceLink.pair(rawAddress: invite) { result in
                if case .failure(let failure) = result {
                    Log.device.error("pairing refused: \(failure.message, privacy: .public)")
                }
            }
        }

        // Automated test drive: `-device-invite termio://device?…` with
        // `-device-session <session id>` attaches straight to that session's
        // PTY, skipping the lists. Kept distinct from `-open-session <title>`
        // below so roster-driven launches can still open a session by title.
        if let endpoint = RosterStore.launchEndpoint(in: args),
           let sessionID = Self.argument("-device-session", in: args) {
            let session = MockSession(
                title: endpoint.url.host ?? "",
                project: Self.argument("-session-project", in: args) ?? "",
                agent: Self.argument("-session-agent", in: args)
                    .map(RosterAgent.fallback(wire:)) ?? .terminal,
                status: .idle,
                subtitle: "", time: "", rosterID: sessionID,
                projectRosterID: Self.argument("-session-projectid", in: args),
                branch: Self.argument("-session-branch", in: args)
            )
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                let terminal = TerminalViewController(endpoint: endpoint, session: session)
                root.open(terminal, sessionKey: session.key, animated: false)
                // `-open-inspector` slides the file drawer out once attached,
                // so simctl runs can screenshot the live tree.
                if args.contains("-open-inspector") {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                        terminal.setDrawer(open: true, animated: false)
                    }
                }
            }
            return true
        }

        // `-open-project <name>`: push a live project's page once the roster
        // delivers it — the live-data counterpart of `-demo project`, so
        // simctl runs can screenshot the second home level against a real
        // device.
        if let name = Self.argument("-open-project", in: args) {
            var ticks = 0
            Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { timer in
                MainActor.assumeIsolated {
                    ticks += 1
                    if root.openProjectPage(named: name) || ticks > 20 { timer.invalidate() }
                }
            }
        }

        // `-open-session <title>`: the session twin of `-open-project`, opening
        // a live session's terminal once the roster carries it. A simulator has
        // no way to be tapped, and a terminal is the one screen that cannot be
        // reached any other way.
        if let title = Self.argument("-open-session", in: args) {
            var ticks = 0
            Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { timer in
                MainActor.assumeIsolated {
                    ticks += 1
                    if root.openSessionScreen(titled: title) || ticks > 30 { timer.invalidate() }
                }
            }
        }

        if let flagIndex = args.firstIndex(of: "-demo"), args.indices.contains(flagIndex + 1) {
            let mode = args[flagIndex + 1]
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                // "list"/"sessions" is the launch state: the Projects root.
                guard mode != "list", mode != "sessions" else { return }
                // "project" pushes the first project's page (the second home
                // level) for screenshot runs.
                if mode == "project" {
                    root.openFirstProjectPage()
                    return
                }
                // "settings" opens the settings sheet, the same way the
                // unpaired zero state's "Connect a Mac" does — the page whose
                // every color is theme-derived, and the one a simctl run has no
                // other way to reach.
                if mode == "settings" {
                    root.present(
                        UINavigationController(rootViewController: SettingsViewController()),
                        animated: false
                    )
                    return
                }
                let session = MockProject.samples[0].sessions[0]
                let terminal = TerminalViewController(session: session)
                root.open(terminal, sessionKey: session.key, animated: false)
                if mode == "drawer" {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                        terminal.setDrawer(open: true, animated: false)
                    }
                }
                // The read-only file viewer with a bundled sample, so simctl
                // runs can verify highlight + chrome without a Mac link.
                if mode == "file" {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                        let sample = Self.sampleFile()
                        root.present(FileViewerController(file: sample), animated: false)
                    }
                }
            }
        }
        return true
    }

    private static func argument(_ flag: String, in args: [String]) -> String? {
        guard let index = args.firstIndex(of: flag), args.indices.contains(index + 1) else {
            return nil
        }
        return args[index + 1]
    }

    /// A `DeviceFile` for `-demo file`: real Swift source (this file's header),
    /// enough lines to exercise highlighting, scrolling, and the footer.
    private static func sampleFile() -> DeviceFile {
        let code = """
        import UIKit

        /// ChatGPT-style shell: the terminal owns the whole screen and the
        /// session list lives in a left slide-over drawer.
        final class RootContainerViewController: UIViewController {
            let sidebar = SidebarViewController()
            private var content: TerminalViewController?
            private var sidebarOpen = false
            private var sidebarWidth: CGFloat { min(view.bounds.width * 0.85, 360) }

            func setSidebar(open: Bool, animated: Bool) {
                sidebarOpen = open
                let animations = { self.layoutSidebar() }
                if animated {
                    UIView.animate(withDuration: 0.35, delay: 0,
                                   usingSpringWithDamping: 0.9, initialSpringVelocity: 0,
                                   animations: animations)
                } else {
                    animations()
                }
            }
        }
        """
        return DeviceFile(
            path: "ios/Sources/RootContainerViewController.swift",
            data: Data(code.utf8),
            size: code.utf8.count,
            isBinary: false,
            isTruncated: false
        )
    }
}
