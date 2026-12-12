import AppKit
import Combine
import SwiftUI

/// The window has no toolbar. The traffic lights float over the content, and every control that
/// used to ride the toolbar band sits in a row belonging to what it acts on: the sidebar's
/// toggle, workspace, sort and `+` above the sidebar list, and each pane's own buttons — plus, on
/// the focused card, the inspector's panes — in its card header. All of them centre on the
/// traffic lights' line, so the top of the window reads as one row.
///
/// A toolbar band could not hold that row. It sits over the content and takes every click there,
/// so a card header under it was dead; and in fullscreen macOS 26 paints it as an opaque light band
/// over a dark terminal.
enum WindowChrome {
    /// The one margin: around the pane area, between two cards, and above each control row.
    /// One value, so the gap between cards is never wider than the gap at the window's edge.
    static let inset: CGFloat = 6

    /// A control row's height. Each row starts `inset` below the window's top edge, so every row
    /// — and the traffic lights, which `TrafficLights` moves onto it — centres on `rowCenter`.
    static let rowHeight: CGFloat = 32
    static var rowCenter: CGFloat { inset + rowHeight / 2 }

    /// The close button's leading edge: the same left margin the sidebar's rows use.
    static let trafficLightsLeading: CGFloat = 19

    /// Where the traffic lights end, in window coordinates. The span comes from the live window,
    /// since the spacing between the buttons is the system's to change. The start does not:
    /// AppKit puts the buttons back at its own x on a titlebar layout until `TrafficLights` moves
    /// them again, and a row reading that x jumps 12pt on every titlebar relayout.
    @MainActor
    static var trafficLightsEnd: CGFloat {
        guard let window = AppDelegate.mainWindow,
              let close = window.standardWindowButton(.closeButton),
              let zoom = window.standardWindowButton(.zoomButton)
        else { return 79 }
        return trafficLightsLeading + zoom.frame.maxX - close.frame.minX
    }

    /// The gap between the last traffic light and the first control after it. Wider than the
    /// lights' own spacing, so the toggle reads as the row's first control, not a fourth light.
    static let trafficLightsGap: CGFloat = 16

    /// The leading inset of a row whose column starts at `columnMinX` in the window: clear of the
    /// traffic lights while they are drawn, and a plain margin in fullscreen, where they only appear
    /// with the titlebar the pointer summons — and then over the content, not beside it.
    @MainActor
    static func leadingInset(isFullScreen: Bool, columnMinX: CGFloat) -> CGFloat {
        isFullScreen ? 10 : max(10, trafficLightsEnd + trafficLightsGap - columnMinX)
    }

    /// Where the window's own controls — the traffic lights and the navigator toggle — end, in
    /// window coordinates. Nothing else draws to the leading side of this on the top row.
    @MainActor
    static func controlsEnd(isFullScreen: Bool) -> CGFloat {
        leadingInset(isFullScreen: isFullScreen, columnMinX: 0) + ChromeGlyph.prominentFrame.width
    }
}

/// Where the sidebar's slide has things right now, published on every frame of it.
///
/// The traffic lights and the navigator toggle stand still while the column and the cards move
/// under them. Anything that has to keep clear of them is placed from this live geometry, never
/// from where the slide will end: a margin computed for the end position and eased over on its own
/// clock put the card's title under the traffic lights at the start of an expand, and slid the
/// sidebar's row under the toggle on a collapse.
@MainActor
final class NavigatorGeometry: ObservableObject {
    /// The pane area's leading edge in window coordinates: past the column while the sidebar is
    /// open, 0 once it is gone. Unknown until the pane is first laid out, which reads as far away.
    @Published var paneMinX: CGFloat = .greatestFiniteMagnitude
    /// Where `paneMinX` starts and ends while the navigator toggle's slide runs; `nil` at rest.
    @Published var slide: Slide?

    struct Slide {
        let from: CGFloat
        let to: CGFloat
    }
}

/// Moves the traffic lights onto the control rows' line. Without a toolbar AppKit centres them in
/// a 32pt strip at the window's top edge, which puts them half a row above the sidebar panel's
/// first row. AppKit redoes its layout on resize, key changes and fullscreen, so each button's own
/// frame change re-applies the placement, and the window delegate re-applies it on a resize.
@MainActor
final class TrafficLights {
    private weak var window: NSWindow?
    // Held for the window's lifetime; the blocks hold `self` weakly. A window that closes
    // for good removes them (`stop`).
    private var observers: [NSObjectProtocol] = []
    private var isPlacing = false
    private var placeScheduled = false

