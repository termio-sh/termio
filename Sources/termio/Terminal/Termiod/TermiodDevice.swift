import Foundation

/// A way to reach a device — never the device's identity. One machine commonly
/// answers to several routes at once (`vps-lan`, `vps-wan`, a tailnet name), and
/// which of them works depends on the network you happen to be on. Keying state
/// by route is what makes a VPS silently become three machines the day the user
/// moves between home and office.
///
/// Spelled on disk as the endpoint form the protocol doc uses (`unix`,
/// `ssh:<alias>`) so `devices.json` reads like configuration rather than an
/// encoder's idea of an enum.
enum TermiodRoute: Hashable, Codable, CustomStringConvertible {
    /// This Mac's own daemon, over its Unix socket. There is exactly one — the
    /// socket path is derived, not chosen (`Termiod.socketPath()`).
    case local
    /// A `~/.ssh/config` alias, reached with `ssh <alias> termio stdio`.
    case ssh(String)

    var description: String {
        switch self {
        case .local: return "unix"
        case .ssh(let alias): return "ssh:\(alias)"
        }
    }

    /// The SSH alias, or `nil` for the local route. Lets callers that still think
    /// in aliases (the `~/.ssh/config` picker, `Termiod.Transport`) round-trip
    /// through a route without a switch at every site.
    var sshAlias: String? {
        if case .ssh(let alias) = self { return alias }
        return nil
    }

    init(sshAlias: String?) {
        self = sshAlias.map(TermiodRoute.ssh) ?? .local
    }

    init(from decoder: Decoder) throws {
        let text = try decoder.singleValueContainer().decode(String.self)
        if text == "unix" {
            self = .local
        } else if text.hasPrefix("ssh:") {
            self = .ssh(String(text.dropFirst(4)))
        } else {
            throw DecodingError.dataCorruptedError(
                in: try decoder.singleValueContainer(),
                debugDescription: "unrecognised termiod route \"\(text)\""
            )
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(description)
    }
}

/// One machine running one `termiod`. Its identity is the daemon's `host_id` —
/// a stable random 128-bit value minted on the daemon's first run and persisted
/// in its durable state dir (termiod/src/paths.rs). Everything else about a device,
/// routes included, is discovered by connecting and can change underneath it.
struct TermiodDevice: Codable, Identifiable, Hashable {
    /// The daemon's `host_id`, e.g. `h_3f0a…`.
    let id: String
    /// The daemon's self-description from `hello_ok` — version and platform,
    /// `termiod/0.1.0 macos-aarch64`. Not a hostname and not a display name: it
    /// is what §6's version-skew negotiation reads. A device's human label is a
    /// client concern (the route alias the user typed), because the host
    /// describes state and never decides presentation.
    var daemonVersion: String
    /// Every route this device has been seen on, most recently used first.
    var routes: [TermiodRoute]
    /// The protocol version the last handshake with the device negotiated —
    /// `hello_ok.proto`. `nil` for a device recorded before the field existed.
    var negotiatedProtocol: Int? = nil
    /// The kind of machine from the last `hello_ok.machine`, which picks the icon
    /// drawn for the device. `nil` until a daemon that sends it has answered.
    var machine: String? = nil
    /// When the last handshake completed, persisted. Unlike `lastSeen` this
    /// never claims reachability: it stamps *when the facts above were learned*,
    /// so `termio version` can say "as of last connect, 2h ago" instead of
    /// presenting a stale row as live state.
    var observedAt: Date? = nil
    /// When *this run* of the app last completed a handshake with the device.
    /// Deliberately not persisted: a timestamp restored from disk would claim
    /// reachability the app has not verified since launch.
    var lastSeen: Date?

