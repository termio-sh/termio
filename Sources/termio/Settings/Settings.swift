import Combine
import Foundation
import GhosttyTheme

/// Terminal cursor shape. Raw values are deliberately the exact Ghostty config
/// tokens, so persistence, the settings picker, and the `TermioStore` mapping all
/// share one type without any string literals drifting apart.
enum CursorStyle: String, CaseIterable, Identifiable {
    case block
    case bar
    case underline

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .block: return localized("Block")
        case .bar: return localized("Bar")
        case .underline: return localized("Underline")
        }
    }
}

/// How fast the terminal cursor blinks. Off is the old Blink switch turned off.
enum CursorBlinkSpeed: String, CaseIterable, Identifiable {
    case off
    case slow
    case normal
    case fast
    case custom

    var id: String { rawValue }

    /// Milliseconds the cursor stays in each half of a blink; nil when it does not blink.
    func interval(custom: Int) -> Int? {
        switch self {
        case .off: return nil
        case .slow: return 1000
        case .normal: return 600
        case .fast: return 300
        case .custom: return custom
        }
    }

    var displayName: String {
        switch self {
        case .off: return localized("Off")
        case .slow: return localized("Slow")
        case .normal: return localized("Normal")
        case .fast: return localized("Fast")
        case .custom: return localized("Custom")
        }
    }
}

/// Which Option keys send Alt (an Escape prefix) instead of typing special
/// characters, as Ghostty's `macos-option-as-alt`.
enum OptionAsAlt: String, CaseIterable, Identifiable {
    case off = "false"
    case left
    case right
    case both = "true"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .off: return localized("Types special characters")
        case .left: return localized("Left Option sends Alt")
        case .right: return localized("Right Option sends Alt")
        case .both: return localized("Both send Alt")
        }
    }
}

/// The unit Character spacing counts in, as Ghostty's `adjust-cell-width`
/// takes either.
enum SpacingUnit: String, CaseIterable, Identifiable {
    case pixels
    case percent

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .pixels: return localized("px")
        case .percent: return "%"
        }
    }
}

/// Where glyph edges blend with the background, as Ghostty's `alpha-blending`.
enum TextBlending: String, CaseIterable, Identifiable {
    case native
    case linear
    case linearCorrected = "linear-corrected"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .native: return localized("System")
        case .linear: return localized("Linear")
        case .linearCorrected: return localized("Linear, corrected")
        }
    }
}

/// Which of bold and italic text the terminal draws in their own faces. The
/// others draw in the regular face, as Ghostty's `font-style-* = false`.
enum FontStyleRendering: String, CaseIterable, Identifiable {
    case both
    case bold
    case italic
    case neither

    var id: String { rawValue }

    var drawsBold: Bool { self == .both || self == .bold }
    var drawsItalic: Bool { self == .both || self == .italic }

    var displayName: String {
        switch self {
        case .both: return localized("Both")
        case .bold: return localized("Bold only")
        case .italic: return localized("Italic only")
        case .neither: return localized("Neither")
        }
    }
}

/// How termio resolves its light/dark appearance: follow the system, or pin to
/// one. Raw values persist; `App` maps these to an `NSAppearance`, and the
/// terminal's light/dark theme pair follows the resulting effective appearance.
enum AppearanceMode: String, CaseIterable, Identifiable {
    case system
    case light
    case dark

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .system: return localized("System")
        case .light: return localized("Light")
        case .dark: return localized("Dark")
        }
    }
}

/// Where a group's sessions are listed. `.vertical`: under their group in the sidebar.
/// `.horizontal`: the sidebar lists only the groups — the loose sessions, each project — and
/// the selected group's sessions sit as tabs above the cards, as Safari's tab groups do. Each
/// list is on screen once either way. Raw values persist.
enum TabLayout: String, CaseIterable, Identifiable {
    case vertical
    case horizontal

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .vertical: return localized("Vertical")
        case .horizontal: return localized("Horizontal")
        }
    }
}

/// How panes, the sidebar, and dragged rows animate.
enum AnimationStyle: String, CaseIterable, Identifiable {
    case snappy
    case natural
    case off

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .snappy: return localized("Snappy")
        case .natural: return localized("Natural")
        case .off: return localized("Off")
        }
    }
}

/// The four live states an agent tab can report, each with its own notification
/// channels. Raw values persist in `settings.json`.
enum AgentNotificationState: String, CaseIterable, Identifiable, Codable, Hashable {
    case working
    case needsYou
    case error
    case done

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .working: return localized("Working")
        case .needsYou: return localized("Needs you")
        case .error: return localized("Error")
        case .done: return localized("Done")
        }
    }

    var description: String {
        switch self {
        case .working: return localized("An agent is actively running a turn.")
        case .needsYou: return localized("An agent stopped to ask for approval or input.")
        case .error: return localized("An agent run failed.")
        case .done: return localized("An agent finished its turn.")
        }
    }

    var symbolName: String {
        switch self {
        case .working: return "arrow.trianglehead.2.clockwise"
        case .needsYou: return "hand.raised"
        case .error: return "exclamationmark.triangle"
        case .done: return "checkmark.circle"
        }
    }
}

/// Which channels an agent state uses: sidebar/tab indicator, macOS banner,
/// Dock icon count, and system alert sound.
struct AgentNotificationChannels: Equatable, Hashable, Codable {
    var tabBadge: Bool
    var macOSNotification: Bool
    var dockBadge: Bool
    var sound: Bool

    static func defaults(for state: AgentNotificationState) -> AgentNotificationChannels {
        switch state {
        case .working:
            return AgentNotificationChannels(
                tabBadge: true, macOSNotification: false, dockBadge: false, sound: false)
        case .needsYou:
            return AgentNotificationChannels(
                tabBadge: true, macOSNotification: true, dockBadge: true, sound: true)
        case .error:
            return AgentNotificationChannels(
                tabBadge: true, macOSNotification: true, dockBadge: true, sound: true)
        case .done:
            return AgentNotificationChannels(
                tabBadge: true, macOSNotification: true, dockBadge: false, sound: true)
        }
    }

    var jsonObject: [String: Bool] {
        [
            "tabBadge": tabBadge,
            "macOSNotification": macOSNotification,
            "dockBadge": dockBadge,
            "sound": sound,
        ]
    }

    init(tabBadge: Bool, macOSNotification: Bool, dockBadge: Bool, sound: Bool) {
        self.tabBadge = tabBadge
        self.macOSNotification = macOSNotification
        self.dockBadge = dockBadge
        self.sound = sound
    }

    init(jsonObject: [String: Any], fallback: AgentNotificationChannels) {
        tabBadge = jsonObject["tabBadge"] as? Bool ?? fallback.tabBadge
        macOSNotification = jsonObject["macOSNotification"] as? Bool ?? fallback.macOSNotification
        dockBadge = jsonObject["dockBadge"] as? Bool ?? fallback.dockBadge
        sound = jsonObject["sound"] as? Bool ?? fallback.sound
    }
}

/// App-wide, persisted preferences. Plain values only — the translation into
/// libghostty configuration lives in `TermioStore`, so this type stays free of
/// terminal-core types and is trivial to read, test, and persist.
///
/// Backed by `UserDefaults`: every property writes through on change (`didSet`),
/// and `registerDefaults()` seeds the fallbacks so a fresh install reads sensible
/// values without special-casing "unset" everywhere. `objectWillChange` (from
/// `@Published`) is what `TermioStore` listens to in order to re-apply appearance
/// to already-open terminals.
@MainActor
final class AppSettings: ObservableObject {
    /// State and consent live here: the recent-project list, the last agent a
    /// chat used, and whether the session-control prompt has been answered.
    /// None of it is a preference a user
    /// would hand-edit or carry to another machine.
    private let defaults: UserDefaults
    /// Preferences live here, in `settings.json`. See `SettingsStore` for why the
    /// file holds only what the user actually chose.
    private let store: SettingsStore

