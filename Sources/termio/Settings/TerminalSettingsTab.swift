import AppKit
import SwiftUI

/// Everything about the terminal itself, in Rex's order: how text is drawn,
/// its colors, the cursor, the keyboard, the margin around the grid, history,
/// and selection. Window transparency lives under Appearance, with the rest of
/// the window's material.
struct TerminalSettingsTab: View {
    @ObservedObject var settings: AppSettings
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let faces = TerminalFontFaces(family: settings.fontFamily)
        Form {
            Section {
                TerminalFontPreview(settings: settings, faces: faces, colorScheme: colorScheme)
                FontFamilyField(
                    title: localized("Font"),
                    prompt: localized("System monospace"),
                    kind: .monospaced,
                    previewSize: settings.fontSize,
                    monospacedDefault: true,
                    showsSample: false,
                    family: $settings.fontFamily
                )
                SettingsStepper(
                    title: localized("Size"), value: $settings.fontSize, range: 8...32, step: 1,
                    display: localized("\(Int(settings.fontSize)) pt"))
                if faces.styles.count > 1 {
                    Picker(localized("Style"), selection: $settings.fontFace) {
                        Text(faces.regularName).tag("")
                        Divider()
                        ForEach(faces.styles(including: settings.fontFace).filter { $0 != faces.regularName }, id: \.self) {
                            Text($0).tag($0)
                        }
                    }
                }
                if let axis = faces.weightAxis {
                    LabeledContent(localized("Weight")) {
                        HStack(spacing: 8) {
                            Slider(value: weight(default: axis.defaultValue), in: axis.minimum...axis.maximum)
                                .frame(width: 160)
                            Text("\(Int(settings.fontWeight > 0 ? settings.fontWeight : axis.defaultValue))")
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                                .frame(width: 40, alignment: .trailing)
                        }
                    }
                }
                SettingsStepper(
                    title: localized("Line height"), value: $settings.terminalLineHeight, range: -20...100, step: 5,
                    display: "\(100 + settings.terminalLineHeight)%")
                NavigationLink(value: TerminalFontRoute()) {
                    Text(localized("Advanced Font Settings"))
                }
            } header: {
                SectionHeaderLabel(title: localized("Typography"))
            } footer: {
                if settings.inheritsGhosttyDefaults {
                    Text(localized("Font and theme values you haven’t set here follow your Ghostty config."))
                        .font(.settingsDetail)
                        .foregroundStyle(.secondary)
                }
            }
            Section {
                Toggle(isOn: $settings.improveContrast) {
                    SettingsLabel(
                        title: localized("Improve text contrast"),
                        subtext: localized("Raises text that nearly disappears against its background."))
                }
                Toggle(isOn: $settings.forceThemePalette) {
                    SettingsLabel(
                        title: localized("Force theme palette for text"),
                        subtext: localized("Draws a program’s own RGB and 256 colors in the nearest theme color."))
                }
                Toggle(isOn: $settings.displayP3) {
                    SettingsLabel(
                        title: localized("Use Display P3 color space"),
                        subtext: localized("Reads theme and program colors as Display P3, for wider color."))
                }
            } header: {
                SectionHeaderLabel(title: localized("Colors"))
            } footer: {
                // The embedded surface has no Ghostty key for it, and draws a
                // pane only where the host's server cannot stream the terminal.
                Text(localized("Force theme palette has no effect on a host running an older Termio server."))
                    .font(.settingsDetail)
                    .foregroundStyle(.secondary)
            }
            Section {
                Picker(localized("Style"), selection: $settings.cursorStyle) {
                    ForEach(CursorStyle.allCases) { style in
                        Text(style.displayName).tag(style)
                    }
                }
                Picker(localized("Blink speed"), selection: $settings.cursorBlinkSpeed) {
                    ForEach(CursorBlinkSpeed.allCases) { speed in
                        Text(speed.displayName).tag(speed)
                    }
                }
                if settings.cursorBlinkSpeed == .custom {
                    SettingsStepper(
                        title: localized("Blink interval"), value: $settings.cursorBlinkInterval, range: 100...2000, step: 50,
                        display: localized("\(settings.cursorBlinkInterval) ms"))
                }
            } header: {
                SectionHeaderLabel(title: localized("Cursor"))
            } footer: {
                Text(localized("On a host running an older Termio server, the cursor blinks at Normal speed."))
                    .font(.settingsDetail)
                    .foregroundStyle(.secondary)
            }
            Section {
                Picker(localized("Option key"), selection: $settings.optionAsAlt) {
                    ForEach(OptionAsAlt.allCases) { choice in
                        Text(choice.displayName).tag(choice)
                    }
                }
            } header: {
                SectionHeaderLabel(title: localized("Keyboard"))
            } footer: {
                Text(localized("On a host running an older Termio server, Option types special characters."))
                    .font(.settingsDetail)
                    .foregroundStyle(.secondary)
            }
            Section {
                SettingsStepper(
                    title: localized("Padding"), value: $settings.windowPadding, range: 0...40, step: 2,
                    display: localized("\(settings.windowPadding) pt"))
            } header: {
                SectionHeaderLabel(title: localized("Window"))
            }
            Section {
                SettingsStepper(
                    title: localized("Scrollback"), value: $settings.scrollbackMegabytes, range: 1...500, step: 1,
                    display: "\(settings.scrollbackMegabytes) MB")
            } header: {
                SectionHeaderLabel(title: localized("Scrolling"))
            }
            Section {
                Toggle(localized("Copy on select"), isOn: $settings.copyOnSelect)
            } header: {
                SectionHeaderLabel(title: localized("Selection"))
            }
            Section {
                LabeledContent {
                    TextField(
                        "",
                        text: $settings.terminalStartupCommand,
                        prompt: Text(localized("Login shell"))
                    )
                    .multilineTextAlignment(.trailing)
                    .labelsHidden()
                    .frame(minWidth: 180)
                } label: {
                    SettingsLabel(
                        title: localized("Startup command"),
                        subtext: localized("Executable and arguments run in new local terminal tabs. Leave empty for your login shell.")
                    )
                }
            } header: {
                SectionHeaderLabel(title: localized("Shell"))
            }
        }
        .formStyle(.grouped)
        .navigationDestination(for: TerminalFontRoute.self) { _ in
            TerminalFontPane(settings: settings).navigationBarBackButtonHidden()
        }
    }

    /// The weight slider starts at the face's own weight until it is moved.
    private func weight(default value: Double) -> Binding<Double> {
        Binding(
            get: { settings.fontWeight > 0 ? settings.fontWeight : value },
            set: { settings.fontWeight = $0.rounded() }
        )
    }
}