    init(window: NSWindow) {
        self.window = window
        for type in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            guard let button = window.standardWindowButton(type) else { continue }
            button.postsFrameChangedNotifications = true
            observers.append(NotificationCenter.default.addObserver(
                forName: NSView.frameDidChangeNotification, object: button, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.schedulePlace() }
            })
        }
        // The titlebar is laid out after the window first shows.
        DispatchQueue.main.async { [weak self] in self?.place() }
    }

    func stop() {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
    }

    /// A frame change from AppKit re-places on the next turn, once however many arrive. Placing
    /// from inside the notification recursed: moving a button posts the same notification, and
    /// AppKit moving it back during that call posted another, until the stack ran out.
    private func schedulePlace() {
        guard !placeScheduled, !isPlacing else { return }
        placeScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.placeScheduled = false
            self.place()
        }
    }

    /// Idempotent: a frame already in place is left alone, and a call made while placing is
    /// ignored, so the notifications its own moves post cannot loop. Fullscreen is left to AppKit, which shows the buttons only in the titlebar the
    /// pointer summons.
    ///
    /// The buttons are moved down by growing the titlebar container rather than by moving them
    /// inside it: AppKit re-places them on every layout at a fixed distance above the container's
    /// bottom edge, so a taller container is the one placement it keeps. Electron's
    /// `trafficLightPosition` does the same.
    func place() {
        guard !isPlacing else { return }
        isPlacing = true
        defer { isPlacing = false }
        guard let window, !window.styleMask.contains(.fullScreen),
              let close = window.standardWindowButton(.closeButton),
              let mini = window.standardWindowButton(.miniaturizeButton),
              let zoom = window.standardWindowButton(.zoomButton),
              let container = close.superview?.superview,
              let frameView = container.superview
        else { return }
        // The buttons' distance above the container's bottom edge is AppKit's; the container's
        // height is what puts their centre on `rowCenter`.
        let height = WindowChrome.rowCenter + close.frame.minY + close.frame.height / 2
        let containerFrame = NSRect(x: container.frame.minX,
                                    y: frameView.isFlipped ? 0 : frameView.bounds.height - height,
                                    width: container.frame.width, height: height)
        if container.frame != containerFrame { container.frame = containerFrame }
        let spacing = mini.frame.minX - close.frame.minX
        guard spacing > 0 else { return }
        for (index, button) in [close, mini, zoom].enumerated() {
            let x = WindowChrome.trafficLightsLeading + CGFloat(index) * spacing
            if button.frame.minX != x { button.setFrameOrigin(NSPoint(x: x, y: button.frame.minY)) }
        }
    }
}

/// One size for every clickable glyph in the window's top row and the cards' headers: the same
/// icon family (SF Symbols), the same glyph size, the same hit area and hover chip. Mixed sizes
/// read as mixed importance, and two families side by side never share an optical weight.
enum ChromeGlyph {
    /// Sized against the traffic lights beside the first of them: a Hugeicons glyph draws
    /// lighter than its point size, so at 13 the row read small next to the 14pt buttons.
    static let size: CGFloat = 15
    static let frame = CGSize(width: 24, height: 22)
    /// The app's core actions — the sidebar toggle, sort, `+` — a step larger than the per-card
    /// and per-panel controls.
    static let prominentSize: CGFloat = 17
    static let prominentFrame = CGSize(width: 28, height: 28)

    /// SF Symbols are optically balanced against each other, so every glyph takes the same size.
    static func size(for icon: HugeIcon, base: CGFloat = size) -> CGFloat {
        base
    }

    /// The stroke an icon drawn at `base` carries. Passed with every optically scaled glyph: the
    /// glyph's stroke otherwise follows its point size, so the scale that evens a ✕ or a `+` with
    /// its neighbours' size also drew its lines thinner than theirs.
    static func lineWidth(base: CGFloat = size) -> CGFloat {
        max(1.1, base * 1.5 / 24)
    }
    /// The sidebar's own symbols — a section header's ＋ and fold chevron, the footer's filter,
    /// new-section and host buttons — at one size, a step above the 13pt rows.
    static let sidebarSymbolSize: CGFloat = 14
}

