import AppKit
import SwiftUI
import UserNotifications

/// The first-run walkthrough, drawn as a tool tab beside a live terminal rather than
/// as a window or sheet in front of one: the user can type in the shell next to it
/// from the first second, and setup never blocks work. Rex ships the same shape.
///
/// Every step drives an existing entry point — `DevicePaneModel` for this Mac's
/// CLI, hooks and skill, the Add Host form and `addRemoteTerminal` for machines,
/// Pair iPhone for the phone — so the walkthrough adds no setup machinery of its
/// own, only an order through it.
///
/// Only the step persists, and only on this Mac: the walkthrough is about this Mac's
/// setup, so termiod has no reason to hold it.
struct SetupTabView: View {
    @EnvironmentObject var store: TermioStore
    @EnvironmentObject var settings: AppSettings
    let session: Session
    /// Whether the card is on screen. A hidden group's cards keep their frames, and
    /// a hidden card must not answer clicks meant for the card drawn over it.
    let isVisible: Bool
    var fade: Double = 1

    @AppStorage(SetupStep.storageKey) private var stepRaw = SetupStep.welcome.rawValue

    private var step: SetupStep { SetupStep(rawValue: stepRaw) ?? .welcome }
    /// Return and Escape belong to the terminal beside this tab whenever that terminal
    /// has focus, so the walkthrough's keys exist only while its own tab is selected.
    private var ownsKeys: Bool { isVisible && store.selectedSessionID == session.id }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    header
                    content
                }
                .frame(maxWidth: 460, alignment: .leading)
                .padding(.horizontal, 28)
                .padding(.top, 44)
                .padding(.bottom, 24)
                .frame(maxWidth: .infinity)
            }
            Divider()
            footer
        }
        .opacity(fade)
        .background(Color(nsColor: settings.terminalBackgroundColor))
        .background(ToolTabAnchor(sessionID: session.id,
                                  isSelected: store.selectedSessionID == session.id,
                                  isVisible: isVisible))
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 12) {
            SetupStepIcon(icon: step.icon)
            Text(step.title)
                .font(.system(size: 22, weight: .semibold))
                .fixedSize(horizontal: false, vertical: true)
            Text(step.subtitle)
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private var content: some View {
        switch step {
        case .welcome: SetupWelcomeContent()
        case .agents: SetupAgentsContent(settings: settings)
        case .machines: SetupMachinesContent()
        case .phone: SetupPhoneContent()
        case .keys: SetupKeysContent()
        }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            if let previous = step.previous {
                Button { stepRaw = previous.rawValue } label: {
                    HugeIconView(icon: .chevronLeft, size: 14, color: .primary)
                        .frame(width: 18, height: 18)
                }
                .help(localized("Back"))
                .accessibilityLabel(localized("Back"))
                .modifier(SetupKey(.cancelAction, enabled: ownsKeys))
            }
            Text(localized("Step \(step.number) of \(SetupStep.allCases.count)"))
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            Spacer(minLength: 12)
            if step.next != nil {
                Button(localized("Skip Setup")) { store.closeSession(session.id) }
                    .buttonStyle(.link)
                    .foregroundStyle(.secondary)
            }
            Button(step.primaryTitle) {
                if let next = step.next {
                    stepRaw = next.rawValue
                } else {
                    store.closeSession(session.id)
                }
            }
            .buttonStyle(SetupPrimaryButtonStyle())
            .modifier(SetupKey(.defaultAction, enabled: ownsKeys))
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }
}

/// The walkthrough's steps, in order. Raw values are stored, so they are API.
enum SetupStep: String, CaseIterable {
    case welcome, agents, machines, phone, keys

    static let storageKey = "setup.step"

    var number: Int { (Self.allCases.firstIndex(of: self) ?? 0) + 1 }
    var next: SetupStep? { Self.allCases.dropFirst(number).first }
    var previous: SetupStep? { number > 1 ? Self.allCases[number - 2] : nil }

    var icon: HugeIcon {
        switch self {
        case .welcome: .home
        case .agents: .bot
        case .machines: .serverStack
        case .phone: .smartPhone
        case .keys: .keyboard
        }
    }

    var title: String {
        switch self {
        case .welcome: localized("Get started with Termio")
        case .agents: localized("Let your agents report to Termio")
        case .machines: localized("Add a machine")
        case .phone: localized("Supervise from your iPhone")
        case .keys: localized("Keys worth knowing")
        }
    }

    var subtitle: String {
        switch self {
        case .welcome:
            localized("Your tabs run on your own machines. Close the window or shut the laptop, and agents keep working. This takes a minute.")
        case .agents:
            localized("Termio installs a hook in each agent, so every tab shows whether it is working, waiting for you, or done.")
        case .machines:
            localized("Run agents on a server or devbox from your SSH config. Termio installs itself there the first time you connect.")
        case .phone:
            localized("See which agents need you, and answer them, from your phone.")
        case .keys:
            localized("From your current key bindings. Change them in Settings ▸ Keyboard.")
        }
    }

