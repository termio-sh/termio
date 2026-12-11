import AppKit
import SwiftUI

/// Interface settings: color appearance, tab layout, pane focus cues, and
/// motion. Secondary sidebar, pane, and transparency controls sit behind
/// `Customize…` sub-pages so the first screen stays calm and scannable.
struct AppearanceSettingsTab: View {
    @ObservedObject var settings: AppSettings

    private var backgroundSummary: String {
        settings.backgroundOpacity >= 1.0
            ? localized("Opaque")
            : (1 - settings.backgroundOpacity).formatted(.percent.precision(.fractionLength(0)))
    }

    var body: some View {
        Form {
            Section {
                AppearanceModeCards(selection: $settings.appearanceMode)
                NavigationLink(value: WindowBackgroundRoute()) {
                    HStack {
                        Text(localized("Window background"))
                        Spacer(minLength: 8)
                        Text(backgroundSummary)
                            .font(.settingsDetail)
                            .foregroundStyle(.secondary)
                    }
                }
            } header: {
                SectionHeaderLabel(title: localized("Appearance"))
            }

            Section {
                TabLayoutCards(selection: $settings.tabLayout)
                NavigationLink(value: SidebarCustomizationRoute()) {
                    Text(localized("Customize Sidebar…"))
                }
            } header: {
                SectionHeaderLabel(title: localized("Tabs & Sidebar"))
            } footer: {
                Text(localized("Vertical lists tabs in the sidebar. Horizontal places each project’s tabs above the panes."))
                    .font(.settingsDetail)
                    .foregroundStyle(.secondary)
            }

            Section {
                Toggle(localized("Highlight active pane"), isOn: $settings.highlightActivePane)
                    .toggleStyle(.switch)
                LabeledContent(localized("Inactive pane opacity")) {
                    HStack(spacing: 8) {
                        Slider(value: $settings.inactivePaneOpacity, in: 0.3...1.0, step: 0.05)
                            .frame(width: 160)
                        Text(settings.inactivePaneOpacity.formatted(.percent.precision(.fractionLength(0))))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .frame(width: 40, alignment: .trailing)
                    }
                }
                NavigationLink(value: PaneCustomizationRoute()) {
                    Text(localized("Customize Panes…"))
                }
            } header: {
                SectionHeaderLabel(title: localized("Panes"))
            } footer: {
                Text(localized("Highlight the focused pane or dim unfocused panes when viewing a split."))
                    .font(.settingsDetail)
                    .foregroundStyle(.secondary)
            }

            Section {
                LabeledContent(localized("Animation style")) {
                    Picker(localized("Animation style"), selection: $settings.animationStyle) {
                        ForEach(AnimationStyle.allCases) { Text($0.displayName).tag($0) }
                    }
                    .segmentedChoice()
                }
            } header: {
                SectionHeaderLabel(title: localized("Animation"))
            } footer: {
                Text(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
                    ? localized("Animations are turned off by Reduce Motion in System Settings.")
                    : localized("Sets how panes and the sidebar move — quickly without bounce, with a light spring, or at once."))
                    .font(.settingsDetail)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .navigationDestination(for: WindowBackgroundRoute.self) { _ in
            WindowBackgroundPane(settings: settings)
                .navigationBarBackButtonHidden()
                .settingsPageTitle(localized("Window Background"))
        }
        .navigationDestination(for: SidebarCustomizationRoute.self) { _ in
            SidebarCustomizationPane(settings: settings)
                .navigationBarBackButtonHidden()
                .settingsPageTitle(localized("Customize Sidebar"))
        }
        .navigationDestination(for: PaneCustomizationRoute.self) { _ in
            PaneCustomizationPane(settings: settings)
                .navigationBarBackButtonHidden()
                .settingsPageTitle(localized("Customize Panes"))
        }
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

// MARK: - Picture Cards

/// Three schematic window cards for Auto, Light, and Dark appearance.
private struct AppearanceModeCards: View {
    @Binding var selection: AppearanceMode

    var body: some View {
        HStack(spacing: 14) {
            ForEach(AppearanceMode.allCases) { mode in
                SettingsPictureCard(
                    title: mode.displayName,
                    isSelected: selection == mode,
                    action: { selection = mode }
                ) {
                    AppearanceCardArtwork(mode: mode)
                }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 6)
    }
}

/// Two schematic window cards for Vertical and Horizontal tab layouts.
private struct TabLayoutCards: View {
    @Binding var selection: TabLayout

    var body: some View {
        HStack(spacing: 14) {
            ForEach(TabLayout.allCases) { layout in
                SettingsPictureCard(
                    title: layout.displayName,
                    isSelected: selection == layout,
                    action: { selection = layout }
                ) {
                    TabLayoutCardArtwork(layout: layout)
                }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 6)
    }
}

/// Clickable schematic option card using the same neutral ink selection ring as
/// `ThemeStrip` — never accent blue.
private struct SettingsPictureCard<Artwork: View>: View {
    let title: String
    let isSelected: Bool
    let action: () -> Void
    @ViewBuilder let artwork: () -> Artwork

    @State private var isHovering = false

    private let cornerRadius: CGFloat = 12
    private let ringGap: CGFloat = 2

    var body: some View {
        Button(action: action) {
            VStack(spacing: 6) {
                artwork()
                    .frame(maxWidth: .infinity)
                    .frame(height: 78)
                    .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                            .strokeBorder(isHovering ? InkStyle.strongStroke : InkStyle.stroke, lineWidth: 1)
                    )
                    .padding(ringGap)
                    .overlay(
                        RoundedRectangle(cornerRadius: cornerRadius + ringGap, style: .continuous)
                            .strokeBorder(Color.accentColor.opacity(isSelected ? 1 : 0), lineWidth: 2.5)
                    )
                Text(title)
                    .font(.system(size: 12))
                    .fontWeight(isSelected ? .semibold : .regular)
                    .foregroundStyle(isSelected || isHovering ? .primary : .secondary)
                    .lineLimit(1)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.97))
        .onHover { isHovering = $0 }
        .accessibilityLabel(title)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// Clean schematic mini-window for Auto, Light, or Dark — drawn directly on a
/// neutral desk ground without a loud wallpaper.
private struct AppearanceCardArtwork: View {
    let mode: AppearanceMode

    var body: some View {
        switch mode {
        case .light:
            window(dark: false)
        case .dark:
            window(dark: true)
        case .system:
            GeometryReader { geo in
                ZStack {
                    window(dark: false)
                        .mask(alignment: .leading) {
                            Rectangle().frame(width: geo.size.width / 2)
                        }
                    window(dark: true)
                        .mask(alignment: .trailing) {
                            Rectangle().frame(width: geo.size.width / 2)
                        }
                    Rectangle()
                        .fill(Color.primary.opacity(0.18))
                        .frame(width: 0.5)
                }
            }
        }
    }

    private func window(dark: Bool) -> some View {
        let desk = dark ? Color(white: 0.14) : Color(white: 0.91)
        let sidebar = dark ? Color(white: 0.20) : Color(white: 0.96)
        let canvas = dark ? Color(white: 0.09) : Color(white: 1.0)
        let ink = dark ? Color.white : Color.black
        let border = dark ? Color.white.opacity(0.14) : Color.black.opacity(0.10)

        return ZStack {
            desk
            HStack(spacing: 4) {
                // Miniature sidebar
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 2.5) {
                        ForEach(0..<3, id: \.self) { _ in
                            Circle().fill(ink.opacity(0.22)).frame(width: 4, height: 4)
                        }
                    }
                    .padding(.bottom, 2)
                    Capsule().fill(ink.opacity(0.16)).frame(height: 5)
                    Capsule().fill(ink.opacity(0.08)).frame(width: 24, height: 4)
                    Capsule().fill(ink.opacity(0.08)).frame(width: 20, height: 4)
                    Spacer(minLength: 0)
                }
                .padding(5)
                .frame(width: 36)
                .background(sidebar)
                .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .strokeBorder(border, lineWidth: 0.5)
                )

                // Miniature terminal card
                VStack(alignment: .leading, spacing: 4.5) {
                    Capsule().fill(ink.opacity(0.22)).frame(width: 26, height: 3.5)
                    Divider().opacity(0.25)
                    HStack(spacing: 3) {
                        Capsule().fill(ink.opacity(0.55)).frame(width: 18, height: 3)
                        Capsule().fill(ink.opacity(0.25)).frame(width: 26, height: 3)
                    }
                    Capsule().fill(ink.opacity(0.32)).frame(width: 40, height: 3)
                    HStack(spacing: 2) {
                        Capsule().fill(ink.opacity(0.45)).frame(width: 12, height: 3)
                        RoundedRectangle(cornerRadius: 1).fill(ink.opacity(0.75)).frame(width: 4, height: 6)
                    }
                    Spacer(minLength: 0)
                }
                .padding(6)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(canvas)
                .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .strokeBorder(border, lineWidth: 0.5)
                )
            }
            .padding(8)
        }
        .accessibilityHidden(true)
    }
}

/// Clean schematic mini-window contrasting Vertical sidebar tabs against a
/// Horizontal top tab strip.
private struct TabLayoutCardArtwork: View {
    let layout: TabLayout
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let dark = colorScheme == .dark
        let desk = dark ? Color(white: 0.14) : Color(white: 0.91)
        let sidebar = dark ? Color(white: 0.20) : Color(white: 0.96)
        let canvas = dark ? Color(white: 0.09) : Color(white: 1.0)
        let ink = dark ? Color.white : Color.black
        let border = dark ? Color.white.opacity(0.14) : Color.black.opacity(0.10)

        ZStack {
            desk
            HStack(spacing: 5) {
                if layout == .vertical {
                    // Wide sidebar listing tabs vertically
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 2.5) {
                            ForEach(0..<3, id: \.self) { _ in
                                Circle().fill(ink.opacity(0.22)).frame(width: 4, height: 4)
                            }
                        }
                        .padding(.bottom, 2)
                        RoundedRectangle(cornerRadius: 3, style: .continuous)
                            .fill(ink.opacity(0.20))
                            .frame(height: 8)
                        RoundedRectangle(cornerRadius: 3, style: .continuous)
                            .fill(ink.opacity(0.08))
                            .frame(height: 7)
                        RoundedRectangle(cornerRadius: 3, style: .continuous)
                            .fill(ink.opacity(0.08))
                            .frame(height: 7)
                        Spacer(minLength: 0)
                    }
                    .padding(5)
                    .frame(width: 52)
                    .background(sidebar)
                    .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .strokeBorder(border, lineWidth: 0.5)
                    )

                    terminalPane(canvas: canvas, ink: ink, border: border)
                } else {
                    // Compact project rail + horizontal tab strip above the pane
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 2.5) {
                            ForEach(0..<3, id: \.self) { _ in
                                Circle().fill(ink.opacity(0.22)).frame(width: 4, height: 4)
                            }
                        }
                        .padding(.bottom, 2)
                        Capsule().fill(ink.opacity(0.18)).frame(height: 6)
                        Capsule().fill(ink.opacity(0.08)).frame(height: 5)
                        Spacer(minLength: 0)
                    }
                    .padding(5)
                    .frame(width: 34)
                    .background(sidebar)
                    .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .strokeBorder(border, lineWidth: 0.5)
                    )