/// The glass of whatever is "this one": the selected tab, a selected session row, the row in your
/// hand and the row a drag is held over. A face a step lighter than the ground, a hairline, and
/// `GlassRim`. Light draws Rex's tab-selection lift instead: a 1pt ink edge at Rex's
/// `border-strong` contrast and a soft 1.5pt drop, with no rim. A light ground is the terminal
/// background, often white, and a white face has nothing to stand off; the rim's white stroke
/// lay over the edge and washed it out.
struct SelectionGlass<S: InsettableShape>: View {
    let shape: S
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        if colorScheme == .dark {
            shape.fill(Color.white.opacity(0.09))
                .overlay(shape.strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5))
                .overlay(GlassRim(shape: shape))
        } else {
            shape.fill(Color.white.opacity(0.55))
                .shadow(color: .black.opacity(0.1), radius: 1.75, y: 1.5)
                .overlay(shape.strokeBorder(Color.black.opacity(0.14), lineWidth: 1))
        }
    }
}

/// Liquid Glass's specular edge, drawn by hand for a fill that is not system glass: a sheen down
/// the face and a rim lit from the top leading corner, with a weaker reflection at the bottom
/// trailing one.
struct GlassRim<S: InsettableShape>: View {
    let shape: S

    var body: some View {
        ZStack {
            shape.fill(LinearGradient(colors: [.white.opacity(0.07), .clear],
                                      startPoint: .top, endPoint: .bottom))
            shape.strokeBorder(
                LinearGradient(
                    stops: [
                        .init(color: .white.opacity(0.38), location: 0),
                        .init(color: .white.opacity(0.03), location: 0.5),
                        .init(color: .white.opacity(0.16), location: 1),
                    ],
                    startPoint: .topLeading, endPoint: .bottomTrailing),
                lineWidth: 1)
        }
    }
}

/// A close button's hover cue, as Safari gives the ✕ on a tab: a faint disc behind the glyph while
/// the pointer is on it, in the row's own ink rather than an accent, painted the frame the pointer
/// arrives. Shared by the sidebar's rows and the horizontal tabs so the two read as one control.
struct CloseHoverChip: View {
    let isHovering: Bool
    var ink: Color = .primary
    var diameter: CGFloat = 20

    /// A circle, as Chrome and Arc give the ✕: the glyph is symmetric every way, so a round chip
    /// sits on it evenly where a rounded square reads as a box around it.
    var body: some View {
        Circle()
            .fill(ink.opacity(isHovering ? 0.1 : 0))
            .frame(width: diameter, height: diameter)
    }
}

/// A card header button drawn the way Rex draws its pane controls: an SF Symbol at the
/// regular weight, centered in the same frame and hover chip as `ChromeIconButton`, so a
/// row of them sits on one baseline and one pitch.
struct ChromeSymbolButton: View {
    let systemName: String
    let help: String
    var isOn = false
    let action: () -> Void
    @State private var isHovering = false
    @Environment(\.controlActiveState) private var controlActive

    static let pointSize: CGFloat = 13

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: Self.pointSize, weight: .regular))
                .foregroundStyle(color)
                .frame(width: ChromeGlyph.frame.width, height: ChromeGlyph.frame.height)
                .contentShape(Rectangle())
                .background(ChromeHoverChip(isHovering: isHovering, isOn: isOn))
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
        .accessibilityAddTraits(isOn ? .isSelected : [])
        .onHover { isHovering = $0 }
    }

    private var color: Color {
        if controlActive == .inactive { return Color(nsColor: .disabledControlTextColor) }
        return isOn || isHovering ? .primary : .secondary
    }
}

/// A borderless glyph button with a neutral chip under the pointer. The chip paints the frame the
/// pointer arrives, with no fade.
struct ChromeIconButton: View {
    let icon: HugeIcon
    let help: String
    var isOn = false
    var prominence: Prominence = .plain
    /// An SF Symbol drawn in place of `icon`, for a control that wears the exact symbol Rex
    /// gives it and no `HugeIcon` names.
    var symbol: String? = nil
    /// The point size `symbol` draws at, when not the prominence's own.
    var symbolSize: CGFloat? = nil
    let action: () -> Void
    @State private var isHovering = false
    @Environment(\.controlActiveState) private var controlActive

    /// How a button sits in the chrome.
    enum Prominence {
        /// A per-card or per-panel control: the small glyph, a hover chip.
        case plain
        /// A core action: the larger glyph, grey at rest as Rex draws it, with the same hover chip.
        case glass
    }

    private var prominent: Bool { prominence != .plain }

