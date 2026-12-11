import SwiftUI

/// The top-level settings groups. Each is one row in the Settings sidebar. Not
/// private so the launch reminder can open settings straight to a given tab (see
/// `AppDelegate.openSettings`).
///
/// The groups are questions, in the order someone asks them: is this Mac ready,
/// how should termio behave, what runs on this Mac, and what else connects to
/// it. Where a setting sits is what says which it is, so nobody has to learn a
/// rule (RFC §D1, §D8).
///
/// Server comes first because it is the machine the rest of the window
/// configures.
///
/// The last two used to be one group called Machines, and that group was the
/// split's own point left unmade: it put the box you are sitting at next to boxes
/// that may not exist, when the whole reason Server and Remote Hosts are separate
/// tabs is that those are different kinds of thing. **Everything above Remote
/// Hosts is this Mac**; Remote Hosts is the box on the other end of an SSH
/// connection.
enum SettingsTab: String, CaseIterable, Identifiable {
    /// This Mac: the `termiod` it runs, the `termio` CLI on its PATH, what Termio
    /// has installed into its agents' configs, and the port it serves phones on.
    ///
    /// A tab rather than the first row of a roster. The roster shape was the
    /// earlier answer and it hid the one machine that is always there behind a
    /// list of one — while its pane rendered nothing about the daemon this Mac
    /// actually runs, because `DevicePane` spent the local branch on the CLI row.
    /// Promoting it is what gives the local `termiod` a place to be looked at.
    ///
    /// First, in a group of its own, on a larger tile than the rows below. It
    /// once opened the Agents group instead, on the worry
    /// that a group of one would read as a fifth kind of setting; the larger
    /// tile at the top is what answers that — it is the machine, not a
    /// preference.
    case server
    case general
    /// Keeps the persisted raw value `"appearance"` so upgrades from the old
    /// combined Appearance tab reopen directly on Interface.
    case interface = "appearance"
    case themes
    case terminal
    case keyboard
    case agents
    case notifications
    /// Every other machine sessions can run on, one row apiece, drilling into how
    /// that machine is reached, what it runs, and how a phone pairs with it.
    ///
    /// The split from `server` is top-level only: both entrances land on the same
    /// `DevicePane`, so the five concerns a machine has are built once. What the
    /// split buys is that neither pane renders a section that cannot apply — no
    /// "nothing to reach" placeholder on this Mac, no CLI row on a VPS.
    ///
    /// This is still navigation, not a mode, so RFC §D10 holds: what that rule
    /// forbids is a *picker* that silently re-points a page, and it blesses a
    /// page "chosen by navigation" in the same table.
    ///
    /// **Opens the far-end group**, closing the machine arc that Server began:
    /// this Mac, what runs on it, what is filed on it, then the other boxes
    /// sessions can run on. That this tab is the one that can be empty does not sink it:
    /// empty here is an Add Remote Host button, which is the tab doing its job,
    /// not a dead end. Community still sits below: that is About, not a setting.
    ///
    /// The raw value stays `ssh` because it is the value persisted under
    /// `lastOpenKey`; changing it would reopen Settings on another tab for
    /// everyone who left this one showing. It has now survived five renamings,
    /// which is the point of it.
    case remoteHosts = "ssh"
    case community

    var id: String { rawValue }

    /// Opens a new sidebar group. `server` stands alone at the top as the machine
    /// itself; `general` opens how Termio behaves; `agents` opens what is
    /// installed on this Mac; `remoteHosts` stands for the far end of
    /// a connection; `community` stands alone because it leaves the app entirely.
    ///
    /// Grouped rather than run flat. Collapsing every local tab into one block
    /// would tell the top-level story in a single stroke — this Mac, then what
    /// connects to it — but seven undifferentiated rows is the flat sidebar §D8
    /// set out to fix, and finding Agents among seven is worse than finding it
    /// among two. The gaps are cheap; the chunking is not.
    ///
    /// Remote Hosts joins Agents rather than standing alone: a group of one beside
    /// another group of one read as stray rows, not as chunks (2026-12-11).
    /// Opens a new sidebar group:
    /// Server | General | Interface, Themes | Terminal, Keyboard |
    /// Agents, Notifications, Remote Hosts | Community.
    var startsGroup: Bool {
        self == .general || self == .interface || self == .terminal
            || self == .agents || self == .community
    }