    private enum CodingKeys: String, CodingKey {
        case id, daemonVersion, routes
        case negotiatedProtocol = "proto"
        case machine
        case observedAt
    }
}

/// The `host_id ↔ routes` map, learned from `hello_ok` and nothing else.
///
/// Devices are **discovered, not configured**: you cannot know which machine a
/// route leads to until you connect, read `host_id`, and record it. The same
/// `host_id` arriving over a second route joins that device's route list instead
/// of creating a twin — which is the entire point, and why `~/.ssh/config`
/// remains the only host database termio has (§H #8, never embed SSH).
///
/// Thread-safe by lock rather than by actor: handshakes complete on the attach
/// link's private queue, on the roster's utility queue, and on the main actor,
/// and none of those callers can afford to await.
final class TermiodDeviceRegistry: @unchecked Sendable {
    static let shared = TermiodDeviceRegistry(
        fileURL: AppChannel.supportDirectory.appendingPathComponent("devices.json"))

    private let fileURL: URL
    private let lock = NSLock()
    private var devicesByID: [String: TermiodDevice] = [:]
    /// Which device a route last resolved to. A route belongs to exactly one
    /// device: a reinstall (new `host_id` behind the same alias) moves it rather
    /// than leaving the alias pointing at two machines.
    private var deviceIDByRoute: [TermiodRoute: String] = [:]
    private struct DiskSignature: Equatable {
        let inode: UInt64
        let seconds: Int
        let nanoseconds: Int
        let size: Int64
    }

    private var lastDiskSignature: DiskSignature?
    private var lastPersistedAt: Date?
    private static let unchangedPersistInterval: TimeInterval = 60

    init(fileURL: URL) {
        self.fileURL = fileURL
        load()
    }

    /// Records what a completed handshake just revealed. Returns the merged
    /// device so the caller can log or act on the identity it actually reached.
    @discardableResult
    func record(
        hostID: String, daemonVersion: String, negotiatedProtocol: Int? = nil,
        machine: String? = nil, route: TermiodRoute
    ) -> TermiodDevice {
        lock.lock()
        defer { lock.unlock() }

        // Only re-read `devices.json` when another writer (such as `termio deploy`)
        // actually changed the file on disk since our last read/write.
        let diskSignature = currentDiskSignature()
        let diskChanged = diskSignature != lastDiskSignature
        var mergedExternal = false
        if diskChanged {
            mergedExternal = mergeNewerObservationsFromDiskLocked()
            lastDiskSignature = diskSignature
        }

        let previousRouteOwner = deviceIDByRoute[route]
        let existing = devicesByID[hostID]
        let factsChanged = existing == nil
            || previousRouteOwner != hostID
            || existing?.daemonVersion != daemonVersion
            || (negotiatedProtocol != nil && existing?.negotiatedProtocol != negotiatedProtocol)
            || (machine != nil && existing?.machine != machine)
            || existing?.routes.first != route

        // A route that used to lead elsewhere is taken away from its old device
        // first, so the two never both claim it.
        claimLocked(route, for: hostID)

        let now = Date()
        var device = existing
            ?? TermiodDevice(id: hostID, daemonVersion: daemonVersion, routes: [], lastSeen: nil)
        device.daemonVersion = daemonVersion
        // A handshake that did not carry the version keeps the last one that
        // did: overwriting a known protocol with `nil` would only unlearn it.
        if let negotiatedProtocol {
            device.negotiatedProtocol = negotiatedProtocol
        }
        if let machine {
            device.machine = machine
        }
        // Most recently used first: the route that just worked is the one to try
        // again before probing the others.
        device.routes.removeAll { $0 == route }
        device.routes.insert(route, at: 0)
        device.lastSeen = now

        let staleObservation = lastPersistedAt.map {
            now.timeIntervalSince($0) >= Self.unchangedPersistInterval
        } ?? true
        if factsChanged || mergedExternal || staleObservation {
            device.observedAt = now
            devicesByID[hostID] = device
            save()
            lastPersistedAt = now
        } else {
            devicesByID[hostID] = device
        }
        return device
    }

    /// Must hold `lock`. Points `route` at `id`, taking it away from whichever
    /// device claimed it before — a route belongs to exactly one device.
    private func claimLocked(_ route: TermiodRoute, for id: String) {
        if let previous = deviceIDByRoute[route], previous != id {
            devicesByID[previous]?.routes.removeAll { $0 == route }
        }
        deviceIDByRoute[route] = id
    }

