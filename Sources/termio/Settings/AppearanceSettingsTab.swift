import AppKit
import SwiftUI

struct AppearanceSettingsTab: View {
    @ObservedObject var settings: AppSettings

    /// Names of the user's own theme files, loaded from termio's `Themes` folder.
    /// Held in state so dropping in (or editing) a file refreshes the theme rows
    /// without a relaunch.
    @State private var userThemeNames: [String] = ThemeLibrary.userThemeNames
    @State private var themesFolderError: String?
    @Environment(\.colorScheme) private var colorScheme

    /// Which theme is painting the window now. System follows the Settings
    /// window's own scheme, which follows the Mac's.
    private var showsDark: Bool {
        switch settings.appearanceMode {
        case .light: false
        case .dark: true
        case .system: colorScheme == .dark
        }
    }

    var body: some View {
        Form {
            // One card for how the terminal is painted: the mode as a word, then
            // each slot's themes as pictures, because a theme has to be seen to
            // be judged. Every row starts on the card's one leading edge.
            Section {
                LabeledContent(localized("Appearance")) {
                    Picker(localized("Appearance"), selection: $settings.appearanceMode) {
                        ForEach(AppearanceMode.allCases) { Text($0.displayName).tag($0) }
                    }
                    .segmentedChoice()
                }
                ThemeStrip(
                    title: localized("Light"), prefersDark: false, selection: $settings.lightThemeName,
                    userThemeNames: userThemeNames, onDuplicate: duplicate, isActive: !showsDark)
                ThemeStrip(
                    title: localized("Dark"), prefersDark: true, selection: $settings.darkThemeName,
                    userThemeNames: userThemeNames, onDuplicate: duplicate, isActive: showsDark)
                LabeledContent {
                    Button(localized("Open Themes Folder…"), action: openThemesFolder)
                } label: {
                    SettingsLabel(
                        title: localized("Custom themes"),
                        subtext: localized("Drop a Ghostty theme file into the Themes folder to add your own."))
                }
            } header: {
                SectionHeaderLabel(title: localized("Theme"))
            }
            Section {
                LabeledContent(localized("Tabs")) {
                    Picker(localized("Tabs"), selection: $settings.tabLayout) {
                        ForEach(TabLayout.allCases) { Text($0.displayName).tag($0) }
                    }
                    .segmentedChoice()
                }
                FontFamilyField(
                    title: localized("Sidebar font"),
                    prompt: localized("System"),
                    kind: .all,
                    previewSize: settings.interfaceFontSize,
                    monospacedDefault: false,
                    showsSample: false,
                    family: $settings.interfaceFontFamily
                )
                SettingsStepper(
                    title: localized("Sidebar text size"), value: $settings.interfaceFontSize, range: 9...20, step: 1,
                    display: localized("\(Int(settings.interfaceFontSize)) pt"))
                SettingsStepper(
                    title: localized("Sidebar row spacing"), value: $settings.interfaceRowPadding, range: 0...12, step: 1,
                    display: localized("\(Int(settings.interfaceRowPadding)) pt"))
            } header: {
                SectionHeaderLabel(title: localized("Layout"))
            }
            Section {
                Toggle(isOn: $settings.highlightActivePane) {
                    SettingsLabel(
                        title: localized("Highlight active pane"),
                        subtext: localized("Draws a stronger border around the focused pane in a split.")
                    )
                }
                .toggleStyle(.switch)
                LabeledContent {
                    HStack(spacing: 8) {
                        Slider(value: $settings.inactivePaneOpacity, in: 0.3...1.0, step: 0.05)
                            .frame(width: 160)
                        Text(settings.inactivePaneOpacity.formatted(.percent.precision(.fractionLength(0))))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .frame(width: 40, alignment: .trailing)
                    }
                } label: {
                    SettingsLabel(
                        title: localized("Inactive pane opacity"),
                        subtext: localized("How opaque panes without focus draw. Set to 100% to turn dimming off.")
                    )
                }
                Toggle(isOn: $settings.autobalanceSplits) {
                    SettingsLabel(
                        title: localized("Autobalance splits"),
                        subtext: localized("Evens out panes when one opens or closes. Dragged dividers stay put.")
                    )
                }
                .toggleStyle(.switch)
                Toggle(isOn: $settings.focusFollowsMouse) {
                    SettingsLabel(
                        title: localized("Focus follows mouse"),
                        subtext: localized("Focuses a pane when you move the pointer over it, without clicking.")
                    )
                }
                .toggleStyle(.switch)
            } header: {
                SectionHeaderLabel(title: localized("Panes"))
            }
            Section {
                Toggle(isOn: $settings.dimIgnoredFiles) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(localized("Dim ignored files"))
                        Text(localized("Shows files and folders ignored by Git in a muted color."))
                            .font(.settingsDetail)
                            .foregroundStyle(.secondary)
                    }
                }
            } header: {
                SectionHeaderLabel(title: localized("File Tree"))
            }
            Section {
                SettingsStepper(
                    title: localized("Line height"), value: $settings.codeLineHeight, range: 1.0...2.0, step: 0.1,
                    display: String(format: "%.1f×", settings.codeLineHeight))
            } header: {
                SectionHeaderLabel(title: localized("Editor"))
            } footer: {
                Text(localized("Applies to the file editor and diffs. The terminal’s line height is under Terminal."))
                    .font(.settingsDetail)
                    .foregroundStyle(.secondary)
            }
            Section {
                LabeledContent {
                    Picker(localized("Animation style"), selection: $settings.animationStyle) {
                        ForEach(AnimationStyle.allCases) { Text($0.displayName).tag($0) }
                    }
                    .segmentedChoice()
                } label: {
                    SettingsLabel(
                        title: localized("Animation style"),
                        subtext: localized("Sets how panes and the sidebar move — quickly without bounce, with a light spring, or at once.")
                    )
                }
            } header: {
                SectionHeaderLabel(title: localized("Animation"))
            } footer: {
                if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                    Text(localized("Animations are turned off by Reduce Motion in System Settings."))
                        .font(.settingsDetail)
                        .foregroundStyle(.secondary)
                }
            }
            Section {
                NavigationLink(value: AdvancedAppearanceRoute()) {
                    SettingsLabel(
                        title: localized("Advanced Customization"),
                        subtext: localized("Window transparency and blur."))
                }
            }
        }
        .formStyle(.grouped)
        .navigationDestination(for: AdvancedAppearanceRoute.self) { _ in
            AdvancedAppearancePane(settings: settings).navigationBarBackButtonHidden()
        }
        .onAppear(perform: reloadUserThemes)
        // A file dropped into the Themes folder shows up when the user comes back
        // from the Finder, so there is no Reload to press.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            reloadUserThemes()
        }
        .alert(
            localized("Couldn’t change the Themes folder"),
            isPresented: Binding(get: { themesFolderError != nil }, set: { if !$0 { themesFolderError = nil } }),
            presenting: themesFolderError
        ) { _ in
            Button(localized("OK"), role: .cancel) { themesFolderError = nil }
        } message: { message in
            Text(message)
        }
    }

    /// Copies a theme into the Themes folder and selects it in the Finder, so the
    /// file the user asked for is in front of them rather than somewhere they now
    /// have to go looking.
    private func duplicate(_ name: String) {
        do {
            let url = try ThemeLibrary.duplicateToThemesFolder(named: name)
            reloadUserThemes()
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } catch {
            themesFolderError = error.localizedDescription
        }
    }

    private func openThemesFolder() {
        do {
            NSWorkspace.shared.open(try ThemeLibrary.ensureDirectoryExists())
        } catch {
            themesFolderError = error.localizedDescription
        }
    }

    /// Re-reads the Themes folder and republishes settings so any newly loaded or
    /// edited theme also re-styles the already-open terminals (the store and window
    /// both re-apply appearance on `objectWillChange`).
    private func reloadUserThemes() {
        userThemeNames = ThemeLibrary.reload().map(\.name).sorted { $0.lowercased() < $1.lowercased() }
        settings.objectWillChange.send()
    }
}