/// What the Font section's row pushes, named so the shared stack can't confuse it.
private struct TerminalFontRoute: Hashable {}

/// How the terminal draws text in its font: spacing, ligatures, which styles get
/// their own face and which face, smoothing, and the fallback chain. Every row is
/// one Ghostty font key, so a Ghostty user finds the same knobs here.
private struct TerminalFontPane: View {
    @ObservedObject var settings: AppSettings
    /// Every installed family, loaded off the main thread when Settings opens.
    @ObservedObject private var fontCatalog = InstalledFontCatalog.shared
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let styles = settings.fontStyles
        let faces = TerminalFontFaces(family: settings.fontFamily)
        Form {
            Section {
                TerminalFontPreview(settings: settings, faces: faces, colorScheme: colorScheme)
                // Rex's field and unit pop-up: a number in pixels or percent.
                LabeledContent(localized("Character spacing")) {
                    HStack(spacing: 6) {
                        TextField(
                            localized("Character spacing"), value: $settings.characterSpacing,
                            format: .number)
                            .labelsHidden()
                            .multilineTextAlignment(.trailing)
                            .monospacedDigit()
                            .frame(width: 48)
                        Stepper(
                            localized("Character spacing"), value: $settings.characterSpacing,
                            in: settings.characterSpacingUnit == .percent ? -50...100 : -5...20)
                            .labelsHidden()
                        Picker(localized("Unit"), selection: $settings.characterSpacingUnit) {
                            ForEach(SpacingUnit.allCases) { Text($0.displayName).tag($0) }
                        }
                        .labelsHidden()
                        .fixedSize()
                    }
                }
                Toggle(localized("Ligatures"), isOn: $settings.ligatures)
                Picker(localized("Render bold and italic"), selection: $settings.fontStyles) {
                    ForEach(FontStyleRendering.allCases) { style in
                        Text(style.displayName).tag(style)
                    }
                }
                facePicker(localized("Bold face"), $settings.boldFace, faces: faces, traits: .boldFontMask)
                    .disabled(!styles.drawsBold)
                facePicker(localized("Italic face"), $settings.italicFace, faces: faces, traits: .italicFontMask)
                    .disabled(!styles.drawsItalic)
                facePicker(
                    localized("Bold italic face"), $settings.boldItalicFace, faces: faces,
                    traits: [.boldFontMask, .italicFontMask])
                    .disabled(styles != .both)
                // Only for a family missing a face, where it changes anything.
                if !faces.has(.boldFontMask) || !faces.has(.italicFontMask) {
                    Toggle(isOn: $settings.syntheticStyles) {
                        SettingsLabel(
                            title: localized("Synthesize missing styles"),
                            subtext: localized("Draws a faux bold or italic where this font has no such face."))
                    }
                }
            }
            Section {
                Toggle(localized("Font smoothing"), isOn: $settings.fontThicken)
                LabeledContent {
                    HStack(spacing: 8) {
                        Slider(value: smoothingStrength, in: 0...255)
                            .frame(width: 160)
                        Text("\(settings.smoothingStrength)")
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .frame(width: 40, alignment: .trailing)
                    }
                } label: {
                    SettingsLabel(
                        title: localized("Smoothing strength"),
                        subtext: localized("How much Font smoothing thickens text."))
                }
                .disabled(!settings.fontThicken)
                Picker(selection: $settings.textBlending) {
                    ForEach(TextBlending.allCases) { Text($0.displayName).tag($0) }
                } label: {
                    SettingsLabel(
                        title: localized("Text blending"),
                        subtext: localized("Linear removes dark edges between some colors, such as red on green. It needs an opaque window."))
                }
            }
            Section {
                LabeledContent {
                    Menu(localized("Add…")) {
                        ForEach(fontCatalog.all.filter { !settings.fontFallbacks.contains($0) }, id: \.self) { family in
                            Button(family) { settings.fontFallbacks.append(family) }
                        }
                    }
                    .fixedSize()
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(localized("Fallback fonts"))
                        Text(localized("Used in order for characters the terminal font doesn’t have."))
                            .font(.settingsDetail)
                            .foregroundStyle(.secondary)
                    }
                }
                ForEach(settings.fontFallbacks, id: \.self) { family in
                    LabeledContent(family) {
                        Button {
                            settings.fontFallbacks.removeAll { $0 == family }
                        } label: {
                            Image(systemName: "minus.circle")
                        }
                        .buttonStyle(.borderless)
                        .help(localized("Remove"))
                    }
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle(localized("Advanced Font Settings"))
    }

    private var smoothingStrength: Binding<Double> {
        Binding(get: { Double(settings.smoothingStrength) }, set: { settings.smoothingStrength = Int($0.rounded()) })
    }

    /// Automatic, named after the face the system would pick, then every style
    /// the family has. A saved face the family lacks stays listed, so changing
    /// the family never silently rewrites the choice.
    private func facePicker(
        _ title: String, _ face: Binding<String>, faces: TerminalFontFaces, traits: NSFontTraitMask
    ) -> some View {
        var styles = faces.styles
        if !face.wrappedValue.isEmpty, !styles.contains(face.wrappedValue) { styles.append(face.wrappedValue) }
        let automatic = faces.automatic(traits).map { localized("Automatic (\($0))") } ?? localized("Automatic")
        return Picker(title, selection: face) {
            Text(automatic).tag("")
            Divider()
            ForEach(styles, id: \.self) { style in
                Text(style).tag(style)
            }
        }
    }
}

/// The styles one family offers, and which of them the system picks for a trait.
@MainActor
private struct TerminalFontFaces {
    struct Axis {
        let minimum: Double
        let maximum: Double
        let defaultValue: Double
    }