    var body: some View {
        Button(action: action) {
            let frame = prominent ? ChromeGlyph.prominentFrame : ChromeGlyph.frame
            let base = prominent ? ChromeGlyph.prominentSize : ChromeGlyph.size
            let glyph = Group {
                if let symbol {
                    // The same 0.8 of the box a `HugeIcon` drawn as its SF Symbol takes.
                    SymbolGlyph(name: symbol, size: symbolSize ?? base * 0.8, color: color)
                } else {
                    HugeIconView(icon: icon,
                                 size: ChromeGlyph.size(for: icon, base: base),
                                 color: color,
                                 lineWidthOverride: ChromeGlyph.lineWidth(base: base))
                }
            }
                .frame(width: frame.width, height: frame.height)
                .contentShape(Rectangle())
            glyph.background(ChromeHoverChip(isHovering: isHovering, isOn: isOn))
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
        .accessibilityAddTraits(isOn ? .isSelected : [])
        .onHover { isHovering = $0 }
    }

    private var color: Color {
        if controlActive == .inactive { return Color(nsColor: .disabledControlTextColor) }
        return isOn || isHovering ? .primary : .secondary
    }
}

/// An SF Symbol by name. `globe.badge.plus` and `apple.terminal.badge.plus`, which macOS does not
/// ship, are built from their base symbol and the system's plus badge, placed where `rectangle.stack.badge.plus` has it, so
/// the two sit side by side as one family.
struct SymbolGlyph: View {
    static let globeBadgePlus = "globe.badge.plus"
    static let terminalBadgePlus = "apple.terminal.badge.plus"
    private static let composed = [globeBadgePlus: "globe", terminalBadgePlus: "apple.terminal"]
    let name: String
    let size: CGFloat
    let color: Color

    var body: some View {
        if let base = Self.composed[name] {
            let badge = size * 0.6
            // The ring cut out of the base symbol around the badge, as SF cuts it.
            let cut = badge + size * 0.13
            let shift = cut * 0.18
            Image(systemName: base)
                .font(.system(size: size))
                .foregroundStyle(color)
                .mask {
                    ZStack(alignment: .bottomLeading) {
                        Rectangle()
                        Circle().frame(width: cut, height: cut)
                            .offset(x: -shift, y: shift)
                            .blendMode(.destinationOut)
                    }
                    .compositingGroup()
                }
                .overlay(alignment: .bottomLeading) {
                    Image(systemName: "plus.circle.fill")
                        .font(.system(size: badge))
                        .foregroundStyle(color)
                        .offset(x: -shift + (cut - badge) / 2, y: shift - (cut - badge) / 2)
                }
                // Decoration, as every glyph here: its control carries the label.
                .accessibilityHidden(true)
        } else {
            Image(systemName: name)
                .font(.system(size: size))
                .foregroundStyle(color)
                .accessibilityHidden(true)
        }
    }
}

/// The hover chip under a chrome glyph; an `isOn` control keeps it.
struct ChromeHoverChip: View {
    let isHovering: Bool
    var isOn = false

    /// A circle as wide as the frame is tall, as Rex draws it: a capsule in a frame wider than
    /// tall reads as an oval.
    var body: some View {
        Circle().fill(Color.primary.opacity(isOn ? 0.12 : isHovering ? 0.1 : 0))
    }
}

/// A chrome glyph that pops an `NSMenu` below itself. A real `NSMenu` rather than a SwiftUI
/// `Menu`, because the `+` menu is reshaped by its delegate on every open (a second machine grows
/// the terminal row into a device submenu), and only an `NSMenu` runs that.
struct ChromeMenuButton: View {
    let icon: HugeIcon
    let help: String
    var prominence: ChromeIconButton.Prominence = .glass
    var symbol: String? = nil
    var symbolSize: CGFloat? = nil
    let makeMenu: @MainActor () -> NSMenu
    @State private var anchor = MenuAnchor()

    var body: some View {
        ChromeIconButton(icon: icon, help: help, prominence: prominence, symbol: symbol, symbolSize: symbolSize) {
            guard let view = anchor.view else { return }
            makeMenu().popUp(positioning: nil, at: NSPoint(x: 0, y: view.bounds.height + 4), in: view)
        }
        .background(MenuAnchorView(anchor: anchor))
    }
}

/// The sidebar's own controls, in the titlebar strip above its list: the navigator toggle beside
/// the traffic lights, the machine switcher, then `+` at the
/// trailing edge.
struct SidebarControlRow: View {
    @EnvironmentObject var window: WindowContext
    @EnvironmentObject var store: TermioStore

