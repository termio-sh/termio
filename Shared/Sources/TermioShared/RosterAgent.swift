import Foundation

/// One agent the phone may start a new session with. `id` is the agent id a
/// session carries on the device; `name` is the menu label.
public struct RosterAgent: Codable, Sendable, Equatable {
    public let id: String
    public let name: String
    public let tintHex: String?
    public let icon: IconRef?

    public init(id: String, name: String, tintHex: String? = nil, icon: IconRef? = nil) {
        self.id = id
        self.name = name
        self.tintHex = tintHex
        self.icon = icon
    }
}