    /// The keys `settings.json` owns — everything in `Key` except the state and
    /// consent above, plus `themeName`, which exists only to migrate pre-split
    /// installs into the light/dark pair.
    private static let fileManagedKeys: Set<String> = [
        Key.fontFamily, Key.fontSize, Key.fontThicken, Key.codeLineHeight,
        Key.characterSpacing, Key.ligatures, Key.fontStyles,
        Key.boldFace, Key.italicFace, Key.boldItalicFace, Key.fontFallbacks,
        Key.fontFace, Key.fontWeight, Key.terminalLineHeight, Key.characterSpacingUnit,
        Key.syntheticStyles, Key.improveContrast, Key.forceThemePalette, Key.displayP3,
        Key.cursorBlinkSpeed, Key.cursorBlinkInterval, Key.optionAsAlt,
        Key.smoothingStrength, Key.textBlending,
        Key.appearanceMode, Key.lightThemeName, Key.darkThemeName,
        Key.cursorStyle, Key.cursorBlink, Key.windowPadding,
        Key.backgroundOpacity, Key.backgroundBlur,
        Key.scrollbackMegabytes, Key.copyOnSelect, Key.terminalStartupCommand,
        Key.interfaceFontFamily, Key.interfaceFontSize, Key.interfaceRowPadding,
        Key.agentCommands, Key.devices,
        Key.bypassPermissionAgents, Key.agentArguments, Key.disabledAgents,
        Key.addedAgents, Key.agentOrder, Key.agentHooksEnabled,
        Key.sessionControlEnabled, Key.letAgentsNameTabs, Key.githubIntegrationEnabled,
        Key.notifyTaskCompletion, Key.notificationSound, Key.notificationStates,
        Key.analyticsEnabled,
        Key.tabLayout, Key.dimIgnoredFiles,
        Key.autobalanceSplits, Key.focusFollowsMouse,
        Key.highlightActivePane, Key.inactivePaneOpacity,
        Key.animationStyle,
        Key.diffSplitView,
    ]

    private enum Key {
        static let fontFamily = "appearance.fontFamily"
        static let fontSize = "appearance.fontSize"
        static let fontThicken = "appearance.fontThicken"
        static let characterSpacing = "appearance.characterSpacing"
        static let ligatures = "appearance.ligatures"
        static let fontStyles = "appearance.fontStyles"
        static let boldFace = "appearance.boldFace"
        static let italicFace = "appearance.italicFace"
        static let boldItalicFace = "appearance.boldItalicFace"
        static let fontFallbacks = "appearance.fontFallbacks"
        static let fontFace = "appearance.fontFace"
        static let fontWeight = "appearance.fontWeight"
        static let terminalLineHeight = "appearance.terminalLineHeight"
        static let characterSpacingUnit = "appearance.characterSpacingUnit"
        static let syntheticStyles = "appearance.syntheticStyles"
        static let improveContrast = "terminal.improveContrast"
        static let forceThemePalette = "terminal.forceThemePalette"
        static let displayP3 = "terminal.displayP3"
        static let cursorBlinkSpeed = "appearance.cursorBlinkSpeed"
        static let cursorBlinkInterval = "appearance.cursorBlinkInterval"
        static let optionAsAlt = "terminal.optionAsAlt"
        static let smoothingStrength = "appearance.smoothingStrength"
        static let textBlending = "appearance.textBlending"
        static let codeLineHeight = "appearance.codeLineHeight"
        static let appearanceMode = "appearance.mode"
        static let lightThemeName = "appearance.lightThemeName"
        static let darkThemeName = "appearance.darkThemeName"
        /// Legacy single-theme key, read once to migrate older installs into the
        /// split light/dark keys above.
        static let themeName = "appearance.themeName"
        /// Set once the Themes folder has been swept of the file copies the old
        /// theme store installed, so the upgrade pass runs exactly once (see
        /// `pruneRedundantThemeCopies`).
        static let catalogCopiesPruned = "appearance.catalogCopiesPruned"
        static let cursorStyle = "appearance.cursorStyle"
        static let cursorBlink = "appearance.cursorBlink"
        static let windowPadding = "appearance.windowPadding"
        static let backgroundOpacity = "appearance.backgroundOpacity"
        static let backgroundBlur = "appearance.backgroundBlur"
        static let scrollbackMegabytes = "terminal.scrollbackMegabytes"
        static let copyOnSelect = "terminal.copyOnSelect"
        static let terminalStartupCommand = "terminal.startupCommand"
        static let interfaceFontFamily = "interface.fontFamily"
        static let interfaceFontSize = "interface.fontSize"
        static let interfaceRowPadding = "interface.rowPadding"
        /// Legacy per-app command overrides, read once to migrate an existing
        /// install into `devices` — where a command path has the machine
        /// dimension it always needed.
        static let agentCommands = "agents.commandOverrides"
        /// The per-machine section. Nested rather than flat because its keys are
        /// machine identities, which are discovered, not enumerable up front.
        static let devices = "devices"
        static let bypassPermissionAgents = "agents.bypassPermissions"
        /// Extra arguments the user wants every session of an agent to start
        /// with, by `rawValue`. Flat rather than nested under `devices` because
        /// they describe the agent, not the box it runs on.
        static let agentArguments = "agents.arguments"
        static let disabledAgents = "agents.disabled"
        static let addedAgents = "agents.added"
        static let agentOrder = "agents.order"
        static let agentHooksEnabled = "agents.hooksEnabled"
        static let sessionControlEnabled = "agents.sessionControlEnabled"
        static let sessionControlPrompted = "agents.sessionControlPrompted"
        static let letAgentsNameTabs = "agents.nameTabs"
        static let githubIntegrationEnabled = "github.integrationEnabled"
        static let notifyTaskCompletion = "notifications.taskCompletion"
        static let notificationSound = "notifications.sound"
        static let notificationStates = "notifications.states"
        static let analyticsEnabled = "privacy.analyticsEnabled"
        static let dimIgnoredFiles = "files.dimIgnoredFiles"
        static let diffSplitView = "diff.splitView"
        static let tabLayout = "sidebar.tabLayout"
        static let autobalanceSplits = "panes.autobalanceSplits"
        static let focusFollowsMouse = "panes.focusFollowsMouse"
        static let highlightActivePane = "panes.highlightActive"
        static let inactivePaneOpacity = "panes.inactiveOpacity"
        static let animationStyle = "appearance.animationStyle"
        static let recentProjects = "welcome.recentProjects"
        static let setupFinished = "setup.finished"
        static let currentDevice = "devices.current"
        static let currentWorkspace = "workspaces.current"
    }

    // MARK: Appearance

    /// Extra `font-family` entries from the user's Ghostty config (everything after the primary
    /// face) — passed to the terminal as a fallback chain, so glyphs the chosen font lacks (CJK
    /// above all) resolve the same way they do in Ghostty itself. Empty without a Ghostty config.
    let ghosttyFontFallbacks: [String]
    /// True when a Ghostty config contributed defaults this launch — surfaces one hint line in
    /// Appearance so inherited values aren't a mystery.
    let inheritsGhosttyDefaults: Bool

    @Published var dimIgnoredFiles: Bool {
        didSet { store.set(dimIgnoredFiles, forKey: Key.dimIgnoredFiles) }
    }