    var primaryTitle: String {
        switch self {
        case .welcome: localized("Get Started")
        case .keys: localized("Done")
        default: localized("Continue")
        }
    }
}

/// The step's mark: one ink glyph on a quiet tile. Termio marks things with ink, not hue.
private struct SetupStepIcon: View {
    let icon: HugeIcon

    var body: some View {
        HugeIconView(icon: icon, size: 22, color: .primary)
            .frame(width: 44, height: 44)
            .background(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(Color.primary.opacity(0.06)))
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.12)))
    }
}

/// The footer's main action in ink, not the accent colour a Return-key button
/// would otherwise take: Termio marks things with ink, never hue.
private struct SetupPrimaryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(Color(nsColor: .textBackgroundColor))
            .padding(.horizontal, 14)
            .frame(height: 30)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.primary.opacity(configuration.isPressed ? 0.7 : 1)))
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}

/// Attaches a Return or Escape key to a footer button only while the setup tab is
/// selected.
private struct SetupKey: ViewModifier {
    let shortcut: KeyboardShortcut
    let enabled: Bool

    init(_ shortcut: KeyboardShortcut, enabled: Bool) {
        self.shortcut = shortcut
        self.enabled = enabled
    }

    func body(content: Content) -> some View {
        if enabled { content.keyboardShortcut(shortcut) } else { content }
    }
}

/// A bordered row: a leading mark, a title with a detail line, and a trailing control.
private struct SetupRow<Leading: View, Trailing: View>: View {
    let title: String
    let detail: String
    @ViewBuilder let leading: Leading
    @ViewBuilder let trailing: Trailing

    var body: some View {
        HStack(spacing: 12) {
            leading.frame(width: 20)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 13, weight: .medium))
                Text(detail)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            trailing
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.12)))
    }
}

/// Done or not, drawn in ink: a filled disc for done, a ring for not yet.
private struct SetupCheck: View {
    let isDone: Bool

    var body: some View {
        Group {
            if isDone {
                HugeIconView(icon: .checkCircle, size: 16, color: .primary)
            } else {
                Circle().strokeBorder(Color.primary.opacity(0.35), lineWidth: 1.5)
                    .frame(width: 14, height: 14)
            }
        }
        .frame(width: 16, height: 16)
    }
}

// MARK: - Steps

private struct SetupWelcomeContent: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach([SetupStep.agents, .machines, .phone], id: \.self) { step in
                HStack(spacing: 10) {
                    HugeIconView(icon: step.icon, size: 14, color: .secondary)
                        .frame(width: 18)
                    Text(step.title).font(.system(size: 13))
                }
            }
        }
    }
}

/// This Mac's integration, through the same model Settings ▸ Server uses: one Set Up
/// button runs the whole chain (CLI on `PATH`, then hooks and skill), and the rows
/// show which listed agents are here.
private struct SetupAgentsContent: View {
    @ObservedObject var settings: AppSettings
    @StateObject private var model: DevicePaneModel
    @State private var notificationStatus: UNAuthorizationStatus?

    init(settings: AppSettings) {
        self.settings = settings
        _model = StateObject(wrappedValue: DevicePaneModel(device: .thisMac, settings: settings))
    }

    /// Whether this Mac carries what the step promises: both switches on, and a
    /// setup that ran with them on. A ready machine with the switches off has
    /// nothing installed.
    private var isReporting: Bool {
        model.readiness == .ready && settings.agentHooksEnabled && settings.sessionControlEnabled
    }

    /// The step's one action: the two Settings ▸ Agents switches it is about, then
    /// the same chain Settings ▸ Server runs, which installs what they ask for.
    private func setUp() {
        settings.agentHooksEnabled = true
        settings.sessionControlEnabled = true
        Task { await model.setUp() }
    }