    var body: some View {
        HStack(spacing: 2) {
            NavigatorToggleButton.slot
            // Shown with one machine too: its menu is where a second one is added.
            SidebarHostSwitcher()
                .padding(.leading, 4)
            Spacer(minLength: 4)
            // As in Rex: a new terminal in the session you are in — its project, its
            // directory, its machine — the same verb as ⌘T. The other ways in — a
            // chat, an SSH host, a project — are in the File menu and the host bar.
            ChromeIconButton(icon: .add, help: localized("New Terminal Here"), prominence: .glass) {
                (NSApp.delegate as? AppDelegate)?.newTerminalHere(nil)
            }
        }
        .padding(.leading, WindowChrome.leadingInset(isFullScreen: window.isFullScreen,
                                                     columnMinX: 0))
        .padding(.trailing, 8)
        .frame(height: WindowChrome.rowHeight)
        .background(WindowDragArea())
        // Flush with the window's top edge, like the inspector.
        .padding(.top, WindowChrome.inset)
    }
}

/// Shows or hides the navigator. Drawn once, by `NavigatorToggleOverlay`, beside the traffic lights.
struct NavigatorToggleButton: View {
    var body: some View {
        ChromeIconButton(icon: .sidebarLeft, help: localized("Hide or show the navigator"), prominence: .glass) {
            NSApp.sendAction(#selector(AppDelegate.toggleNavigator(_:)), to: nil, from: nil)
        }
    }

    /// The room a row beside the traffic lights keeps for the toggle, which floats over it.
    static var slot: some View {
        Color.clear.frame(width: ChromeGlyph.prominentFrame.width, height: ChromeGlyph.prominentFrame.height)
    }
}

/// Holds the navigator toggle still while the sidebar slides. The toggle belongs to the window, not
/// to the sidebar's row or the top-left card: when either row carried it, collapsing slid the
/// sidebar's copy away with the column and the card's copy appeared beside the traffic lights, so
/// the button jumped. Rex keeps a single toggle on its window container the same way. The rows
/// that pass under it keep an empty `NavigatorToggleButton.slot` instead.
@MainActor
final class NavigatorToggleOverlay {
    private let host: NSHostingView<AnyView>
    private let leading: NSLayoutConstraint
    // Held for the window's lifetime, which is the app's.
    private var observers: Set<AnyCancellable> = []

    init(over container: NSView, store: TermioStore, context: WindowContext) {
        // Its own hosting root, so it needs the theme's ink handed to it here.
        let host = NSHostingView(rootView: AnyView(NavigatorToggleButton().chromeInk(store.settings)))
        host.sizingOptions = []
        // The host sits inside the titlebar strip, and SwiftUI otherwise insets its content by the
        // titlebar's safe area: the glyph drew below the traffic lights' line, by however tall
        // AppKit had laid the titlebar out at that moment.
        host.safeAreaRegions = []
        host.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(host, positioned: .above, relativeTo: nil)
        let size = ChromeGlyph.prominentFrame
        leading = host.leadingAnchor.constraint(equalTo: container.leadingAnchor)
        NSLayoutConstraint.activate([
            leading,
            host.topAnchor.constraint(equalTo: container.topAnchor,
                                      constant: WindowChrome.rowCenter - size.height / 2),
            host.widthAnchor.constraint(equalToConstant: size.width),
            host.heightAnchor.constraint(equalToConstant: size.height),
        ])
        self.host = host
        // `@Published` sends before the store changes, so each sink takes the new value it is
        // handed rather than reading the store back.
        context.$isFullScreen
            .sink { [weak self] isFullScreen in self?.place(isFullScreen: isFullScreen) }
            .store(in: &observers)
        // A maximized detail fills the window and has no slot for the toggle — unless the
        // sidebar has been brought back over it, whose row keeps one. Only the active window
        // holds the detail.
        store.$inspectorMaximized.combineLatest(context.$sidebarVisible, context.$isActive)
            .sink { [weak host] maximized, sidebarVisible, isActive in
                host?.isHidden = isActive && maximized && !sidebarVisible
            }
            .store(in: &observers)
        // The traffic lights take their place after the window first shows (`TrafficLights`).
        DispatchQueue.main.async { [weak self, weak context] in
            guard let context else { return }
            self?.place(isFullScreen: context.isFullScreen)
        }
    }

    /// Follows the traffic lights, which `TrafficLights` moves after the window first shows and
    /// again whenever AppKit lays them out anew: placed only once, the toggle read their position
    /// from before the first move and sat too far left of the slot the rows keep for it.
    func follow(_ window: NSWindow, context: WindowContext) {
        guard let zoom = window.standardWindowButton(.zoomButton) else { return }
        zoom.postsFrameChangedNotifications = true
        NotificationCenter.default.publisher(for: NSView.frameDidChangeNotification, object: zoom)
            .receive(on: RunLoop.main)
            .sink { [weak self, weak context] _ in
                guard let context else { return }
                self?.place(isFullScreen: context.isFullScreen)
            }
            .store(in: &observers)
    }