    /// Whether a maximized diff shows its two columns side by side. A preference rather than
    /// per-diff state: the shape a reader wants a diff in is a habit, so it follows them from
    /// file to file and across launches. Only a maximized diff can honor it — a diff docked in
    /// the inspector has no width to split.
    @Published var diffSplitView: Bool {
        didSet { store.set(diffSplitView, forKey: Key.diffSplitView) }
    }

    /// Terminal font family. Defaults to "SF Mono" (the Apple system monospace,
    /// as used by Xcode/Terminal). Empty means "let libghostty pick its default
    /// monospace", so we never force a face the user doesn't have installed.
    @Published var fontFamily: String {
        didSet { store.set(fontFamily, forKey: Key.fontFamily) }
    }

    @Published var fontSize: Double {
        didSet { store.set(fontSize, forKey: Key.fontSize) }
    }

    /// Synthesizes a heavier weight by drawing glyphs slightly thicker — a small
    /// readability win on long agent transcripts.
    @Published var fontThicken: Bool {
        didSet { store.set(fontThicken, forKey: Key.fontThicken) }
    }

    /// Pixels added to every terminal cell's width (Ghostty's `adjust-cell-width`).
    @Published var characterSpacing: Int {
        didSet {
            // A typed value is not held to the stepper's range; a cell wider
            // than the renderer can address would trap it.
            let clamped = Self.clampedSpacing(characterSpacing)
            if clamped != characterSpacing { characterSpacing = clamped; return }
            store.set(characterSpacing, forKey: Key.characterSpacing)
        }
    }

    /// The widest range either unit's stepper offers.
    static func clampedSpacing(_ value: Int) -> Int { min(100, max(-50, value)) }

    @Published var ligatures: Bool {
        didSet { store.set(ligatures, forKey: Key.ligatures) }
    }

    /// Which of bold and italic the terminal draws in their own faces.
    @Published var fontStyles: FontStyleRendering {
        didSet { store.set(fontStyles.rawValue, forKey: Key.fontStyles) }
    }

    /// A style name of the terminal family for bold text; empty lets the system pick.
    @Published var boldFace: String {
        didSet { store.set(boldFace, forKey: Key.boldFace) }
    }

    @Published var italicFace: String {
        didSet { store.set(italicFace, forKey: Key.italicFace) }
    }

    @Published var boldItalicFace: String {
        didSet { store.set(boldItalicFace, forKey: Key.boldItalicFace) }
    }

    /// Families tried, in order, for characters the terminal font lacks. Ahead of
    /// the Ghostty config's own fallbacks, because they were chosen here.
    @Published var fontFallbacks: [String] {
        didSet { store.set(fontFallbacks, forKey: Key.fontFallbacks) }
    }

    /// A style name of the family for regular text ("Light", "Book"); empty is the family's own regular.
    @Published var fontFace: String {
        didSet { store.set(fontFace, forKey: Key.fontFace) }
    }

    /// The `wght` axis of a variable terminal font; 0 leaves the face's own weight.
    @Published var fontWeight: Double {
        didSet { store.set(fontWeight, forKey: Key.fontWeight) }
    }

    /// Percent added to or taken from the terminal's line height (Ghostty's `adjust-cell-height`).
    @Published var terminalLineHeight: Int {
        didSet { store.set(terminalLineHeight, forKey: Key.terminalLineHeight) }
    }

    @Published var characterSpacingUnit: SpacingUnit {
        didSet { store.set(characterSpacingUnit.rawValue, forKey: Key.characterSpacingUnit) }
    }

    /// Faux bold and italic for a family that has no such faces (`font-synthetic-style`).
    @Published var syntheticStyles: Bool {
        didSet { store.set(syntheticStyles, forKey: Key.syntheticStyles) }
    }

    /// Raises low-contrast text against its background (Ghostty's `minimum-contrast`).
    @Published var improveContrast: Bool {
        didSet { store.set(improveContrast, forKey: Key.improveContrast) }
    }

    /// Draws RGB and 256-color text in the nearest theme color.
    @Published var forceThemePalette: Bool {
        didSet { store.set(forceThemePalette, forKey: Key.forceThemePalette) }
    }

    /// Reads theme and program colors as Display P3 (`window-colorspace`).
    @Published var displayP3: Bool {
        didSet { store.set(displayP3, forKey: Key.displayP3) }
    }

    @Published var cursorBlinkSpeed: CursorBlinkSpeed {
        didSet {
            store.set(cursorBlinkSpeed.rawValue, forKey: Key.cursorBlinkSpeed)
            cursorBlink = cursorBlinkSpeed != .off
        }
    }

    /// Milliseconds per blink half when the speed is Custom.
    @Published var cursorBlinkInterval: Int {
        didSet { store.set(cursorBlinkInterval, forKey: Key.cursorBlinkInterval) }
    }

    /// How far Font smoothing thickens, 0 to 255 (`font-thicken-strength`).
    @Published var smoothingStrength: Int {
        didSet { store.set(smoothingStrength, forKey: Key.smoothingStrength) }
    }

    @Published var textBlending: TextBlending {
        didSet { store.set(textBlending.rawValue, forKey: Key.textBlending) }
    }

    @Published var optionAsAlt: OptionAsAlt {
        didSet { store.set(optionAsAlt.rawValue, forKey: Key.optionAsAlt) }
    }

    /// The contrast floor text is drawn with. Light themes always get it;
    /// Improve text contrast extends it to dark ones. It is the same 1.5, not
    /// a higher one: libghostty snaps failing text to black or white, so a
    /// higher floor blackens legible yellows (see `lightContrastFloor`).
    func minimumContrast(dark: Bool) -> Double {
        improveContrast || !dark ? TermioStore.lightContrastFloor : 1
    }

    /// The terminal's fallback chain after its primary: this app's list, then the
    /// Ghostty config's, each family once and never the primary itself.
    var terminalFontFallbacks: [String] {
        var seen: Set<String> = [fontFamily]
        return (fontFallbacks + ghosttyFontFallbacks).filter { seen.insert($0).inserted }
    }

    /// Line height for the file editor and diffs, as a multiple of the font size
    /// (VS Code's model). The terminal grid is ghostty's own and is unaffected.
    @Published var codeLineHeight: Double {
        didSet { store.set(codeLineHeight, forKey: Key.codeLineHeight) }
    }

    /// Whether termio follows the system appearance or pins itself to light or
    /// dark. `App` applies this as an `NSAppearance`; the terminal's light/dark
    /// theme pair then follows the resulting effective appearance.
    @Published var appearanceMode: AppearanceMode {
        didSet { store.set(appearanceMode.rawValue, forKey: Key.appearanceMode) }
    }

    /// Where a group's sessions are listed (see `TabLayout`).
    @Published var tabLayout: TabLayout {
        didSet { store.set(tabLayout.rawValue, forKey: Key.tabLayout) }
    }

    /// Whether opening or closing a split pane evens out the remaining panes in
    /// the same run. Dragged dividers stay pinned either way.
    @Published var autobalanceSplits: Bool {
        didSet { store.set(autobalanceSplits, forKey: Key.autobalanceSplits) }
    }

    /// Whether moving the pointer over a split pane focuses it without clicking.
    @Published var focusFollowsMouse: Bool {
        didSet { store.set(focusFollowsMouse, forKey: Key.focusFollowsMouse) }
    }

    /// Whether the focused pane in a split draws a stronger monochrome border.
    @Published var highlightActivePane: Bool {
        didSet { store.set(highlightActivePane, forKey: Key.highlightActivePane) }
    }

