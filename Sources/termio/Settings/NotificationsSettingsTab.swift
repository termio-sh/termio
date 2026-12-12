import AppKit
import SwiftUI
import UserNotifications

/// Dedicated Notifications page: global delivery controls and per-state agent
/// channels (tab badge, macOS notification, Dock badge, sound).
struct NotificationsSettingsTab: View {
    @ObservedObject var settings: AppSettings

    var body: some View {
        Form {
            Section {
                Toggle(localized("Task completion"), isOn: $settings.notifyOnTaskCompletion)
                    .toggleStyle(.settingsSwitch)
                Toggle(localized("Play sound"), isOn: $settings.notificationSoundEnabled)
                    .toggleStyle(.settingsSwitch)
                if settings.notifyOnTaskCompletion {
                    NotificationPermissionRow()
                }
            } header: {
                SectionHeaderLabel(title: localized("Delivery"))
            } footer: {
                Text(settings.notifyOnTaskCompletion && !settings.agentHooksEnabled
                    ? localized("Needs Live agent status under Agents: without it, nothing tells Termio when an agent finishes.")
                    : localized("Posts macOS banners and alert sounds for enabled states while Termio is in the background."))
                    .font(.settingsDetail)
                    .foregroundStyle(.secondary)
            }

            Section {
                ForEach(AgentNotificationState.allCases) { state in
                    NavigationLink(value: NotificationStateRoute(state: state)) {
                        HStack(spacing: 10) {
                            IconBadge(.symbol(state.symbolName))
                            Text(state.displayName)
                            Spacer(minLength: 8)
                            Text(settings.notificationSummary(for: state))
                                .font(.settingsDetail)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                }
            } header: {
                SectionHeaderLabel(title: localized("Agent States"))
            } footer: {
                Text(localized("Choose which indicators each agent state uses."))
                    .font(.settingsDetail)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .navigationDestination(for: NotificationStateRoute.self) { route in
            NotificationStatePane(settings: settings, state: route.state)
                .navigationBarBackButtonHidden()
                .settingsPageTitle(route.state.displayName)
        }
    }
}

/// What a per-state notification row pushes onto the Notifications navigation stack.
private struct NotificationStateRoute: Hashable {
    let state: AgentNotificationState
}

/// Per-state notification channels (tab badge, macOS notification, Dock badge,
/// sound) for one agent state.
private struct NotificationStatePane: View {
    @ObservedObject var settings: AppSettings
    let state: AgentNotificationState

    var body: some View {
        Form {
            Section {
                Toggle(localized("Tab badge"), isOn: binding(\.tabBadge))
                    .toggleStyle(.settingsSwitch)
                Toggle(localized("macOS notification"), isOn: binding(\.macOSNotification))
                    .toggleStyle(.settingsSwitch)
                    .disabled(!settings.notifyOnTaskCompletion)
                Toggle(localized("Dock badge"), isOn: binding(\.dockBadge))
                    .toggleStyle(.settingsSwitch)
                Toggle(localized("Sound"), isOn: binding(\.sound))
                    .toggleStyle(.settingsSwitch)
                    .disabled(!settings.notificationSoundEnabled)
            } header: {
                SectionHeaderLabel(title: state.displayName)
            } footer: {
                Text(footerText)
                    .font(.settingsDetail)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .navigationTitle(state.displayName)
    }

    private func binding(_ keyPath: WritableKeyPath<AgentNotificationChannels, Bool>) -> Binding<Bool> {
        Binding(
            get: { settings.channels(for: state)[keyPath: keyPath] },
            set: { newValue in
                var updated = settings.channels(for: state)
                updated[keyPath: keyPath] = newValue
                settings.setChannels(updated, for: state)
            }
        )
    }

    private var footerText: String {
        switch (!settings.notifyOnTaskCompletion, !settings.notificationSoundEnabled) {
        case (true, true):
            return localized("\(state.description) Turn on Task completion or Play sound under Delivery to use banners or sound.")
        case (true, false):
            return localized("\(state.description) Turn on Task completion under Delivery to post macOS banners.")
        case (false, true):
            return localized("\(state.description) Turn on Play sound under Delivery to hear sounds.")
        case (false, false):
            return state.description
        }
    }
}

/// Surfaces the macOS-side notification authorization under Delivery. An app
/// cannot grant itself notification permission — only the system prompt or
/// System Settings can — so this row offers whichever of the two applies:
/// "Request Permission" while macOS has never been asked, a System Settings
/// deep link once the user has denied. Silent when already authorized (or when
/// running unbundled, where the framework is untouchable).
private struct NotificationPermissionRow: View {
    @State private var status: UNAuthorizationStatus?

    var body: some View {
        Group {
            switch status {
            case .notDetermined:
                HStack(spacing: 10) {
                    Text(localized("macOS hasn’t been asked to allow Termio’s notifications yet."))
                        .font(.settingsDetail)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button(localized("Request Permission")) {
                        Task {
                            _ = await TaskNotificationCenter.requestPermission()
                            status = await TaskNotificationCenter.authorizationStatus()
                        }
                    }
                }
            case .denied:
                HStack(spacing: 10) {
                    Text(localized("Notifications for Termio are turned off in System Settings."))
                        .font(.settingsDetail)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button(localized("Open System Settings")) {
                        let id = Bundle.main.bundleIdentifier ?? ""
                        if let url = URL(string:
                            "x-apple.systempreferences:com.apple.preference.notifications?id=\(id)") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                }
            default:
                EmptyView()
            }
        }
        .task { status = await TaskNotificationCenter.authorizationStatus() }
        .onReceive(NotificationCenter.default.publisher(
            for: NSApplication.didBecomeActiveNotification)
        ) { _ in
            Task { status = await TaskNotificationCenter.authorizationStatus() }
        }
    }
}