                    VStack(spacing: 4) {
                        HStack(spacing: 4) {
                            Capsule()
                                .fill(canvas)
                                .overlay(Capsule().strokeBorder(border, lineWidth: 0.5))
                                .frame(height: 10)
                            Capsule()
                                .fill(ink.opacity(0.09))
                                .frame(height: 10)
                            Capsule()
                                .fill(ink.opacity(0.09))
                                .frame(height: 10)
                        }
                        terminalPane(canvas: canvas, ink: ink, border: border)
                    }
                }
            }
            .padding(8)
        }
        .accessibilityHidden(true)
    }

    private func terminalPane(canvas: Color, ink: Color, border: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 3) {
                Capsule().fill(ink.opacity(0.50)).frame(width: 20, height: 3)
                Capsule().fill(ink.opacity(0.22)).frame(width: 30, height: 3)
            }
            Capsule().fill(ink.opacity(0.28)).frame(width: 44, height: 3)
            Capsule().fill(ink.opacity(0.18)).frame(width: 32, height: 3)
            Spacer(minLength: 0)
        }
        .padding(7)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(canvas)
        .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .strokeBorder(border, lineWidth: 0.5)
        )
    }
}

// MARK: - Sub-pages

private struct WindowBackgroundRoute: Hashable {}
private struct SidebarCustomizationRoute: Hashable {}
private struct PaneCustomizationRoute: Hashable {}