    /// Content opacity (0.3–1.0) applied to unfocused panes in a split.
    @Published var inactivePaneOpacity: Double {
        didSet {
            let clamped = Self.clampedInactivePaneOpacity(inactivePaneOpacity)
            if clamped != inactivePaneOpacity { inactivePaneOpacity = clamped; return }
            store.set(inactivePaneOpacity, forKey: Key.inactivePaneOpacity)
        }
    }

    static func clampedInactivePaneOpacity(_ value: Double) -> Double {
        min(1.0, max(0.3, value))
    }

    /// How panes, the sidebar, and dragged rows move. Mirrored onto `PaneMotion.style`.
    @Published var animationStyle: AnimationStyle {
        didSet {
            store.set(animationStyle.rawValue, forKey: Key.animationStyle)
            PaneMotion.style = animationStyle
        }
    }

    /// Folders the user has opened, most-recent first, so the welcome page's
    /// "Recent" column reopens with one click. Persisted as JSON so it survives the
    /// fully-empty state (every project closed), which is precisely when the welcome
    /// page needs it. Maintained by `noteRecentProject(name:path:)`, which dedups by
    /// path and caps the list; the store calls it whenever a project is opened.
    @Published var recentProjects: [RecentProject] {
        didSet {
            defaults.set(try? JSONEncoder().encode(recentProjects), forKey: Key.recentProjects)
        }
    }

    /// Whether the first-run walkthrough was finished or skipped. Only a launch with
    /// no saved state opens it unasked, and this stops that from repeating.
    @Published var setupFinished: Bool {
        didSet { defaults.set(setupFinished, forKey: Key.setupFinished) }
    }


    /// The device new terminals open on, held as the `~/.ssh/config` alias that
    /// reaches it — `nil` for this Mac. It is a route, not an identity: the stable
    /// one is the daemon's `host_id`, and only a handshake knows it, while this has
    /// to answer the instant a menu is built.
    ///
    /// State rather than a preference (it is a place, not a taste), so it lives in
    /// `defaults` and never reaches `settings.json`. An alias that no longer
    /// matches a known machine resolves back to this Mac — see `DeviceRoster`.
    /// Deliberately NOT `@Published`: nothing renders from it (the store holds the
    /// live copy), and every publish here wakes the store's settings observer,
    /// which restyles every open terminal surface and re-checks the agent hook
    /// files on disk. Paying that to write one string is what made moving between
    /// machines hitch.
    var currentDeviceAlias: String? {
        didSet { defaults.set(currentDeviceAlias, forKey: Key.currentDevice) }
    }

    /// The workspace the sidebar was showing when the app last closed. State, not
    /// a preference — the same reason `currentDeviceAlias` lives here. The state
    /// file carries the authoritative copy; this one covers the launch before the
    /// store has been built.
    /// Not `@Published`, for the reason `currentDeviceAlias` above is not.
    var currentWorkspaceID: UUID? {
        didSet { defaults.set(currentWorkspaceID?.uuidString, forKey: Key.currentWorkspace) }
    }

    /// The most a project can be opened is capped so the Recent column stays a
    /// short, scannable list rather than an ever-growing log.
    private static let recentProjectsLimit = 8

    /// Records `path` as the most recently opened project, moving it to the front
    /// (deduped by path) and trimming to `recentProjectsLimit`. A no-op mutation is
    /// avoided so an already-front project doesn't churn `UserDefaults`.
    func noteRecentProject(name: String, path: String) {
        var updated = recentProjects.filter { $0.path != path }
        updated.insert(RecentProject(name: name, path: path), at: 0)
        if updated.count > Self.recentProjectsLimit {
            updated.removeLast(updated.count - Self.recentProjectsLimit)
        }
        if updated != recentProjects { recentProjects = updated }
    }

    /// Name of the Ghostty bundled theme used while macOS is in light mode, or
    /// empty for termio's default light canvas. The terminal switches between this
    /// and `darkThemeName` automatically as the system appearance changes. Resolved
    /// against `GhosttyThemeCatalog` in `TermioStore`.
    @Published var lightThemeName: String {
        didSet { store.set(lightThemeName, forKey: Key.lightThemeName) }
    }

    /// Name of the Ghostty bundled theme used while macOS is in dark mode, or empty
    /// for termio's default dark canvas. Counterpart to `lightThemeName`.
    @Published var darkThemeName: String {
        didSet { store.set(darkThemeName, forKey: Key.darkThemeName) }
    }

    /// Cursor shape. The app-side `CursorStyle` keeps this type free of
    /// terminal-core types while staying type-safe end to end; it persists as its
    /// raw token and `TermioStore` maps it to libghostty.
    @Published var cursorStyle: CursorStyle {
        didSet { store.set(cursorStyle.rawValue, forKey: Key.cursorStyle) }
    }

    /// Whether the cursor blinks at all. Follows Blink speed; kept as its own
    /// key so the value older builds read stays true to it.
    @Published var cursorBlink: Bool {
        didSet { store.set(cursorBlink, forKey: Key.cursorBlink) }
    }

    /// Milliseconds per blink half, or nil when the cursor does not blink.
    var cursorBlinkMilliseconds: Int? {
        cursorBlinkSpeed.interval(custom: max(100, cursorBlinkInterval))
    }

    /// Inset (points) between the terminal grid and the window edge, applied on
    /// both axes. Comfort spacing so agent output doesn't run into the chrome.
    @Published var windowPadding: Int {
        didSet { store.set(windowPadding, forKey: Key.windowPadding) }
    }

    /// Terminal background alpha (0.2–1.0). Below 1.0 the window goes non-opaque
    /// so the desktop shows through; 1.0 keeps the normal solid look.
    @Published var backgroundOpacity: Double {
        didSet { store.set(backgroundOpacity, forKey: Key.backgroundOpacity) }
    }

    /// Blur radius applied behind a translucent background (0 = off). Only visible
    /// when `backgroundOpacity` is below 1.0.
    @Published var backgroundBlur: Int {
        didSet { store.set(backgroundBlur, forKey: Key.backgroundBlur) }
    }

    /// Whether the window and the surfaces in it must stay see-through. Opacity is the
    /// only input: blur softens what shows through a transparent background, so reading
    /// it here left a stored blur value holding the window transparent after opacity
    /// went back to full — with the Blur stepper disabled at that point, unfixable.
    var isBackgroundTranslucent: Bool { backgroundOpacity < 1.0 }

    // MARK: Terminal

    /// Scrollback buffer size in megabytes. Agents emit a lot of output, so the
    /// default history is generous; capped to keep memory bounded.
    @Published var scrollbackMegabytes: Int {
        didSet { store.set(scrollbackMegabytes, forKey: Key.scrollbackMegabytes) }
    }

    /// When on, selecting text copies it straight to the system clipboard.
    @Published var copyOnSelect: Bool {
        didSet { store.set(copyOnSelect, forKey: Key.copyOnSelect) }
    }

    /// Executable and arguments run in new local plain terminal tabs. Empty
    /// hands the tab back to the default login shell.
    @Published var terminalStartupCommand: String {
        didSet {
            let trimmed = terminalStartupCommand.trimmingCharacters(in: .whitespacesAndNewlines)
            store.set(trimmed.isEmpty ? nil : trimmed, forKey: Key.terminalStartupCommand)
        }
    }