    let family: String
    let styles: [String]
    /// The `wght` axis when the family is a variable font, which is what shows Weight.
    let weightAxis: Axis?

    init(family: String) {
        self.family = family
        let members = NSFontManager.shared.availableMembers(ofFontFamily: family) ?? []
        styles = members.compactMap { $0.count > 1 ? $0[1] as? String : nil }
        weightAxis = NSFont(name: family, size: 13).flatMap { font in
            let axes = CTFontCopyVariationAxes(font as CTFont) as? [[CFString: Any]] ?? []
            let weight = axes.first { ($0[kCTFontVariationAxisIdentifierKey] as? NSNumber)?.intValue == 0x7767_6874 }
            guard let weight,
                  let minimum = (weight[kCTFontVariationAxisMinimumValueKey] as? NSNumber)?.doubleValue,
                  let maximum = (weight[kCTFontVariationAxisMaximumValueKey] as? NSNumber)?.doubleValue,
                  let value = (weight[kCTFontVariationAxisDefaultValueKey] as? NSNumber)?.doubleValue,
                  maximum > minimum
            else { return nil }
            return Axis(minimum: minimum, maximum: maximum, defaultValue: value)
        }
    }

    /// The style a family's plain regular face is called ("Regular", "Book").
    var regularName: String {
        NSFont(name: family, size: 13).flatMap { CTFontCopyName($0 as CTFont, kCTFontStyleNameKey) as String? }
            ?? localized("Regular")
    }

