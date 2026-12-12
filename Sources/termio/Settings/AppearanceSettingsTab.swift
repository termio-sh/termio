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
                LabeledContent(localized("Tab layout")) {
                    IconSegmentedControl(
                        options: [
                            .init(title: TabLayout.vertical.displayName, systemImage: "sidebar.left", value: .vertical),
                            .init(title: TabLayout.horizontal.displayName, systemImage: "rectangle.topthird.inset.filled", value: .horizontal),
                        ],
                        selection: $settings.tabLayout)
                    .fixedSize()
                }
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
                    .toggleStyle(.settingsSwitch)
                LabeledContent(localized("Inactive pane opacity")) {
                    HStack(spacing: 8) {
                        Slider(value: $settings.inactivePaneOpacity, in: 0.3...1.0)
                            .frame(width: 160)
                            .accessibilityLabel(localized("Inactive pane opacity"))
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

/// Auto, Light and Dark as Rex and System Settings show them: a small window
/// on a desktop, so the choice is seen rather than read.
private struct AppearanceModeCards: View {
    @Binding var selection: AppearanceMode

    var body: some View {
        HStack(spacing: 18) {
            ForEach(AppearanceMode.allCases) { mode in
                SettingsPictureCard(
                    title: mode.displayName,
                    isSelected: selection == mode,
                    action: { selection = mode }
                ) {
                    AppearancePictogram(mode: mode)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 4)
    }
}

/// A selectable picture: artwork on a desktop backdrop, its name under it, and
/// when chosen an accent ring set off from the card by a gap, the shape System
/// Settings uses for wallpapers and appearances.
private struct SettingsPictureCard<Artwork: View>: View {
    let title: String
    let isSelected: Bool
    let action: () -> Void
    @ViewBuilder let artwork: () -> Artwork

    @State private var isHovering = false

    private let cornerRadius: CGFloat = 13
    private let ringGap: CGFloat = 3
    private let ringWidth: CGFloat = 3

    var body: some View {
        let card = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        Button(action: action) {
            VStack(spacing: 7) {
                ZStack {
                    DesktopBackdrop()
                    artwork()
                }
                .frame(width: 112, height: 84)
                .clipShape(card)
                .overlay(card.strokeBorder(Color.black.opacity(0.10), lineWidth: 0.5))
                .padding(ringGap + ringWidth)
                .overlay(
                    RoundedRectangle(cornerRadius: cornerRadius + ringGap + ringWidth, style: .continuous)
                        .strokeBorder(Color.accentColor, lineWidth: ringWidth)
                        .opacity(isSelected ? 1 : 0)
                )
                Text(title)
                    .font(.system(size: 12, weight: isSelected ? .semibold : .regular))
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

/// A blue desktop for the picture cards: a deep diagonal gradient crossed by a
/// few soft light bands, drawn here so no wallpaper ships in the bundle.
private struct DesktopBackdrop: View {
    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width, h = geo.size.height
            ZStack {
                LinearGradient(
                    colors: [Color(red: 0.05, green: 0.62, blue: 1.0), Color(red: 0.0, green: 0.36, blue: 0.86)],
                    startPoint: .topLeading, endPoint: .bottomTrailing)
                Ellipse()
                    .fill(Color(red: 0.35, green: 0.85, blue: 1.0).opacity(0.28))
                    .frame(width: w * 1.1, height: h * 0.9)
                    .rotationEffect(.degrees(-28))
                    .offset(x: w * 0.42, y: h * 0.55)
                Ellipse()
                    .fill(Color.white.opacity(0.10))
                    .frame(width: w * 0.55, height: h * 1.6)
                    .rotationEffect(.degrees(24))
                    .offset(x: -w * 0.30, y: -h * 0.10)
                Ellipse()
                    .fill(Color(red: 0.0, green: 0.25, blue: 0.75).opacity(0.30))
                    .frame(width: w * 0.9, height: h * 0.7)
                    .rotationEffect(.degrees(-18))
                    .offset(x: -w * 0.25, y: h * 0.62)
            }
        }
        .accessibilityHidden(true)
    }
}

/// A miniature window: traffic lights, a wide pane over two small ones. Auto
/// splits it on the diagonal into its light and dark halves.
private struct AppearancePictogram: View {
    let mode: AppearanceMode

    var body: some View {
        Group {
            switch mode {
            case .light: window(dark: false)
            case .dark: window(dark: true)
            case .system:
                ZStack {
                    window(dark: true)
                    window(dark: false)
                        .mask(DiagonalHalf())
                }
            }
        }
        .frame(width: 46, height: 42)
        .shadow(color: .black.opacity(0.28), radius: 3, y: 1.5)
        .accessibilityHidden(true)
    }

    private func window(dark: Bool) -> some View {
        let frame = dark ? Color(red: 0.11, green: 0.12, blue: 0.15) : Color(white: 0.97)
        let panel = dark ? Color(red: 0.17, green: 0.19, blue: 0.24) : Color.white
        let edge = dark ? Color.white.opacity(0.16) : Color.black.opacity(0.10)
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 2) {
                Circle().fill(Color(red: 1.0, green: 0.37, blue: 0.34))
                Circle().fill(Color(red: 1.0, green: 0.74, blue: 0.18))
                Circle().fill(Color(red: 0.16, green: 0.78, blue: 0.25))
            }
            .frame(width: 14, height: 4)
            RoundedRectangle(cornerRadius: 3, style: .continuous)
                .fill(panel)
                .overlay(RoundedRectangle(cornerRadius: 3, style: .continuous).strokeBorder(edge, lineWidth: 0.5))
            HStack(spacing: 3) {
                ForEach(0..<2, id: \.self) { _ in
                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                        .fill(panel)
                        .overlay(RoundedRectangle(cornerRadius: 3, style: .continuous).strokeBorder(edge, lineWidth: 0.5))
                }
            }
            .frame(height: 11)
        }
        .padding(4)
        .background(shape.fill(frame))
        .overlay(shape.strokeBorder(edge, lineWidth: 0.5))
    }
}

/// The top-left half of a rectangle, cut on the diagonal.
private struct DiagonalHalf: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX * 0.62, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX * 0.38, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        path.closeSubpath()
        return path
    }
}

/// An AppKit segmented control with an SF Symbol beside each label, Rex's
/// Toolbar layout control. SwiftUI's segmented picker shows text or an image,
/// never both, on macOS.
struct IconSegmentedControl<Value: Hashable>: NSViewRepresentable {
    struct Option {
        let title: String
        let systemImage: String
        let value: Value
    }

    let options: [Option]
    @Binding var selection: Value

    func makeNSView(context: Context) -> NSSegmentedControl {
        let control = NSSegmentedControl()
        control.segmentCount = options.count
        control.trackingMode = .selectOne
        control.target = context.coordinator
        control.action = #selector(Coordinator.changed(_:))
        for (index, option) in options.enumerated() {
            control.setLabel(option.title, forSegment: index)
            control.setImage(NSImage(systemSymbolName: option.systemImage, accessibilityDescription: nil), forSegment: index)
            control.setImageScaling(.scaleProportionallyDown, forSegment: index)
        }
        control.setContentHuggingPriority(.required, for: .horizontal)
        return control
    }

    func updateNSView(_ control: NSSegmentedControl, context: Context) {
        context.coordinator.parent = self
        control.selectedSegment = options.firstIndex { $0.value == selection } ?? -1
    }

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    final class Coordinator: NSObject {
        var parent: IconSegmentedControl
        init(parent: IconSegmentedControl) { self.parent = parent }

        @MainActor @objc func changed(_ control: NSSegmentedControl) {
            guard parent.options.indices.contains(control.selectedSegment) else { return }
            parent.selection = parent.options[control.selectedSegment].value
        }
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
                            .accessibilityLabel(localized("Window transparency"))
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
                    .toggleStyle(.settingsSwitch)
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
                    .toggleStyle(.settingsSwitch)
                Toggle(localized("Focus follows mouse"), isOn: $settings.focusFollowsMouse)
                    .toggleStyle(.settingsSwitch)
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