    /// `allCases` cut into the sidebar's groups, which System Settings separates
    /// with a gap rather than a header. Derived from `startsGroup` so a new tab
    /// can never fall out of the sidebar by being left off a hand-kept list.
    /// The gap itself is row inset, not a `Section` — see `SettingsView`.
    static var groups: [[SettingsTab]] {
        allCases.reduce(into: [[SettingsTab]]()) { groups, tab in
            if tab.startsGroup || groups.isEmpty {
                groups.append([tab])
            } else {
                groups[groups.count - 1].append(tab)
            }
        }
    }

    /// UserDefaults key remembering the last tab the user had open, so ⌘,
    /// reopens where they left off (see `AppDelegate.showSettings`).
    static let lastOpenKey = "settings.lastTab"

    /// Decodes a persisted or deep-linked tab token, preserving legacy names
    /// (`"mobile"` -> Server, `"appearance"` / `"interface"` -> Interface).
    static func fromStored(_ raw: String) -> SettingsTab? {
        switch raw {
        case "mobile": return .server
        case "interface": return .interface
        default: return SettingsTab(rawValue: raw)
        }
    }

    var title: String {
        switch self {
        case .general: return localized("General")
        case .interface: return localized("Interface")
        case .themes: return localized("Themes")
        case .terminal: return localized("Terminal")
        case .server: return localized("Server")
        case .remoteHosts: return localized("Remote Hosts")
        case .keyboard: return localized("Keyboard")
        case .agents: return localized("Agents")
        case .notifications: return localized("Notifications")
        case .community: return localized("Community")
        }
    }

    /// The icon tile's fill, top to bottom, and its glyph colour. Rex's tokens:
    /// a gradient about 10% lighter at the top than the bottom, white glyphs on
    /// saturated tiles, grey glyphs on the neutral light tiles, which turn dark
    /// in dark mode, and a green prompt on Terminal's near-black tile.
    func tile(dark: Bool) -> (fill: [Color], glyph: Color) {
        func hex(_ value: UInt32) -> Color {
            Color(.sRGB, red: Double((value >> 16) & 0xff) / 255,
                  green: Double((value >> 8) & 0xff) / 255, blue: Double(value & 0xff) / 255)
        }
        switch self {
        case .server: return ([hex(0x8F9BFF), hex(0x5A5CE6)], .white)
        case .general: return ([hex(0xBFC5CB), hex(0x9DA3AC)], .white)
        case .interface, .keyboard:
            return dark
                ? ([hex(0x5A5C5E), hex(0x3A3C3E)], hex(0xE4E6E8))
                : ([hex(0xF6F8FA), hex(0xDDE0E3)], hex(0x6E737A))
        case .themes: return ([hex(0x00C8FF), hex(0x7DE202), hex(0xF8CC00), hex(0xFF6A3D)], .white)
        case .terminal: return ([hex(0x485D48), hex(0x1A2813)], hex(0x7DF28C))
        case .agents: return ([hex(0xB79BFF), hex(0x7B4DFF)], .white)
        case .notifications: return ([hex(0xFF9E7A), hex(0xFF6024)], .white)
        case .remoteHosts: return ([hex(0xE886FF), hex(0xC34EFE)], .white)
        case .community: return ([hex(0x7EE38E), hex(0x2FBF55)], .white)
        }
    }

    /// The SF Symbol on the sidebar's icon tile, filled where a fill exists, as
    /// System Settings draws its own panes.
    var symbol: String {
        switch self {
        case .server: return "server.rack"
        case .general: return "gearshape.fill"
        case .interface: return "macwindow"
        case .themes: return "paintpalette.fill"
        case .terminal: return "apple.terminal.fill"
        case .keyboard: return "keyboard.fill"
        case .agents: return "cpu.fill"
        case .notifications: return "bell.badge.fill"
        case .remoteHosts: return "globe"
        case .community: return "bubble.left.and.bubble.right.fill"
        }
    }

    /// The sidebar glyph, drawn from the app's Hugeicons set so the settings
    /// window matches the main sidebar's line-icon style instead of SF Symbols.
    var icon: HugeIcon {
        switch self {
        case .general: return .settings
        case .interface: return .layoutColumns
        case .themes: return .paintBoard
        case .terminal: return .terminal
        case .server: return .serverStack
        case .remoteHosts: return .network
        case .keyboard: return .keyboard
        case .agents: return .bot
        case .notifications: return .bell
        case .community: return .bubbleChat
        }
    }
}