    /// Trimmed startup command for new local plain terminal tabs, or `nil` for
    /// the default login shell.
    var resolvedTerminalStartupCommand: String? {
        let trimmed = terminalStartupCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    // MARK: Interface

    /// Font family for the app's own chrome (the project/session sidebar). Empty
    /// means the system UI font. Unlike the terminal font this need not be
    /// monospaced.
    @Published var interfaceFontFamily: String {
        didSet { store.set(interfaceFontFamily, forKey: Key.interfaceFontFamily) }
    }

    @Published var interfaceFontSize: Double {
        didSet { store.set(interfaceFontSize, forKey: Key.interfaceFontSize) }
    }

    /// Vertical padding (points) on each sidebar row — the VSCode-style density
    /// control, from compact to roomy.
    @Published var interfaceRowPadding: Double {
        didSet { store.set(interfaceRowPadding, forKey: Key.interfaceRowPadding) }
    }

    // MARK: Agents

    /// Authored per-machine values, by machine (`KnownDevice.settingsKey`).
    ///
    /// A command path is a fact about one box — `/opt/homebrew/bin/claude` names
    /// nothing on a Linux VPS — so it is keyed by machine rather than held once
    /// for the app, which is what the flat `agents.commandOverrides` this replaces
    /// got wrong. Edited only from a machine's pane (RFC D1: location in the UI is
    /// the scope).
    @Published var deviceSettings: DeviceSettingsSection {
        didSet { store.set(deviceSettings.jsonObject, forKey: Key.devices) }
    }

    /// Agents whose permission/approval prompts should be bypassed, by `rawValue`.
    /// The per-agent switch appends `AgentPreset.permissionBypassFlag` to the
    /// resolved command (see `command(for:)`). Opt-in and stored as the on-set so
    /// the default (nothing stored) means every agent keeps its prompts.
    @Published var bypassPermissionAgents: Set<String> {
        didSet { store.set(Array(bypassPermissionAgents), forKey: Key.bypassPermissionAgents) }
    }

    /// Extra arguments appended to an agent's command on every launch, by
    /// `rawValue` — `--model opus`, a project flag, the agent's own bypass flag
    /// when it has one termio does not know about. Held once for the app rather
    /// than per machine for the same reason the bypass switch is: how you want an
    /// agent to run is a standing decision about that agent, while a command path
    /// is a fact about a box (RFC §The model).
    @Published var agentArguments: [String: String] {
        didSet { store.set(agentArguments.isEmpty ? nil : agentArguments, forKey: Key.agentArguments) }
    }

    /// Agent presets hidden from the sidebar quick-add row, by `rawValue`. Stored
    /// as the disabled set so the default (nothing stored) means "all enabled".
    @Published var disabledAgents: Set<String> {
        didSet { store.set(Array(disabledAgents), forKey: Key.disabledAgents) }
    }

    /// Agents pinned to the Agents settings list even while switched off, by
    /// `rawValue`. A row on that list means added-or-enabled (`isAgentListed`); the
    /// rest wait behind its "Add Agent" menu. `setAgent` keeps any agent the user
    /// flips in here, so switching one off leaves its row in place — only
    /// `removeAgent` drops a row back into the menu.
    @Published var addedAgents: Set<String> {
        didSet { store.set(Array(addedAgents), forKey: Key.addedAgents) }
    }

    /// The user's own agent arrangement, as an ordered list of `rawValue`s — the
    /// runtime layer that overrides each manifest's default `order` (the VSCode
    /// model: shipped defaults, user settings on top). Empty until the user drags a
    /// row in Settings, in which case `orderedAgents` falls straight through to the
    /// catalog's default order. Ids absent from the list keep catalog order and sort
    /// after ranked ones; Terminal is always pinned first regardless (see
    /// `orderedAgents`).
    @Published var agentOrder: [String] {
        didSet { store.set(agentOrder, forKey: Key.agentOrder) }
    }

    /// When on, termio installs Claude Code hooks (into `~/.claude/settings.json`)
    /// that report each turn's lifecycle, so a running agent reads as `.working`
    /// and a tool-in-use can be named — precision the zero-config bell/OSC signals
    /// can't give. Opt-in, since it edits a file termio does not own; turning it
    /// off removes termio's entries again. The `TermioStore` watches this and
    /// installs/uninstalls to match.
    @Published var agentHooksEnabled: Bool {
        didSet { store.set(agentHooksEnabled, forKey: Key.agentHooksEnabled) }
    }

    /// When on, termio runs a local control socket the `termio tab` CLI talks
    /// to, letting one agent see and drive its sibling sessions in the same project
    /// (list / send a prompt / answer a menu / start / stop). Opt-in, since it lets
    /// an agent act on other sessions and writes a small awareness note into the
    /// user-level agent instruction files; turning it off removes that note. The
    /// `TermioStore` watches this and installs/uninstalls to match.
    @Published var sessionControlEnabled: Bool {
        didSet { store.set(sessionControlEnabled, forKey: Key.sessionControlEnabled) }
    }

    /// Whether the one-time "let your agents coordinate?" prompt has been shown, so
    /// it's offered exactly once per install and never nags. Not `@Published` — it's
    /// only read and set at launch, never bound to UI.
    var sessionControlPrompted: Bool {
        get { defaults.bool(forKey: Key.sessionControlPrompted) }
        set { defaults.set(newValue, forKey: Key.sessionControlPrompted) }
    }

    /// Whether agent tabs adopt the task title an agent reports (via OSC 0/2,
    /// `termio agent report --title`, or its first prompt). When off, agent tabs
    /// keep their default name unless renamed by the user.
    @Published var letAgentsNameTabs: Bool {
        didSet { store.set(letAgentsNameTabs, forKey: Key.letAgentsNameTabs) }
    }

    /// Gates the GitHub side of the app — today the inspector's Issues pane. The
    /// pane additionally only appears for projects whose origin remote points at
    /// github.com, so this switch is for opting out of GitHub entirely.
    @Published var githubIntegrationEnabled: Bool {
        didSet { store.set(githubIntegrationEnabled, forKey: Key.githubIntegrationEnabled) }
    }

    // MARK: Notifications

    /// Whether a settled agent turn — finished, or blocked waiting on your input —
    /// in a session you aren't looking at posts a native macOS notification.
    /// Clicking the notification focuses that session. The first notification is
    /// what triggers the standard macOS permission prompt (see
    /// `TaskNotificationCenter`).
    @Published var notifyOnTaskCompletion: Bool {
        didSet { store.set(notifyOnTaskCompletion, forKey: Key.notifyTaskCompletion) }
    }

    /// Whether those notifications also play the system alert sound.
    @Published var notificationSoundEnabled: Bool {
        didSet { store.set(notificationSoundEnabled, forKey: Key.notificationSound) }
    }

    /// Per-state channel overrides (`Working`, `Needs you`, `Error`, `Done`).
    /// Only states differing from defaults are written to `settings.json`.
    @Published var notificationStates: [AgentNotificationState: AgentNotificationChannels] {
        didSet {
            var encoded: [String: [String: Bool]] = [:]
            for state in AgentNotificationState.allCases {
                let value = notificationStates[state] ?? .defaults(for: state)
                if value != .defaults(for: state) {
                    encoded[state.rawValue] = value.jsonObject
                }
            }
            store.set(encoded.isEmpty ? nil : encoded, forKey: Key.notificationStates)
        }
    }

    func channels(for state: AgentNotificationState) -> AgentNotificationChannels {
        notificationStates[state] ?? .defaults(for: state)
    }

    func setChannels(_ channels: AgentNotificationChannels, for state: AgentNotificationState) {
        var updated = notificationStates
        updated[state] = channels
        if updated != notificationStates { notificationStates = updated }
    }

    func showsTabBadge(for state: AgentNotificationState) -> Bool {
        channels(for: state).tabBadge
    }

    func shouldPostNotification(for state: AgentNotificationState) -> Bool {
        notifyOnTaskCompletion && channels(for: state).macOSNotification
    }

    func countsInDockBadge(for state: AgentNotificationState) -> Bool {
        channels(for: state).dockBadge
    }

    func shouldPlaySound(for state: AgentNotificationState) -> Bool {
        notificationSoundEnabled && channels(for: state).sound
    }

    func notificationSummary(for state: AgentNotificationState) -> String {
        var active: [String] = []
        if showsTabBadge(for: state) { active.append(localized("Tab badge")) }
        if shouldPostNotification(for: state) { active.append(localized("Notification")) }
        if countsInDockBadge(for: state) { active.append(localized("Dock")) }
        if shouldPlaySound(for: state) { active.append(localized("Sound")) }
        return active.isEmpty ? localized("Off") : active.joined(separator: ", ")
    }

    // MARK: Privacy

    /// Whether termio reports one anonymous "active today" event per day, so the
    /// project can see how many installs are in use. `Analytics` is the whole of
    /// what that sends and when.
    @Published var analyticsEnabled: Bool {
        didSet { store.set(analyticsEnabled, forKey: Key.analyticsEnabled) }
    }

    /// The Ghostty config's contribution to the registration defaults — the middle layer of
    /// termio setting > Ghostty config > built-in default. Only names the bundled catalog
    /// resolves inherit; see `ThemeLibrary.catalogTheme(matching:)` for which those are.
    private static func ghosttyRegistrationOverrides(from ghostty: GhosttyUserConfig) -> [String: Any] {
        var overrides: [String: Any] = [:]
        if let family = ghostty.fontFamilies.first { overrides[Key.fontFamily] = family }
        if let size = ghostty.fontSize { overrides[Key.fontSize] = size }
        switch ghostty.themeSetting {
        case .bare(let name):
            // Ghostty applies a bare `theme = X` in both appearances, but termio wraps the
            // terminal in light/dark *chrome* — a dark theme inherited into the light slot
            // makes a half-dark window (light sidebar, dark canvas). A bare theme lands only
            // in the appearance it belongs to; the other slot keeps termio's own canvas.
            if let definition = ThemeLibrary.catalogTheme(matching: name) {
                overrides[definition.isDark ? Key.darkThemeName : Key.lightThemeName] = definition.name
            }
        case .split(let light, let dark):
            if let definition = ThemeLibrary.catalogTheme(matching: light) {
                overrides[Key.lightThemeName] = definition.name
            }
            if let definition = ThemeLibrary.catalogTheme(matching: dark) {
                overrides[Key.darkThemeName] = definition.name
            }
        case nil:
            break
        }
        return overrides
    }

    /// One-time upgrade: the old theme store installed a scheme by copying its file
    /// into the `Themes` folder. The library resolves those schemes without a file
    /// now, so an untouched copy is dead weight that would also freeze that theme
    /// at whatever palette it shipped with the day it was installed. Files the user
    /// has edited are left alone — see `removeRedundantCatalogCopies`.
    private func pruneRedundantThemeCopies() {
        guard !defaults.bool(forKey: Key.catalogCopiesPruned) else { return }
        let removed = ThemeLibrary.removeRedundantCatalogCopies()
        if removed > 0 {
            Log.app.info("removed \(removed, privacy: .public) redundant theme copies")
        }
        defaults.set(true, forKey: Key.catalogCopiesPruned)
    }

    init(defaults: UserDefaults = .standard, settingsStore: SettingsStore? = nil) {
        self.defaults = defaults
        self.store = settingsStore ?? SettingsStore(defaults: defaults)

        // One-time migration: older installs persisted a single `themeName` that
        // applied to both appearances. Seed the new split keys from it before the
        // registered "" defaults below mask whether they were ever set. Done as a
        // real write so the legacy value survives and later reads see it.
        if defaults.object(forKey: Key.lightThemeName) == nil,
           defaults.object(forKey: Key.darkThemeName) == nil,
           let legacyTheme = defaults.string(forKey: Key.themeName), !legacyTheme.isEmpty {
            defaults.set(legacyTheme, forKey: Key.lightThemeName)
            defaults.set(legacyTheme, forKey: Key.darkThemeName)
        }

        // Carry an existing install's own choices into `settings.json` before
        // anything below writes a shipped default into the same domain. The
        // persistent domain is exactly what the user picked, so a fresh install
        // has nothing to carry and gets no file until it changes something.
        self.store.migrateIfNeeded(managing: Self.fileManagedKeys)

        // First-run default: ship focused. Only Claude Code and Codex (plus the plain
        // Terminal) are enabled out of the box; the long tail of agents is hidden from
        // the new-session picker until the user opts in from Settings. Keyed on the
        // setting never having been written, so it's a one-time default that never
        // overrides a returning user's own choices.
        if defaults.object(forKey: Key.disabledAgents) == nil {
            let enabledByDefault: Set<String> = ["terminal", "claudeCode", "codex"]
            let hidden = AgentCatalog.shared.bundled.map(\.id).filter { !enabledByDefault.contains($0) }
            defaults.set(hidden, forKey: Key.disabledAgents)
        }

        var registered: [String: Any] = [
            Key.fontFamily: "SF Mono",
            Key.fontSize: 13.0,
            Key.fontThicken: false,
            Key.characterSpacing: 0,
            Key.ligatures: true,
            Key.fontStyles: FontStyleRendering.both.rawValue,
            Key.boldFace: "",
            Key.italicFace: "",
            Key.boldItalicFace: "",
            Key.fontFace: "",
            Key.fontWeight: 0.0,
            Key.terminalLineHeight: 0,
            Key.characterSpacingUnit: SpacingUnit.pixels.rawValue,
            Key.syntheticStyles: true,
            Key.improveContrast: false,
            Key.forceThemePalette: false,
            Key.displayP3: false,
            Key.cursorBlinkInterval: 600,
            Key.optionAsAlt: OptionAsAlt.off.rawValue,
            Key.smoothingStrength: 255,
            Key.textBlending: TextBlending.native.rawValue,
            Key.codeLineHeight: 1.5,
            Key.appearanceMode: "system",
            Key.lightThemeName: "",
            Key.darkThemeName: "",
            Key.cursorStyle: "block",
            Key.cursorBlink: true,
            Key.windowPadding: 8,
            Key.backgroundOpacity: 1.0,
            Key.backgroundBlur: 0,
            Key.scrollbackMegabytes: 10,
            Key.dimIgnoredFiles: true,
            Key.diffSplitView: false,
            Key.copyOnSelect: false,
            Key.terminalStartupCommand: "",
            Key.interfaceFontFamily: "",
            Key.interfaceFontSize: 13.0,
            Key.interfaceRowPadding: 2.0,
            Key.agentHooksEnabled: false,
            Key.sessionControlEnabled: false,
            Key.letAgentsNameTabs: true,
            // On by default: the pane is read-only and only appears for projects
            // with a GitHub remote, so there is nothing to opt into until then.
            Key.githubIntegrationEnabled: true,
            Key.tabLayout: "vertical",
            Key.autobalanceSplits: true,
            Key.focusFollowsMouse: false,
            Key.highlightActivePane: false,
            Key.inactivePaneOpacity: 0.7,
            Key.animationStyle: AnimationStyle.snappy.rawValue,
            // Notifications ship on (macOS's own permission prompt is the real
            // gate); the sound stays opt-in so a finishing agent is never noisy
            // by default.
            Key.notifyTaskCompletion: true,
            Key.notificationSound: false,
            // On by default. It is one event a day carrying no path, no content
            // and no identity, and the toggle beside it says exactly that — a
            // count nobody can opt into is a count that measures the wrong people.
            Key.analyticsEnabled: true,
        ]

        // Ghostty inheritance: a user's own Ghostty config upgrades the *defaults* only —
        // anything set in termio lives in the persistent domain and still wins, and without a
        // Ghostty install the built-ins above stand. Resolution order is therefore
        // termio setting > Ghostty config > built-in default, courtesy of UserDefaults'
        // registration-domain layering. Read once per launch.
        let ghostty = GhosttyUserConfig.load()
        inheritsGhosttyDefaults = !ghostty.isEmpty
        ghosttyFontFallbacks = Array(ghostty.fontFamilies.dropFirst())
        registered.merge(Self.ghosttyRegistrationOverrides(from: ghostty)) { _, ghosttyValue in
            ghosttyValue
        }

        defaults.register(defaults: registered)

        dimIgnoredFiles = store.bool(Key.dimIgnoredFiles)
        diffSplitView = store.bool(Key.diffSplitView)
        fontFamily = store.string(Key.fontFamily) ?? ""
        fontSize = store.double(Key.fontSize)
        fontThicken = store.bool(Key.fontThicken)
        characterSpacing = Self.clampedSpacing(store.integer(Key.characterSpacing))
        ligatures = store.bool(Key.ligatures)
        fontStyles = store.string(Key.fontStyles).flatMap(FontStyleRendering.init) ?? .both
        boldFace = store.string(Key.boldFace) ?? ""
        italicFace = store.string(Key.italicFace) ?? ""
        boldItalicFace = store.string(Key.boldItalicFace) ?? ""
        fontFallbacks = store.stringArray(Key.fontFallbacks) ?? []
        fontFace = store.string(Key.fontFace) ?? ""
        fontWeight = store.double(Key.fontWeight)
        terminalLineHeight = store.integer(Key.terminalLineHeight)
        characterSpacingUnit = store.string(Key.characterSpacingUnit).flatMap(SpacingUnit.init) ?? .pixels
        syntheticStyles = store.bool(Key.syntheticStyles)
        improveContrast = store.bool(Key.improveContrast)
        forceThemePalette = store.bool(Key.forceThemePalette)
        displayP3 = store.bool(Key.displayP3)
        cursorBlinkInterval = store.integer(Key.cursorBlinkInterval)
        optionAsAlt = store.string(Key.optionAsAlt).flatMap(OptionAsAlt.init) ?? .off
        smoothingStrength = store.integer(Key.smoothingStrength)
        textBlending = store.string(Key.textBlending).flatMap(TextBlending.init) ?? .native
        codeLineHeight = store.double(Key.codeLineHeight)
        appearanceMode = store.string(Key.appearanceMode).flatMap(AppearanceMode.init) ?? .system
        lightThemeName = store.string(Key.lightThemeName) ?? ""
        darkThemeName = store.string(Key.darkThemeName) ?? ""
        cursorStyle = store.string(Key.cursorStyle).flatMap(CursorStyle.init) ?? .block
        // The speed replaces the old switch; an install that turned blinking
        // off keeps it off. The switch is then derived from the speed, since
        // `didSet` does not run here and both renderers read the switch.
        let blinkSpeed = store.string(Key.cursorBlinkSpeed).flatMap(CursorBlinkSpeed.init)
            ?? (store.bool(Key.cursorBlink) ? .normal : .off)
        cursorBlinkSpeed = blinkSpeed
        cursorBlink = blinkSpeed != .off
        windowPadding = store.integer(Key.windowPadding)
        backgroundOpacity = store.double(Key.backgroundOpacity)
        backgroundBlur = store.integer(Key.backgroundBlur)
        scrollbackMegabytes = store.integer(Key.scrollbackMegabytes)
        copyOnSelect = store.bool(Key.copyOnSelect)
        terminalStartupCommand = store.string(Key.terminalStartupCommand) ?? ""
        interfaceFontFamily = store.string(Key.interfaceFontFamily) ?? ""
        interfaceFontSize = store.double(Key.interfaceFontSize)
        interfaceRowPadding = store.double(Key.interfaceRowPadding)
        deviceSettings = DeviceSettingsSection(jsonObject: store.object(Key.devices))
        bypassPermissionAgents = Set(store.stringArray(Key.bypassPermissionAgents) ?? [])
        agentArguments = store.stringDictionary(Key.agentArguments) ?? [:]
        disabledAgents = Set(store.stringArray(Key.disabledAgents) ?? [])
        addedAgents = Set(store.stringArray(Key.addedAgents) ?? [])
        agentOrder = store.stringArray(Key.agentOrder) ?? []
        agentHooksEnabled = store.bool(Key.agentHooksEnabled)
        sessionControlEnabled = store.bool(Key.sessionControlEnabled)
        letAgentsNameTabs = store.bool(Key.letAgentsNameTabs)
        githubIntegrationEnabled = store.bool(Key.githubIntegrationEnabled)
        notifyOnTaskCompletion = store.bool(Key.notifyTaskCompletion)
        notificationSoundEnabled = store.bool(Key.notificationSound)
        var loadedStates: [AgentNotificationState: AgentNotificationChannels] = [:]
        let rawStates = store.object(Key.notificationStates) ?? [:]
        for state in AgentNotificationState.allCases {
            let defaults = AgentNotificationChannels.defaults(for: state)
            if let dict = rawStates[state.rawValue] as? [String: Any] {
                loadedStates[state] = AgentNotificationChannels(jsonObject: dict, fallback: defaults)
            } else {
                loadedStates[state] = defaults
            }
        }
        notificationStates = loadedStates
        analyticsEnabled = store.bool(Key.analyticsEnabled)
        tabLayout = store.string(Key.tabLayout).flatMap(TabLayout.init) ?? .vertical
        autobalanceSplits = store.bool(Key.autobalanceSplits)
        focusFollowsMouse = store.bool(Key.focusFollowsMouse)
        highlightActivePane = store.bool(Key.highlightActivePane)
        inactivePaneOpacity = Self.clampedInactivePaneOpacity(store.double(Key.inactivePaneOpacity))
        animationStyle = store.string(Key.animationStyle).flatMap(AnimationStyle.init) ?? .snappy
        recentProjects = defaults.data(forKey: Key.recentProjects)
            .flatMap { try? JSONDecoder().decode([RecentProject].self, from: $0) } ?? []
        setupFinished = defaults.bool(forKey: Key.setupFinished)
        currentDeviceAlias = defaults.string(forKey: Key.currentDevice)
        currentWorkspaceID = defaults.string(forKey: Key.currentWorkspace).flatMap(UUID.init)

        PaneMotion.style = animationStyle
        pruneRedundantThemeCopies()
        migrateCommandOverridesToThisMac()
    }

    /// Moves an existing install's per-app command overrides onto **this Mac**,
    /// which is the only machine they could ever have described: they were typed
    /// while Settings meant this one, and the paths in them (`/opt/homebrew/…`)
    /// name this filesystem. Runs once — the legacy key is cleared as it is read,
    /// so a later Mac-side edit is never re-migrated over.
    private func migrateCommandOverridesToThisMac() {
        guard let legacy = store.stringDictionary(Key.agentCommands), !legacy.isEmpty else { return }
        var thisMac = deviceSettings[KnownDevice.thisMac.settingsKey]
        // Anything already authored per-machine wins: the user set it in the new
        // world, and a stale flat value must not overwrite it.
        thisMac.agentCommands = legacy.merging(thisMac.agentCommands ?? [:]) { _, authored in authored }
        deviceSettings[KnownDevice.thisMac.settingsKey] = thisMac
        store.set(nil, forKey: Key.agentCommands)
    }

    /// Effective command for an agent **on a machine**: the path authored for that
    /// machine if it's non-empty, otherwise the preset's built-in default (`nil`
    /// for a plain login shell), then the user's own arguments, then the
    /// permission-bypass flag when that switch is on. The flag is only added if it
    /// isn't already present anywhere in the line, so a user who typed it into the
    /// path or the arguments by hand doesn't get it twice.
    ///
    /// The path is per-machine and the other two are not: where a CLI lives is a
    /// fact about a box, while how you want the agent to run is a standing
    /// decision about that agent (RFC §The model).
    func command(for agent: AgentPreset, on device: KnownDevice = .thisMac) -> String? {
        let authored = commandPath(for: agent, on: device)
        let base = (authored?.isEmpty == false ? authored : agent.command)
        guard let base else { return nil }
        var command = base
        if let extra = arguments(for: agent) {
            command += " \(extra)"
        }
        guard bypassesPermissions(agent), let flag = agent.permissionBypassFlag,
              !command.contains(flag) else { return command }
        return "\(command) \(flag)"
    }

    /// What each listed agent launches with on `device`, by id: the path the
    /// user authored where they authored one, the manifest's default otherwise.
    ///
    /// Sent with every install and probe, because the daemon has to judge
    /// presence against the binary a session would really run. Settings lets a
    /// path be anywhere — an agent deliberately kept off `PATH` is the whole
    /// reason to type one — and judging it by the manifest's bare command
    /// answers "not here" for a CLI the app has just reported available.
    /// The **whole catalog**, not the user's list: the probe asks about every
    /// agent because coverage is a fact about the machine, and the daemon
    /// installs against its own catalog. Handing the install a smaller map than
    /// the probe used is how an unlisted agent with an authored path got probed
    /// as present and then skipped by the install that was told to cover it.
    func authoredCommands(on device: KnownDevice = .thisMac) -> [String: String] {
        var commands: [String: String] = [:]
        for agent in AgentPreset.codingAgents {
            guard let command = command(for: agent, on: device) else { continue }
            commands[agent.rawValue] = command
        }
        return commands
    }

    /// The arguments the user authored for this agent, or `nil` when they never
    /// set any — the same empty-means-unset rule the command path follows, which
    /// is what keeps a cleared field out of `settings.json`.
    func arguments(for agent: AgentPreset) -> String? {
        let authored = agentArguments[agent.rawValue]?.trimmingCharacters(in: .whitespaces)
        return authored?.isEmpty == false ? authored : nil
    }

    func setArguments(_ arguments: String?, for agent: AgentPreset) {
        let trimmed = arguments?.trimmingCharacters(in: .whitespaces)
        if let trimmed, !trimmed.isEmpty {
            agentArguments[agent.rawValue] = trimmed
        } else {
            agentArguments.removeValue(forKey: agent.rawValue)
        }
    }

    /// The command path the user authored for this agent on this machine, before
    /// any bypass flag — what the machine's pane edits. `nil` when they never set
    /// one, which is how the field shows the built-in default as its placeholder
    /// rather than pinning today's value as a choice.
    func commandPath(for agent: AgentPreset, on device: KnownDevice) -> String? {
        deviceSettings[device.settingsKey].agentCommands?[agent.rawValue]?
            .trimmingCharacters(in: .whitespaces)
    }

    func setCommandPath(_ path: String?, for agent: AgentPreset, on device: KnownDevice) {
        var machine = deviceSettings[device.settingsKey]
        var commands = machine.agentCommands ?? [:]
        let trimmed = path?.trimmingCharacters(in: .whitespaces)
        // An emptied field hands the agent back to its built-in default instead of
        // storing "" — the same rule `SettingsStore.set(nil:)` follows for a
        // cleared preference.
        if let trimmed, !trimmed.isEmpty {
            commands[agent.rawValue] = trimmed
        } else {
            commands.removeValue(forKey: agent.rawValue)
        }
        machine.agentCommands = commands.isEmpty ? nil : commands
        deviceSettings[device.settingsKey] = machine
    }

    func bypassesPermissions(_ agent: AgentPreset) -> Bool {
        bypassPermissionAgents.contains(agent.rawValue)
    }

    func setBypassPermissions(_ agent: AgentPreset, enabled: Bool) {
        if enabled {
            bypassPermissionAgents.insert(agent.rawValue)
        } else {
            bypassPermissionAgents.remove(agent.rawValue)
        }
    }

    func isAgentEnabled(_ agent: AgentPreset) -> Bool {
        !disabledAgents.contains(agent.rawValue)
    }

    func setAgent(_ agent: AgentPreset, enabled: Bool) {
        // Either flip pins the row: enabling implies one, and disabling must not
        // silently drop one — only `removeAgent` does that. Also catches agents
        // that were never explicitly added (enabled by default or by manifest).
        addedAgents.insert(agent.rawValue)
        if enabled {
            disabledAgents.remove(agent.rawValue)
        } else {
            disabledAgents.insert(agent.rawValue)
        }
    }

    /// Whether the agent occupies a row on the Agents settings tab: explicitly
    /// added, or enabled (a default-enabled agent has a row without ever being
    /// added, so enabled ⊆ listed holds by construction).
    func isAgentListed(_ agent: AgentPreset) -> Bool {
        addedAgents.contains(agent.rawValue) || isAgentEnabled(agent)
    }

    /// Puts the agent's row on the Agents settings list without enabling it —
    /// enabling is a separate, availability-gated step (see `AgentSettingsTab`).
    func addAgent(_ agent: AgentPreset) {
        addedAgents.insert(agent.rawValue)
    }

    /// Drops the agent's row from the settings list back into the "Add Agent"
    /// menu. Also disables it: an unlisted agent must not linger in the session
    /// pickers. Written directly (not via `setAgent`), which would re-pin the row.
    func removeAgent(_ agent: AgentPreset) {
        addedAgents.remove(agent.rawValue)
        disabledAgents.insert(agent.rawValue)
    }

    /// Applies the user's `agentOrder` on top of the catalog's default order. The
    /// single chokepoint every ordered surface goes through (the sidebar quick-add
    /// row, the command palette, the New-chat picker, the Settings list), so a drag
    /// in Settings moves the agent everywhere. Terminal is pinned first; ranked ids
    /// follow in the user's arrangement; anything the user hasn't placed keeps its
    /// incoming (catalog) order and sorts after the ranked block.
    func orderedAgents(_ agents: [AgentPreset]) -> [AgentPreset] {
        let rank = Dictionary(
            agentOrder.enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: { first, _ in first })
        func key(_ item: (offset: Int, element: AgentPreset)) -> (Int, Int) {
            if item.element.id == AgentPreset.terminal.id { return (-1, item.offset) }
            return (rank[item.element.id] ?? Int.max, item.offset)
        }
        return agents.enumerated().sorted { key($0) < key($1) }.map(\.element)
    }

    /// Records a new arrangement of the enabled (non-Terminal) agents after a drag.
    /// Every other id keeps its current relative order behind the enabled block, so
    /// the full ranking stays well-defined and a later enable slots in predictably.
    func setEnabledOrder(_ enabledIDs: [String]) {
        let rest = AgentPreset.allCases.map(\.id).filter { !enabledIDs.contains($0) }
        agentOrder = enabledIDs + rest
    }
}