    private func place(isFullScreen: Bool) {
        leading.constant = WindowChrome.leadingInset(isFullScreen: isFullScreen, columnMinX: 0)
    }
}

/// One backdrop behind the whole window: one fixed color under the sidebar, the gaps between the
/// cards and the window's edges alike — the theme's panel color (`panelBackgroundColor`). Only
/// the cards paint a surface of their own, so every section sits on the same ground.
///
/// A plain color, not a vibrancy material: a material follows the window's key state, so the
/// whole ground flipped between the wallpaper-tinted material and flat grey whenever Settings or
/// a sheet took key — and its tint came from the wallpaper rather than the theme.
final class WindowBackdrop: NSView {
    static func install(under container: NSView) -> WindowBackdrop {
        let backdrop = WindowBackdrop(frame: container.bounds)
        backdrop.wantsLayer = true
        backdrop.autoresizingMask = [.width, .height]
        container.addSubview(backdrop, positioned: .below, relativeTo: nil)
        return backdrop
    }

    /// `color` must be already resolved for the window's appearance: a layer keeps the
    /// `CGColor` it was handed and never re-resolves it.
    func paint(_ color: NSColor) {
        layer?.backgroundColor = color.cgColor
    }
}

/// The window's split controller, with a divider that is easy to grab. The divider is a 1pt line
/// that draws nothing (see `SeamlessSplitView`), and AppKit's grab area for a thin divider is
/// barely wider than that. It reaches into the gap beside the cards instead, which is empty
/// ground anyway.
final class CardsSplitViewController: NSSplitViewController {
    override func splitView(_ splitView: NSSplitView, effectiveRect proposedEffectiveRect: NSRect,
                            forDrawnRect drawnRect: NSRect, ofDividerAt dividerIndex: Int) -> NSRect {
        let rect = super.splitView(splitView, effectiveRect: proposedEffectiveRect,
                                   forDrawnRect: drawnRect, ofDividerAt: dividerIndex)
        return rect.insetBy(dx: -WindowChrome.inset, dy: 0)
    }

    /// No divider beside a collapsed sidebar. It is the gap between the sidebar and the cards, so
    /// with the sidebar gone it would stand alone at the window's edge, beside the cards' own
    /// margin — twice the gap every other edge has.
    override func splitView(_ splitView: NSSplitView, shouldHideDividerAt dividerIndex: Int) -> Bool {
        if dividerIndex == 0, splitViewItems.first?.isCollapsed == true { return true }
        return super.splitView(splitView, shouldHideDividerAt: dividerIndex)
    }
}

/// The window's split view. Its one divider is the gap between the sidebar and the cards, as
/// wide as every other gap, and draws nothing: not at rest, not on hover, not while dragging.
final class SeamlessSplitView: NSSplitView {
    override var dividerThickness: CGFloat { WindowChrome.inset }

    override func drawDivider(in rect: NSRect) {}
}

/// Which way a divider's line runs. `.vertical`: top to bottom, between side-by-side panes.
enum SashAxis { case vertical, horizontal }

/// A divider's hit area, cursor and drag, in AppKit. The resize cursor is a cursor rect, which
/// nothing else in the window can overwrite while the pointer is inside it, and the drag re-sets
/// it on every move. A SwiftUI `onHover` push lost to the terminal and to SwiftUI itself, which
/// reset the cursor on every mouse move — the arrow flickered back on hover and mid-drag, once the
/// pointer ran ahead of the divider onto the terminal and the hover reported itself over.
///
/// `onChange` gets the distance along the drag axis since mouse-down: rightward for a vertical
/// divider, downward for a horizontal one.
struct SashHandle: NSViewRepresentable {
    let axis: SashAxis
    var onBegin: () -> Void = {}
    let onChange: (CGFloat) -> Void
    var onEnd: () -> Void = {}
    var onDoubleClick: (() -> Void)?

    func makeNSView(context: Context) -> HandleView { HandleView() }

    func updateNSView(_ view: HandleView, context: Context) {
        if view.axis != axis {
            view.axis = axis
            view.window?.invalidateCursorRects(for: view)
        }
        view.onBegin = onBegin
        view.onChange = onChange
        view.onEnd = onEnd
        view.onDoubleClick = onDoubleClick
    }

    final class HandleView: NSView {
        var axis: SashAxis = .vertical
        var onBegin: () -> Void = {}
        var onChange: (CGFloat) -> Void = { _ in }
        var onEnd: () -> Void = {}
        var onDoubleClick: (() -> Void)?
        private var dragStart: NSPoint?