    /// The family's styles, plus a saved one it lacks, so a family change never
    /// silently rewrites a choice.
    func styles(including saved: String) -> [String] {
        saved.isEmpty || styles.contains(saved) ? styles : styles + [saved]
    }

    func has(_ traits: NSFontTraitMask) -> Bool {
        guard let base = NSFont(name: family, size: 13) else { return true }
        return NSFontManager.shared.traits(of: NSFontManager.shared.convert(base, toHaveTrait: traits)).contains(traits)
    }

    func automatic(_ traits: NSFontTraitMask) -> String? {
        guard has(traits), let base = NSFont(name: family, size: 13) else { return nil }
        return CTFontCopyName(NSFontManager.shared.convert(base, toHaveTrait: traits) as CTFont, kCTFontStyleNameKey)
            as String?
    }

    /// The regular face with the chosen style and weight.
    func regular(face: String, weight: Double, size: CGFloat) -> NSFont {
        var font = NSFont(name: family, size: size) ?? NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
        if !face.isEmpty, styles.contains(face),
           let named = NSFont(descriptor: NSFontDescriptor(fontAttributes: [.family: family, .face: face]), size: size) {
            font = named
        }
        if weight > 0, weightAxis != nil {
            let descriptor = font.fontDescriptor.addingAttributes(
                [NSFontDescriptor.AttributeName(rawValue: kCTFontVariationAttribute as String): [0x7767_6874: weight]])
            font = NSFont(descriptor: descriptor, size: size) ?? font
        }
        return font
    }

    /// The face a style draws in: the named one when the family has it, else the
    /// system's pick for the trait, else a slanted regular when synthetic styles
    /// are on, else regular, the order the renderers use.
    func font(
        face: String, traits: NSFontTraitMask, drawn: Bool, synthetic: Bool, regular: NSFont
    ) -> NSFont {
        guard drawn else { return regular }
        let size = regular.pointSize
        if !face.isEmpty, styles.contains(face),
           let named = NSFont(descriptor: NSFontDescriptor(fontAttributes: [.family: family, .face: face]), size: size) {
            return named
        }
        if has(traits) { return NSFontManager.shared.convert(regular, toHaveTrait: traits) }
        guard synthetic, traits.contains(.italicFontMask) else { return regular }
        let slant = AffineTransform(m11: 1, m12: 0, m21: 0.21, m22: 1, tX: 0, tY: 0)
        let descriptor = regular.fontDescriptor.addingAttributes([.matrix: slant])
        return NSFont(descriptor: descriptor, size: size) ?? regular
    }
}

/// A few lines of a build, drawn in the terminal's own colors and faces, so each
/// row's effect shows above it as it changes.
private struct TerminalFontPreview: View {
    @ObservedObject var settings: AppSettings
    let faces: TerminalFontFaces
    let colorScheme: ColorScheme