private extension View {
    /// Hugs its segments, as in Rex, so it ends on the card's trailing edge with
    /// every other control. A fixed frame wider than the segments centred them
    /// in it and left a gap on the right.
    func segmentedChoice() -> some View {
        labelsHidden().pickerStyle(.segmented).fixedSize()
    }
}

/// What Appearance's Advanced Customization row pushes.
private struct AdvancedAppearanceRoute: Hashable {}

/// How much of the desktop shows through the window and how it blurs, Rex's
/// Advanced Customization page.
private struct AdvancedAppearancePane: View {
    @ObservedObject var settings: AppSettings

    var body: some View {
        Form {
            Section {
                LabeledContent {
                    HStack(spacing: 8) {
                        Slider(value: transparency, in: 0...0.8)
                            .frame(width: 160)
                        Text((1 - settings.backgroundOpacity).formatted(.percent.precision(.fractionLength(0))))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .frame(width: 40, alignment: .trailing)
                    }
                } label: {
                    SettingsLabel(
                        title: localized("Window transparency"),
                        subtext: localized("How much of the desktop shows through the terminal’s background."))
                }
                SettingsStepper(
                    title: localized("Background blur"), value: $settings.backgroundBlur, range: 0...60, step: 5,
                    display: "\(settings.backgroundBlur)")
                .disabled(settings.backgroundOpacity >= 1.0)
            } header: {
                SectionHeaderLabel(title: localized("Window Background"))
            }
        }
        .formStyle(.grouped)
        .navigationTitle(localized("Advanced Customization"))
    }

    /// The opacity setting, read the other way round, as Rex names it.
    private var transparency: Binding<Double> {
        Binding(get: { 1 - settings.backgroundOpacity }, set: { settings.backgroundOpacity = 1 - $0 })
    }
}