        private var cursor: NSCursor { axis == .vertical ? .resizeLeftRight : .resizeUpDown }

        override var mouseDownCanMoveWindow: Bool { false }

        override func resetCursorRects() {
            addCursorRect(bounds, cursor: cursor)
        }

        override func mouseDown(with event: NSEvent) {
            if event.clickCount == 2, let onDoubleClick {
                onDoubleClick()
                return
            }
            dragStart = event.locationInWindow
            cursor.set()
            onBegin()
        }

        override func mouseDragged(with event: NSEvent) {
            guard let start = dragStart else { return }
            cursor.set()
            let point = event.locationInWindow
            // Window coordinates run bottom-up; a horizontal divider dragged down is positive.
            onChange(axis == .vertical ? point.x - start.x : start.y - point.y)
        }

        override func mouseUp(with event: NSEvent) {
            guard dragStart != nil else { return }
            dragStart = nil
            onEnd()
        }
    }
}

/// Moves the window from a stretch of chrome nothing else claims — a card header's empty run, the
/// sidebar's control row — the way a titlebar does: drag to move, double-click to zoom. The
/// window itself is not movable by its background, since that also claimed presses meant for the
/// SwiftUI dividers and started a window drag instead of a resize.
struct WindowDragArea: NSViewRepresentable {
    /// Whether the pointer is over the area, from a tracking area. SwiftUI's `onHover` never
    /// fires over a pane card's header, so the header asks this view instead.
    var onHover: ((Bool) -> Void)?
    /// The right-click menu, built when it pops. A pane card's header opens its session's.
    var menu: (@MainActor () -> NSMenu)?
    /// The pointer over the area. A pane card's title takes the move cursor: it drags the card.
    var cursor: NSCursor?

    func makeNSView(context: Context) -> NSView {
        let view = DragView()
        view.onHover = onHover
        view.menuBuilder = menu
        view.cursor = cursor
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        (nsView as? DragView)?.onHover = onHover
        (nsView as? DragView)?.menuBuilder = menu
        (nsView as? DragView)?.cursor = cursor
    }

    private final class DragView: NSView {
        var onHover: ((Bool) -> Void)? {
            didSet { if (oldValue == nil) != (onHover == nil) { updateTrackingAreas() } }
        }
        var cursor: NSCursor? {
            didSet { if (oldValue == nil) != (cursor == nil) { updateTrackingAreas() } }
        }
        var menuBuilder: (@MainActor () -> NSMenu)?
        private var hoverArea: NSTrackingArea?

        /// Moves the window itself, from `mouseDown`, never by AppKit's own titlebar drag: a card
        /// header sits in the transparent titlebar strip, where AppKit moved the window for a press
        /// that `PaneDragRearrange` had already taken as a card drag. Claiming the rect, as the tab
        /// strip does (`SessionTabStrip`), leaves the move to `performDrag`, which a press the
        /// monitor took never reaches.
        override var mouseDownCanMoveWindow: Bool { false }

        @objc func _opaqueRectForWindowMoveWhenInTitlebar() -> NSRect { bounds }

        override func menu(for event: NSEvent) -> NSMenu? {
            menuBuilder?()
        }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let hoverArea { removeTrackingArea(hoverArea) }
            hoverArea = nil
            guard onHover != nil || cursor != nil else { return }
            var options: NSTrackingArea.Options = [.mouseEnteredAndExited, .activeAlways, .inVisibleRect]
            if cursor != nil { options.insert(.cursorUpdate) }
            let area = NSTrackingArea(rect: .zero, options: options, owner: self, userInfo: nil)
            addTrackingArea(area)
            hoverArea = area
            // A header that moves or resizes under a still pointer gets no exit, so a split
            // that slides a card away would leave its close showing. Ask where the pointer is.
            if let window {
                let inside = bounds.contains(convert(window.mouseLocationOutsideOfEventStream, from: nil))
                onHover?(inside)
            }
        }

        override func mouseEntered(with event: NSEvent) { onHover?(true) }
        override func mouseExited(with event: NSEvent) { onHover?(false) }

        override func cursorUpdate(with event: NSEvent) {
            guard let cursor else { return super.cursorUpdate(with: event) }
            cursor.set()
        }