    var body: some View {
        let size = CGFloat(min(max(settings.fontSize, 9), 22))
        let styles = settings.fontStyles
        let regular = faces.regular(face: settings.fontFace, weight: settings.fontWeight, size: size)
        let bold = faces.font(
            face: settings.boldFace, traits: .boldFontMask, drawn: styles.drawsBold,
            synthetic: settings.syntheticStyles, regular: regular)
        let italic = faces.font(
            face: settings.italicFace, traits: .italicFontMask, drawn: styles.drawsItalic,
            synthetic: settings.syntheticStyles, regular: regular)
        // Line height as the grid adds it: a share of the font's own line.
        let lineGap = (regular.ascender - regular.descender + regular.leading) * CGFloat(settings.terminalLineHeight) / 100
        let ink = settings.editorInk(for: colorScheme)
        let fauxBold = settings.syntheticStyles && styles.drawsBold && settings.boldFace.isEmpty
            && !faces.has(.boldFontMask)
        PreviewText(text: {
            let text = NSMutableAttributedString()
            let lines: [[(String, NSFont, Bool)]] = [
                [("~/termio main $ swift build && swift test", regular, false)],
                [("main.swift:4: warning: 'run() -> Bool' is deprecated", regular, false)],
                [("Build complete! ", bold, fauxBold), ("(1.24 sec)", italic, false)],
            ]
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineSpacing = max(0, lineGap)
            paragraph.lineBreakMode = .byClipping
            for (index, line) in lines.enumerated() {
                for (string, font, faux) in line {
                    var attributes: [NSAttributedString.Key: Any] = [
                        .font: settings.ligatures ? font : Self.withoutLigatures(font),
                        .foregroundColor: ink,
                        .kern: tracking(font),
                        .paragraphStyle: paragraph,
                        .ligature: settings.ligatures ? 1 : 0,
                    ]
                    // The renderer's faux bold: the outline stroked over its fill.
                    if faux { attributes[.strokeWidth] = -3.0 }
                    text.append(NSAttributedString(string: string, attributes: attributes))
                }
                if index < lines.count - 1 { text.append(NSAttributedString(string: "\n")) }
            }
            return text
        }())
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color(nsColor: settings.terminalBackgroundColor))
        )
    }

    /// Character spacing in points: device pixels as Ghostty counts them, or a
    /// share of the font's own advance.
    private func tracking(_ font: NSFont) -> CGFloat {
        let spacing = CGFloat(settings.characterSpacing)
        if settings.characterSpacingUnit == .percent {
            return font.maximumAdvancement.width * spacing / 100
        }
        return spacing / (NSScreen.main?.backingScaleFactor ?? 2)
    }

    private static func withoutLigatures(_ font: NSFont) -> NSFont {
        let features: [[NSFontDescriptor.FeatureKey: Any]] = ["calt", "liga", "dlig"].map {
            [.init(rawValue: kCTFontOpenTypeFeatureTag as String): $0,
             .init(rawValue: kCTFontOpenTypeFeatureValue as String): 0]
        }
        let descriptor = font.fontDescriptor.addingAttributes([.featureSettings: features])
        return NSFont(descriptor: descriptor, size: font.pointSize) ?? font
    }
}

/// Attributed text drawn by AppKit, which honours the stroke a faux bold
/// needs and SwiftUI's `Text` drops.
private struct PreviewText: NSViewRepresentable {
    let text: NSAttributedString

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField(labelWithAttributedString: text)
        field.maximumNumberOfLines = 0
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        field.attributedStringValue = text
    }
}