/// Window transparency and backdrop blur.
private struct WindowBackgroundPane: View {
    @ObservedObject var settings: AppSettings

    var body: some View {
        Form {
            Section {
                LabeledContent(localized("Window transparency")) {
                    HStack(spacing: 8) {
                        Slider(value: transparency, in: 0...0.8)
                            .frame(width: 160)
                        Text((1 - settings.backgroundOpacity).formatted(.percent.precision(.fractionLength(0))))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .frame(width: 40, alignment: .trailing)
                    }
                }
                SettingsStepper(
                    title: localized("Background blur"), value: $settings.backgroundBlur, range: 0...60, step: 5,
                    display: "\(settings.backgroundBlur)")
                    .disabled(settings.backgroundOpacity >= 1.0)
            } header: {
                SectionHeaderLabel(title: localized("Window Background"))
            } footer: {
                Text(localized("Controls how much of the desktop shows through the terminal and how strongly it blurs."))
                    .font(.settingsDetail)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .navigationTitle(localized("Window Background"))
    }

    private var transparency: Binding<Double> {
        Binding(get: { 1 - settings.backgroundOpacity }, set: { settings.backgroundOpacity = 1 - $0 })
    }
}

/// Sidebar typography, density, file tree, and editor line height.
private struct SidebarCustomizationPane: View {
    @ObservedObject var settings: AppSettings

    var body: some View {
        Form {
            Section {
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
                SectionHeaderLabel(title: localized("Sidebar"))
            }

            Section {
                Toggle(localized("Dim ignored files"), isOn: $settings.dimIgnoredFiles)
                    .toggleStyle(.switch)
            } header: {
                SectionHeaderLabel(title: localized("File Tree"))
            } footer: {
                Text(localized("Shows files and folders ignored by Git in a muted color."))
                    .font(.settingsDetail)
                    .foregroundStyle(.secondary)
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
        }
        .formStyle(.grouped)
        .navigationTitle(localized("Customize Sidebar"))
    }
}

/// Secondary pane behaviors: split balancing, pointer focus, and inner padding.
private struct PaneCustomizationPane: View {
    @ObservedObject var settings: AppSettings

    var body: some View {
        Form {
            Section {
                Toggle(localized("Autobalance splits"), isOn: $settings.autobalanceSplits)
                    .toggleStyle(.switch)
                Toggle(localized("Focus follows mouse"), isOn: $settings.focusFollowsMouse)
                    .toggleStyle(.switch)
            } header: {
                SectionHeaderLabel(title: localized("Splits & Focus"))
            } footer: {
                Text(localized("Autobalance evens out panes when one opens or closes, leaving dragged dividers put. Focus follows mouse focuses any pane under the pointer."))
                    .font(.settingsDetail)
                    .foregroundStyle(.secondary)
            }

            Section {
                SettingsStepper(
                    title: localized("Padding"), value: $settings.windowPadding, range: 0...40, step: 2,
                    display: localized("\(settings.windowPadding) pt"))
            } header: {
                SectionHeaderLabel(title: localized("Spacing"))
            } footer: {
                Text(localized("Space between the terminal text and the edge of its pane."))
                    .font(.settingsDetail)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .navigationTitle(localized("Customize Panes"))
    }
}