        override func mouseDown(with event: NSEvent) {
            if event.clickCount == 2 {
                window?.performZoom(nil)
            } else {
                window?.performDrag(with: event)
            }
        }
    }
}

extension NSCursor {
    /// The four-way move arrow. AppKit ships none in public API, so it is the SF Symbol drawn
    /// black on a white halo, the way the system's own cursors stay legible on any background.
    @MainActor static let move: NSCursor = {
        let configuration = NSImage.SymbolConfiguration(pointSize: 13, weight: .bold)
        guard let symbol = NSImage(systemSymbolName: "arrow.up.and.down.and.arrow.left.and.right",
                                   accessibilityDescription: nil)?
            .withSymbolConfiguration(configuration)
        else { return .openHand }
        let halo: CGFloat = 1.5
        let size = NSSize(width: symbol.size.width + halo * 2, height: symbol.size.height + halo * 2)
        let image = NSImage(size: size, flipped: false) { _ in
            let tinted = { (color: NSColor) -> NSImage in
                let copy = NSImage(size: symbol.size, flipped: false) { rect in
                    symbol.draw(in: rect)
                    color.set()
                    rect.fill(using: .sourceAtop)
                    return true
                }
                return copy
            }
            let white = tinted(.white)
            for angle in stride(from: 0.0, to: 2 * Double.pi, by: Double.pi / 8) {
                let origin = NSPoint(x: halo + halo * CGFloat(cos(angle)), y: halo + halo * CGFloat(sin(angle)))
                white.draw(at: origin, from: .zero, operation: .sourceOver, fraction: 1)
            }
            tinted(.black).draw(at: NSPoint(x: halo, y: halo), from: .zero, operation: .sourceOver, fraction: 1)
            return true
        }
        return NSCursor(image: image, hotSpot: NSPoint(x: size.width / 2, y: size.height / 2))
    }()
}

/// Holds the sidebar's content at its full width while the column narrows or widens, so it never
/// squeezes frame by frame — re-wrapping every row and pushing the row's buttons along. Pinned to
/// the column's leading edge and clipped at its trailing edge: the sidebar stands still and the
/// cards sweep over it, instead of the whole column sliding out of the window.
final class SidebarSlideController: NSViewController {
    private let content: NSViewController

    var holdsWidth = false {
        didSet { (viewIfLoaded as? SlideView)?.holdsWidth = holdsWidth }
    }

    /// The column's width when it last rested open; 0 if it has not been open yet.
    var restingWidth: CGFloat { (viewIfLoaded as? SlideView)?.restingWidth ?? 0 }

    init(content: NSViewController) {
        self.content = content
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func loadView() {
        let slide = SlideView()
        slide.clipsToBounds = true
        addChild(content)
        slide.addSubview(content.view)
        slide.content = content.view
        view = slide
    }

    private final class SlideView: NSView {
        weak var content: NSView?
        /// The column's width when it last rested open: what the content keeps while it slides.
        private(set) var restingWidth: CGFloat = 0
        var holdsWidth = false { didSet { needsLayout = true } }

        override func layout() {
            super.layout()
            placeContent()
            outsetScroller()
        }

        /// AppKit collapses a sidebar item by sliding the column out past the window's leading
        /// edge, not only by narrowing it. Content pinned to the column slid out with it, so the
        /// sidebar left the window instead of the cards sweeping over it as in Rex. The content
        /// takes the slide back, so it stays where it rests in the window.
        override func setFrameOrigin(_ newOrigin: NSPoint) {
            super.setFrameOrigin(newOrigin)
            placeContent()
        }

        private func placeContent() {
            guard let content else { return }
            if !holdsWidth, bounds.width > 0 { restingWidth = bounds.width }
            let width = holdsWidth ? max(restingWidth, bounds.width) : bounds.width
            let slidOut = holdsWidth ? max(0, -frame.minX) : 0
            content.frame = NSRect(x: slidOut, y: 0, width: width, height: bounds.height)
        }

        /// Sets the list's scroller knob flush with the column's edge, as Rex does, so the only
        /// room between it and the cards is the divider. The overlay scroller otherwise keeps its
        /// knob about 2.5pt in from the edge.
        private func outsetScroller() {
            guard let scrollView = Self.listScrollView(in: content) else { return }
            let inset = -Self.scrollerKnobMargin
            if scrollView.scrollerInsets.right != inset {
                scrollView.scrollerInsets = NSEdgeInsets(top: 0, left: 0, bottom: 0, right: inset)
            }
        }

        private static let scrollerKnobMargin: CGFloat = 2

        /// The sidebar `List`'s own scroll view: the first one in the column holding a table.
        private static func listScrollView(in view: NSView?) -> NSScrollView? {
            guard let view else { return nil }
            if let scrollView = view as? NSScrollView, scrollView.documentView is NSTableView {
                return scrollView
            }
            for subview in view.subviews {
                if let found = listScrollView(in: subview) { return found }
            }
            return nil
        }
    }
}