    private func currentDiskSignature() -> DiskSignature? {
        var info = stat()
        guard stat(fileURL.path, &info) == 0 else { return nil }
        return DiskSignature(
            inode: info.st_ino,
            seconds: info.st_mtimespec.tv_sec,
            nanoseconds: info.st_mtimespec.tv_nsec,
            size: info.st_size
        )
    }

    /// Must hold `lock`. Folds observations written to `devices.json` since the
    /// last load into memory, newest per device winning: a row this app has
    /// never seen is adopted whole, and a row observed more recently than the
    /// copy in memory updates the facts a handshake learns (version, protocol,
    /// routes, the stamp). Memory wins ties, so a normal app-only lifetime is
    /// byte-for-byte what it was before this existed.
    @discardableResult
    private func mergeNewerObservationsFromDiskLocked() -> Bool {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let data = try? Data(contentsOf: fileURL),
              let devices = try? decoder.decode([TermiodDevice].self, from: data)
        else { return false }
        var merged = false
        for disk in devices {
            guard var memory = devicesByID[disk.id] else {
                devicesByID[disk.id] = disk
                for route in disk.routes { claimLocked(route, for: disk.id) }
                merged = true
                continue
            }
            guard (disk.observedAt ?? .distantPast) > (memory.observedAt ?? .distantPast) else {
                continue
            }
            memory.daemonVersion = disk.daemonVersion
            if let negotiated = disk.negotiatedProtocol {
                memory.negotiatedProtocol = negotiated
            }
            if let machine = disk.machine {
                memory.machine = machine
            }
            memory.observedAt = disk.observedAt
            for route in disk.routes where !memory.routes.contains(route) {
                memory.routes.append(route)
            }
            devicesByID[disk.id] = memory
            for route in disk.routes { claimLocked(route, for: disk.id) }
            merged = true
        }
        return merged
    }

    /// The device a route is known to lead to, from an earlier handshake. `nil`
    /// before the first successful connection — a route with no device behind it
    /// yet is the normal state, not an error.
    func device(for route: TermiodRoute) -> TermiodDevice? {
        lock.lock()
        defer { lock.unlock() }
        return deviceIDByRoute[route].flatMap { devicesByID[$0] }
    }

    func deviceID(for route: TermiodRoute) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return deviceIDByRoute[route]
    }

    func device(id: String) -> TermiodDevice? {
        lock.lock()
        defer { lock.unlock() }
        return devicesByID[id]
    }

    /// Every route the device has answered on, most recently used first.
    func routes(forDevice id: String) -> [TermiodRoute] {
        lock.lock()
        defer { lock.unlock() }
        return devicesByID[id]?.routes ?? []
    }

    /// Known devices, ordered by identity so callers get a stable list.
    var all: [TermiodDevice] {
        lock.lock()
        defer { lock.unlock() }
        return devicesByID.values.sorted { $0.id < $1.id }
    }

    // MARK: - Persistence

    /// Must hold `lock`. Best-effort and atomic: losing the map costs one
    /// re-discovery on the next handshake, so a write failure is logged, never
    /// fatal. `lastSeen` is not written (see `TermiodDevice`).
    private func save() {
        do {
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            // ISO 8601, not the Foundation reference-date float: `devices.json`
            // reads like configuration, and `termio version` parses it in shell.
            encoder.dateEncodingStrategy = .iso8601
            let devices = devicesByID.values.sorted { $0.id < $1.id }
            try encoder.encode(devices).write(to: fileURL, options: .atomic)
            lastDiskSignature = currentDiskSignature()
        } catch {
            Log.termiod.error("""
            persisting device map failed: \(error.localizedDescription, privacy: .public)
            """)
        }
    }

    private func load() {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let data = try? Data(contentsOf: fileURL),
              let devices = try? decoder.decode([TermiodDevice].self, from: data)
        else { return }
        lastDiskSignature = currentDiskSignature()
        for device in devices {
            devicesByID[device.id] = device
            for route in device.routes {
                deviceIDByRoute[route] = device.id
            }
        }
    }
}
