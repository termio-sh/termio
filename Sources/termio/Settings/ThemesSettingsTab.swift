import AppKit
import GhosttyTheme
import SwiftUI

/// Dedicated Themes page: a live preview of the active palette above Light and
/// Dark theme strips, plus access to the user's Ghostty Themes folder.
struct ThemesSettingsTab: View {
    @ObservedObject var settings: AppSettings

    @State private var userThemeNames: [String] = ThemeLibrary.userThemeNames
    @State private var themesFolderError: String?
    @Environment(\.colorScheme) private var colorScheme

    private var showsDark: Bool {
        switch settings.appearanceMode {
        case .light: false
        case .dark: true
        case .system: colorScheme == .dark
        }
    }

    private var activeThemeName: String {
        showsDark ? settings.darkThemeName : settings.lightThemeName
    }

    var body: some View {
        Form {
            Section {
                ThemeLivePreview(
                    themeName: activeThemeName,
                    prefersDark: showsDark,
                    fontFamily: settings.fontFamily
                )
            } header: {
                SectionHeaderLabel(title: localized("Preview"))
            }
            Section {
                ThemeStrip(
                    title: localized("Light"), prefersDark: false, selection: $settings.lightThemeName,
                    userThemeNames: userThemeNames, onDuplicate: duplicate, isActive: !showsDark)
                ThemeStrip(
                    title: localized("Dark"), prefersDark: true, selection: $settings.darkThemeName,
                    userThemeNames: userThemeNames, onDuplicate: duplicate, isActive: showsDark)
            } header: {
                SectionHeaderLabel(title: localized("Color Schemes"))
            } footer: {
                Text(localized("Termio switches between the light and dark schemes automatically when Appearance is set to Auto."))
                    .font(.settingsDetail)
                    .foregroundStyle(.secondary)
            }
            Section {
                LabeledContent(localized("Custom themes")) {
                    Button(localized("Open Themes Folder…"), action: openThemesFolder)
                }
            } footer: {
                Text(localized("Drop a Ghostty theme file into the Themes folder to add your own, or right-click a theme above to duplicate it."))
                    .font(.settingsDetail)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .onAppear(perform: reloadUserThemes)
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

    private func reloadUserThemes() {
        userThemeNames = ThemeLibrary.reload().map(\.name).sorted { $0.lowercased() < $1.lowercased() }
        settings.objectWillChange.send()
    }
}

/// Live terminal preview rendered with the currently active theme's real palette
/// (background, foreground, ANSI red/green/yellow/blue/cyan, and cursor).
private struct ThemeLivePreview: View {
    let themeName: String
    let prefersDark: Bool
    let fontFamily: String

    private var definition: GhosttyThemeDefinition? {
        themeName.isEmpty ? nil : ThemeLibrary.theme(named: themeName)
    }

    private var background: Color {
        definition.flatMap { Color(hex: $0.background) } ?? (prefersDark ? .black : .white)
    }

    private var foreground: Color {
        definition.flatMap { Color(hex: $0.foreground) } ?? (prefersDark ? .white : .black)
    }

    private var cursor: Color {
        definition?.cursorColor.flatMap { Color(hex: $0) } ?? foreground
    }

    private func ansi(_ slot: Int, fallback: Color) -> Color {
        definition?.palette[slot].flatMap { Color(hex: $0) } ?? fallback
    }

    private var font: Font {
        if !fontFamily.isEmpty, NSFont(name: fontFamily, size: 12) != nil {
            return .custom(fontFamily, size: 12)
        }
        return .system(size: 12, design: .monospaced)
    }

    private var displayName: String {
        themeName.isEmpty ? localized("Terminal default") : themeName
    }

    var body: some View {
        let red = ansi(1, fallback: .red)
        let green = ansi(2, fallback: .green)
        let yellow = ansi(3, fallback: .yellow)
        let blue = ansi(4, fallback: .blue)
        let cyan = ansi(6, fallback: .cyan)
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)

        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(prefersDark ? localized("Dark") : localized("Light"))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(foreground.opacity(0.6))
                Text("·")
                    .font(.system(size: 11))
                    .foregroundStyle(foreground.opacity(0.4))
                Text(displayName)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(foreground.opacity(0.85))
                Spacer()
                HStack(spacing: 4) {
                    ForEach([1, 2, 3, 4, 5, 6], id: \.self) { slot in
                        Circle()
                            .fill(ansi(slot, fallback: foreground))
                            .frame(width: 6, height: 6)
                    }
                }
            }
            .padding(.bottom, 2)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 0) {
                    Text(verbatim: "~/termio ").foregroundStyle(cyan)
                    Text(verbatim: "main ").foregroundStyle(blue)
                    Text(verbatim: "$ swift test").foregroundStyle(foreground)
                }
                HStack(spacing: 0) {
                    Text(verbatim: "passed ").foregroundStyle(green)
                    Text(verbatim: "1252 tests").foregroundStyle(foreground)
                    Text(verbatim: " · ").foregroundStyle(foreground.opacity(0.45))
                    Text(verbatim: "0 failed").foregroundStyle(foreground.opacity(0.75))
                }
                HStack(spacing: 0) {
                    Text(verbatim: "+42 ").foregroundStyle(green)
                    Text(verbatim: "-11 ").foregroundStyle(red)
                    Text(verbatim: "warning: ").foregroundStyle(yellow)
                    Text(verbatim: "unused value").foregroundStyle(foreground.opacity(0.8))
                }
                HStack(spacing: 0) {
                    Text(verbatim: "~/termio ").foregroundStyle(cyan)
                    Text(verbatim: "$ ").foregroundStyle(foreground)
                    Rectangle()
                        .fill(cursor)
                        .frame(width: 7, height: 13)
                }
            }
            .font(font)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(background)
        .clipShape(shape)
        .overlay(shape.strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5))
        .padding(.vertical, 2)
    }
}