    /// Only the agents on this Mac: a row for an agent that is not here asks the
    /// user to do nothing, and with a long catalog it buries the ones that are.
    private var presentAgents: [AgentPreset] {
        model.listedAgents.filter { model.readiness(for: $0) == .available }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(spacing: 0) {
                ForEach(presentAgents, id: \.self) { agent in
                    HStack(spacing: 12) {
                        AgentIconView(agent: agent, size: 16).frame(width: 20)
                        Text(agent.displayName).font(.system(size: 13, weight: .medium))
                        Spacer(minLength: 8)
                        Text(isReporting ? localized("Reports its status") : localized("Not reporting yet"))
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                        SetupCheck(isDone: isReporting)
                    }
                    .padding(.horizontal, 12)
                    .frame(height: 38)
                    Divider().padding(.leading, 44)
                }
                status
                    .padding(.horizontal, 12)
                    .frame(minHeight: 44)
            }
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.12)))
            SetupRow(title: localized("Notifications"),
                     detail: localized("A banner when an agent finishes or needs you.")) {
                HugeIconView(icon: .inbox, size: 16, color: .primary)
            } trailing: {
                if notificationStatus == .denied {
                    // macOS asks only once; after a refusal only System Settings can change it.
                    Button(localized("Open System Settings")) {
                        settings.notifyOnTaskCompletion = true
                        let id = Bundle.main.bundleIdentifier ?? ""
                        if let url = URL(string:
                            "x-apple.systempreferences:com.apple.preference.notifications?id=\(id)") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                } else if (notificationStatus == .authorized || notificationStatus == .provisional)
                            && settings.notifyOnTaskCompletion {
                    SetupCheck(isDone: true)
                } else {
                    Button(localized("Allow")) {
                        settings.notifyOnTaskCompletion = true
                        Task {
                            _ = await TaskNotificationCenter.requestPermission()
                            notificationStatus = await TaskNotificationCenter.authorizationStatus()
                        }
                    }
                }
            }
        }
        .task {
            notificationStatus = await TaskNotificationCenter.authorizationStatus()
            await model.check()
        }
        // A grant changed in System Settings shows the moment Termio is back in front.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { notificationStatus = await TaskNotificationCenter.authorizationStatus() }
        }
    }

    @ViewBuilder
    private var status: some View {
        HStack(spacing: 10) {
            switch model.readiness {
            case .ready where isReporting:
                Text(localized("This Mac is set up."))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
            case .ready:
                Text(localized("Installs the termio command, then a hook and skill in each agent."))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                Button(localized("Set Up This Mac")) { setUp() }
            case .checking:
                ProgressView().controlSize(.small)
                Text(model.step?.label ?? localized("Checking…"))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
            case .blocked(let reason), .staged(let reason):
                Text(reason)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                Button(localized("Set Up This Mac")) { setUp() }
            case .unasked:
                Text(presentAgents.isEmpty
                     ? localized("No agents found on this Mac yet.")
                     : localized("Installs the termio command, then a hook and skill in each agent."))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                Button(localized("Set Up This Mac")) { setUp() }
            }
        }
        .font(.system(size: 12))
    }
}

/// Hosts from `~/.ssh/config`, which stays the one authority on machines: Termio
/// reads it and adds to it only through the Add Host form.
private struct SetupMachinesContent: View {
    @EnvironmentObject var store: TermioStore
    @State private var hosts: [SSHConfigHost] = []
    @State private var isAddingHost = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if hosts.isEmpty {
                Text(localized("No hosts in ~/.ssh/config yet."))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            ForEach(hosts) { host in
                SetupRow(title: host.alias, detail: host.destinationLabel) {
                    HugeIconView(icon: .serverStack, size: 16, color: .primary)
                } trailing: {
                    if isKnown(host) {
                        SetupCheck(isDone: true)
                    } else {
                        Button(localized("Connect")) { store.addRemoteTerminal(host: host.alias) }
                    }
                }
            }
            Button(localized("Add Host…")) { isAddingHost = true }
                .padding(.top, 4)
        }
        .task { hosts = SSHConfigFile.hosts() }
        // Not the app's Add Host…, which opens a plain `ssh` shell: a machine added
        // here connects the way Connect does, with Termio installed on it.
        .sheet(isPresented: $isAddingHost) {
            AddSSHHostSheet(existingAliases: Set(hosts.map(\.alias)), completion: { alias in
                isAddingHost = false
                hosts = SSHConfigFile.hosts()
                if let alias { store.addRemoteTerminal(host: alias) }
            })
        }
    }

    private func isKnown(_ host: SSHConfigHost) -> Bool {
        DeviceRoster.known(in: store).contains { $0.alias == host.alias }
    }
}

private struct SetupPhoneContent: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(localized("Install Termio from the App Store, then scan the code this Mac shows. The phone reaches this Mac on the same network, or anywhere over Tailscale."))
                .font(.system(size: 13))
                .fixedSize(horizontal: false, vertical: true)
            Button(localized("Show QR Code…")) {
                NSApp.sendAction(#selector(AppDelegate.pairPhone(_:)), to: nil, from: nil)
            }
        }
    }
}

private struct SetupKeysContent: View {
    @ObservedObject private var keys = KeybindingStore.shared

    private static let commands: [(KeyCommandID, String)] = [
        (.newTerminal, localized("New Terminal")),
        (.openProject, localized("Open Project…")),
        (.splitRight, localized("Split Right")),
        (.commandPalette, localized("Command Palette…")),
        (.openQuickly, localized("Open Quickly…")),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Self.commands, id: \.0) { command, title in
                if let shortcut = keys.display(for: command) {
                    HStack {
                        Text(title).font(.system(size: 13))
                        Spacer(minLength: 12)
                        Text(shortcut)
                            .font(.system(size: 12, weight: .medium))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(
                                RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    .strokeBorder(Color.primary.opacity(0.2)))
                    }
                }
            }
            Text(localized("Open this walkthrough again from the command palette: Set Up Termio."))
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .padding(.top, 6)
        }
    }
}
