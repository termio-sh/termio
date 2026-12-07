import Foundation
import Network
import TermioShared

/// The master switch for phone access, Allow Paired Devices in Settings.
///
/// Off is a true stop: the splice server stops listening, the tunnel is torn
/// down, and any live phone drops. The daemon's pairing token is left alone, so
/// turning it back on reconnects a paired phone with no new QR scan, which is
/// what separates this from Rotate Token. Defaults on. AppDelegate owns the
/// wiring; this is the observable, persisted state the Settings toggle drives.
@MainActor
final class MobileAccess: ObservableObject {
    static let shared = MobileAccess()
    private static let defaultsKey = "companion.mobileEnabled"

    @Published var isEnabled: Bool {
        didSet {
            guard isEnabled != oldValue else { return }
            UserDefaults.standard.set(isEnabled, forKey: Self.defaultsKey)
        }
    }

    private init() {
        // Absent key → on, so an install that never touched the switch serves.
        isEnabled = UserDefaults.standard.object(forKey: Self.defaultsKey) as? Bool ?? true
    }
}

/// The port a phone dials on this Mac, and therefore the one a tunnel fronts.
/// Readable off the main actor: the tunnel's provider specs are built while
/// deciding what to spawn.
enum PhoneServing {
    nonisolated static var port: UInt16 { AppChannel.devicePort }
}

/// Which phone links are still answering, by the only signal that crosses
/// the whole path: the pong to the server's own ping.
///
/// A phone that leaves coverage or sleeps mid-session never sends a FIN, so its
/// socket stays on the books for minutes — and that is not a harmless ghost,
/// because the bridge on it still owns the PTY's winsize, leaving the Mac's own
/// window sized to a phone that is gone. Nothing underneath reports this in
/// time: TCP keepalive only proves the *next hop* answers, which over a tunnel
/// is a daemon on this very machine.
///
/// A pure value with an injected clock, because this arithmetic is the whole
/// decision to tear down a live session's bridge and deserves to be tested
/// without a socket.
struct LinkLiveness {
    /// Two and a half missed pings. Under this a phone on a slow cellular hop
    /// gets reaped mid-session; far over it, a dead phone keeps the winsize.
    static let silenceLimit: TimeInterval = 50
    /// A sweep this far behind the previous one means nobody was *reading*
    /// pongs for the gap: the receive handlers hop through the main queue, so a
    /// block there leaves proof of life sitting in a backlog rather than
    /// missing. The silence is ours, not the phones'.
    ///
    /// Measured sweep-to-sweep, which makes `silentLinks` a per-tick call by
    /// contract — sweep it on a cadence slower than this and every round looks
    /// like a stall, so nothing is ever reaped.
    static let stallGrace: TimeInterval = 5

    private var lastHeard: [ObjectIdentifier: TimeInterval] = [:]
    private var sweptAt: TimeInterval?

    /// Any frame is proof of life, and a pong counts: an attached phone that is
    /// only reading sends nothing else for minutes at a stretch.
    mutating func heard(_ id: ObjectIdentifier, at now: TimeInterval) {
        lastHeard[id] = now
    }

    mutating func forget(_ id: ObjectIdentifier) {
        lastHeard[id] = nil
    }

    mutating func forgetAll() {
        lastHeard.removeAll()
        sweptAt = nil
    }

    /// The links that have answered nothing for `silenceLimit`, and how long
    /// each has been silent. Uses a monotonic clock (`systemUptime`), so a
    /// clock change can never reap a healthy phone.
    mutating func silentLinks(at now: TimeInterval) -> [(id: ObjectIdentifier, silence: TimeInterval)] {
        defer { sweptAt = now }
        // A late sweep — the main runloop was blocked — means the pongs went
        // unheard rather than unanswered. Forgive the gap and restart every
        // clock, or one beachball reaps every phone at once.
        if let sweptAt, now - sweptAt > Self.stallGrace {
            for id in lastHeard.keys { lastHeard[id] = now }
            return []
        }
        return lastHeard.compactMap { id, heard in
            now - heard > Self.silenceLimit ? (id, now - heard) : nil
        }
    }
}

/// The far end of a splice: the daemon socket to copy onto, and the secret that
/// pairs with it.
///
/// Passed in rather than derived inside the splice, so pointing one at another
/// socket does not mean redirecting every Termiod client in the process through
/// `TERMIOD_SOCK`.
struct DaemonSocket: Sendable {
    let path: @Sendable () -> String
    /// The pairing secret a phone must present, read per handshake so a
    /// rotation lands on the next dial.
    let token: @Sendable () -> String?
    /// Directory holding `pair.token`. Watched so `termio pair --rotate` drops
    /// live splices immediately, matching `termiod`'s own `wss.rs` watcher.
    let tokenDirectory: (@Sendable () -> String)?
    /// Whether this server reacts to in-app `pairingTokenDidRotate` broadcasts.
    let observesRotationNotification: Bool
    /// Bring the daemon up when nothing answers, the way the CLI and the attach
    /// path do. nil for a socket this app does not own and must not start.
    let autostart: (@Sendable () throws -> Void)?

    init(
        path: @escaping @Sendable () -> String,
        token: @escaping @Sendable () -> String?,
        tokenDirectory: (@Sendable () -> String)? = nil,
        observesRotationNotification: Bool = false,
        autostart: (@Sendable () throws -> Void)?
    ) {
        self.path = path
        self.token = token
        self.tokenDirectory = tokenDirectory
        self.observesRotationNotification = observesRotationNotification
        self.autostart = autostart
    }

    /// The daemon this app ships and runs.
    static let local = DaemonSocket(
        path: { Termiod.socketPath() },
        token: { Termiod.pairToken() },
        tokenDirectory: { Termiod.durableStateDirectory() },
        observesRotationNotification: true,
        autostart: {
            // Connect-and-close: `connectWithAutostart` is the whole start
            // sequence, and the descriptor it hands back is not the one the
            // splice copies on.
            let descriptor = try Termiod.connectWithAutostart()
            close(descriptor)
        }
    )
}

/// The Session Protocol, terminated on this Mac for a phone that dials it
/// directly — the same thing `termiod`'s own listener does, for the one case
/// that listener cannot cover.
///
/// The daemon binds loopback and refuses anything else (`wss.rs:parse_bind`),
/// because the rule that keeps TLS out of `termiod` is that a tunnel or a proxy
/// always sits in front of it. A phone on the same Wi-Fi has neither, and asking
/// someone to publish a relay to reach a Mac three feet away is not an answer.
/// So this terminates the WebSocket where the invariant allows it — in the app —
/// and splices it onto the daemon's Unix socket.
///
/// **It is a splice, not a second server.** After the Upgrade this copies bytes.
/// Nothing here reads a frame, so nothing here can disagree with the daemon
/// about what one means, and one WebSocket message is not one protocol frame —
/// the phone's `FrameReader` cuts the stream apart exactly as it does when the
/// daemon is doing the copying.
@MainActor
final class DeviceSpliceServer {
    /// Posted by `PairingModel` after `termio pair --rotate` succeeds so live
    /// splices drop immediately even if the token directory did not exist yet
    /// when the listener started.
    nonisolated static let pairingTokenDidRotate = Notification.Name("termio.deviceSplice.pairingTokenDidRotate")

    /// Where a phone dials this Mac: 8795 for release, 8796 for dev, both clear
    /// of the daemon's own 8790.
    nonisolated static var defaultPort: UInt16 { AppChannel.devicePort }

    /// The port is held by someone else, or the listener died. Whoever owns
    /// the wiring takes the public URL down, because a server that cannot bind must not leave one
    /// pointing at it.
    var onListenerFailed: (() -> Void)?

    private let port: UInt16
    private let daemon: DaemonSocket
    private var listener: NWListener?
    private var splices: [ObjectIdentifier: Splice] = [:]
    /// The handshake runs off the main queue: it reads the token from disk.
    private let handshakeQueue = DispatchQueue(label: "sh.termio.device.handshake")
    private var tokenWatcher: DispatchSourceFileSystemObject?
    private var rotationObserver: NSObjectProtocol?
    /// Last token read by the rotation watcher. Confined to `handshakeQueue`.
    private let watchedToken = WatchedToken()

    init(port: UInt16 = DeviceSpliceServer.defaultPort, daemon: DaemonSocket = .local) {
        self.port = port
        self.daemon = daemon
    }

    func start() {
        guard listener == nil else { return }
        let tcpOptions = NWProtocolTCP.Options()
        // Keystrokes and terminal frames are small; Nagle adds up to 40–200 ms
        // of delayed-ACK stall on LAN and tunneled links.
        tcpOptions.noDelay = true
        let parameters = NWParameters(tls: nil, tcp: tcpOptions)
        // A dev relaunch rebinds while the old instance's sockets sit in
        // TIME_WAIT; without reuse the new listener dies silently.
        parameters.allowLocalEndpointReuse = true
        let websocket = NWProtocolWebSocket.Options()
        websocket.autoReplyPing = true
        websocket.maximumMessageSize = Termiod.maximumFrameSize

        let token = daemon.token
        websocket.setClientRequestHandler(handshakeQueue) { subprotocols, _ in
            // Read per handshake rather than once at start, the way the daemon
            // reads it, so `termio pair --rotate` signs phones out on their
            // next dial instead of on the app's next launch.
            guard let expected = token(),
                  let offered = subprotocols.first(where: {
                      Self.carries(token: expected, in: $0)
                  })
            else {
                // A status line and nothing else goes back; which check failed
                // is the operator's business, and this is where they read it.
                Log.companion.notice("device splice refused a dial with no valid pairing token")
                return NWProtocolWebSocket.Response(status: .reject, subprotocol: nil)
            }
            return NWProtocolWebSocket.Response(status: .accept, subprotocol: offered)
        }
        // `Origin` is not checked here, and that is not an omission. The
        // daemon's check is a CSRF defence for a listener a browser page can
        // reach behind a published name; this one is reachable only from the
        // local network, and the secret it demands rides the subprotocol, which
        // a page that does not already hold the token cannot produce.
        parameters.defaultProtocolStack.applicationProtocols.insert(websocket, at: 0)

        guard let endpoint = NWEndpoint.Port(rawValue: port),
              let listener = try? NWListener(using: parameters, on: endpoint)
        else {
            Log.companion.error("device splice failed to bind port \(self.port, privacy: .public)")
            onListenerFailed?()
            return
        }
        listener.newConnectionHandler = { [weak self] connection in
            Task { @MainActor in self?.accept(connection) }
        }
        listener.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                Log.companion.notice("device splice on ws://0.0.0.0:\(self.port, privacy: .public)/ws")
            case .failed(let error):
                Log.companion.error("device splice listener failed: \(error.localizedDescription, privacy: .public)")
                Task { @MainActor in self.onListenerFailed?() }
            default:
                break
            }
        }
        listener.start(queue: .main)
        self.listener = listener
        startRotationWatch()
    }

    func stop() {
        stopRotationWatch()
        listener?.cancel()
        listener = nil
        revokeClients()
    }

    /// Drops every live phone splice while keeping the listener up, so a
    /// rotated pairing token revokes existing connections immediately rather
    /// than waiting for their next dial.
    func revokeClients() {
        for splice in splices.values { splice.finish() }
        splices.removeAll()
    }

    private func accept(_ connection: NWConnection) {
        if tokenWatcher == nil { startTokenDirectoryWatcher() }
        let identifier = ObjectIdentifier(connection)
        let splice = Splice(phone: connection, daemon: daemon) { [weak self] in
            Task { @MainActor in self?.splices[identifier] = nil }
        }
        splices[identifier] = splice
        splice.start()
    }

    private func startRotationWatch() {
        startTokenDirectoryWatcher()
        guard daemon.observesRotationNotification, rotationObserver == nil else { return }
        rotationObserver = NotificationCenter.default.addObserver(
            forName: Self.pairingTokenDidRotate, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.revokeClients() }
        }
    }

    private func startTokenDirectoryWatcher() {
        guard tokenWatcher == nil, let directory = daemon.tokenDirectory?() else { return }
        tokenWatcher = Self.makeTokenDirectoryWatcher(
            directory: directory,
            token: daemon.token,
            queue: handshakeQueue,
            state: watchedToken
        ) { [weak self] in
            Task { @MainActor in self?.revokeClients() }
        }
    }

    /// Built off the main actor so the `DispatchSource` event and cancel
    /// handlers do not inherit `@MainActor` isolation when invoked on `queue`.
    nonisolated private static func makeTokenDirectoryWatcher(
        directory: String,
        token: @escaping @Sendable () -> String?,
        queue: DispatchQueue,
        state: WatchedToken,
        onRotation: @escaping @Sendable () -> Void
    ) -> DispatchSourceFileSystemObject? {
        let descriptor = open(directory, O_EVTONLY)
        guard descriptor >= 0 else { return nil }
        queue.async {
            state.value = token()
        }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor,
            eventMask: [.write, .rename, .delete],
            queue: queue
        )
        source.setEventHandler {
            let latest = token()
            guard latest != state.value else { return }
            let hadToken = state.value != nil
            state.value = latest
            guard hadToken else { return }
            Log.companion.notice("pairing token rotated — closing live device splices")
            onRotation()
        }
        source.setCancelHandler {
            close(descriptor)
        }
        source.resume()
        return source
    }

    private func stopRotationWatch() {
        tokenWatcher?.cancel()
        tokenWatcher = nil
        if let rotationObserver {
            NotificationCenter.default.removeObserver(rotationObserver)
            self.rotationObserver = nil
        }
    }

    /// Constant-time in the length that matters. Not crypto — a loop and an OR —
    /// but a network-facing secret comparison should not hand out a prefix
    /// oracle, and this mirrors `secret_eq` in `wss.rs` rather than inventing a
    /// second rule for the same check.
    nonisolated static func carries(token expected: String, in subprotocol: String) -> Bool {
        let prefix = "termiod."
        guard subprotocol.hasPrefix(prefix) else { return false }
        let candidate = Array(subprotocol.dropFirst(prefix.count).utf8)
        let wanted = Array(expected.utf8)
        guard candidate.count == wanted.count else { return false }
        var difference: UInt8 = 0
        for (left, right) in zip(candidate, wanted) { difference |= left ^ right }
        return difference == 0
    }
}

/// Queue-confined box for the last pairing token read by the directory watcher.
private final class WatchedToken: @unchecked Sendable {
    var value: String?
}

/// One phone's WebSocket and the daemon socket it is copying onto.
///
/// Both halves are `NWConnection`s on one serial queue, so every descriptor and
/// its teardown belong to the framework and all the state below is queue-
/// confined rather than locked. Each pump chains its next read to the completion
/// of the write it caused: that, and nothing else, is the backpressure story —
/// a phone on a slow hop stops the daemon being read rather than growing a
/// buffer nobody bounded.
private final class Splice: @unchecked Sendable {
    /// The daemon's listener pings on this cadence for the same reason: quiet
    /// shells emit nothing for minutes and every NAT in between forgets the
    /// mapping.
    private static let pingInterval: DispatchTimeInterval = .seconds(30)
    /// Two and a half missed pings, matching `LinkLiveness.silenceLimit`. A
    /// phone that leaves coverage never sends a FIN, and the attachment it left
    /// behind still holds the session's write token.
    private static let silenceLimit: TimeInterval = 50
    private static let chunk = 64 * 1024
    /// Bounded pipelining window on daemon → phone output so WAN/tunnel links
    /// stay full without allowing unbounded buffering.
    private static let maxDaemonInFlight = 4

    private let phone: NWConnection
    private let endpoint: DaemonSocket
    private var daemon: NWConnection
    private let queue = DispatchQueue(label: "sh.termio.device.splice")
    private let onFinish: @Sendable () -> Void
    private var finished = false
    /// Whether the daemon side has been opened, so a second trigger cannot dial
    /// it twice.
    private var dialled = false
    /// Whether we already retried via `endpoint.autostart` after an initial
    /// connect failure (avoids a throwaway connect+close when termiod is up).
    private var retriedAutostart = false
    /// Whether the daemon socket is up and bytes may flow.
    private var ready = false
    private var daemonInFlight = 0
    private var daemonReadPending = false
    /// The phone's first message, held while the daemon socket opens.
    private var pending = Data()
    private var lastHeard = ProcessInfo.processInfo.systemUptime
    private var heartbeat: DispatchSourceTimer?

    init(phone: NWConnection, daemon endpoint: DaemonSocket,
         onFinish: @escaping @Sendable () -> Void) {
        self.phone = phone
        self.endpoint = endpoint
        self.onFinish = onFinish
        daemon = NWConnection(to: .unix(path: endpoint.path()), using: .tcp)
    }

    /// Nothing touches the daemon until the phone has actually said something.
    ///
    /// A rejected handshake still reaches `.ready` here — Network delivers the
    /// connection, answers 400, and only then fails it — so readiness is not
    /// proof that the token was accepted. The first inbound message is: a peer
    /// refused at the Upgrade never sends one. Waiting for it is what stops an
    /// unpaired dial opening a daemon connection, and starting the daemon, by
    /// connecting to the port with any token at all. No byte crossed either
    /// way, which is why only a test asking the far side what it saw could
    /// catch it (`DeviceSpliceIntegrationTests`).
    func start() {
        phone.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                // Before the daemon exists, so a connection that says nothing
                // at all is still reaped rather than held forever.
                startHeartbeat()
                pumpPhone()
            case .failed, .cancelled:
                finish()
            default:
                break
            }
        }
        phone.start(queue: queue)
    }

    private func openDaemon() {
        guard !finished, !dialled else { return }
        dialled = true
        // Try connecting straight to the running daemon first; only invoke
        // `autostart` if the initial connect fails (avoids a wasted connect+close
        // and queue hops on every accepted phone connection when termiod is up).
        connectDaemon()
    }

    private func connectDaemon() {
        guard !finished else { return }
        let current = daemon
        current.stateUpdateHandler = { [weak self] state in
            guard let self, self.daemon === current else { return }
            switch state {
            case .ready:
                ready = true
                let queued = pending
                pending = Data()
                pumpDaemon()
                // The message that triggered the dial, held while the socket
                // was opening — the `hello` the daemon is waiting on.
                if queued.isEmpty {
                    pumpPhone()
                } else {
                    write(queued)
                }
            case .failed(let error):
                if !ready, !retriedAutostart, let autostart = endpoint.autostart {
                    retriedAutostart = true
                    current.stateUpdateHandler = nil
                    current.cancel()
                    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                        guard let self else { return }
                        do {
                            try autostart()
                        } catch {
                            Log.companion.error("device splice found no daemon to splice onto: \(error.localizedDescription, privacy: .public)")
                            self.finish()
                            return
                        }
                        self.queue.async {
                            guard !self.finished else { return }
                            self.daemon = NWConnection(to: .unix(path: self.endpoint.path()), using: .tcp)
                            self.connectDaemon()
                        }
                    }
                    return
                }
                Log.companion.error("device splice lost the daemon: \(error.localizedDescription, privacy: .public)")
                finish()
            case .cancelled:
                finish()
            default:
                break
            }
        }
        current.start(queue: queue)
    }

    /// Phone → daemon, one message at a time: the next receive is chained to
    /// this write completing, so a daemon that stops draining stops the phone
    /// being read rather than growing a buffer nobody bounded.
    private func write(_ data: Data) {
        daemon.send(content: data, completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            if error != nil { finish() } else { pumpPhone() }
        })
    }

    /// Daemon → phone, pipelined up to `maxDaemonInFlight` chunks so WAN/tunnel
    /// links stay saturated while memory stays strictly bounded.
    private func pumpDaemon() {
        guard !finished, !daemonReadPending, daemonInFlight < Self.maxDaemonInFlight else { return }
        daemonReadPending = true
        daemon.receive(minimumIncompleteLength: 1, maximumLength: Self.chunk) {
            [weak self] data, _, isComplete, error in
            guard let self, !finished else { return }
            daemonReadPending = false
            if let data, !data.isEmpty {
                daemonInFlight += 1
                let metadata = NWProtocolWebSocket.Metadata(opcode: .binary)
                let context = NWConnection.ContentContext(
                    identifier: "splice", metadata: [metadata])
                phone.send(content: data, contentContext: context, completion: .contentProcessed {
                    [weak self] sendError in
                    guard let self else { return }
                    daemonInFlight = max(0, daemonInFlight - 1)
                    if sendError != nil {
                        finish()
                    } else {
                        pumpDaemon()
                    }
                })
                if error != nil || isComplete {
                    finish()
                } else {
                    pumpDaemon()
                }
                return
            }
            if error != nil || isComplete { finish() } else { pumpDaemon() }
        }
    }

    private func pumpPhone() {
        phone.receiveMessage { [weak self] data, context, _, error in
            guard let self, !finished else { return }
            lastHeard = ProcessInfo.processInfo.systemUptime
            let metadata = context?.protocolMetadata.first as? NWProtocolWebSocket.Metadata
            if metadata?.opcode == .close || error != nil {
                finish()
                return
            }
            guard let data, !data.isEmpty else {
                pumpPhone()
                return
            }
            guard ready else {
                // Hold it and open the socket. Receiving does not resume until
                // the daemon is ready, so anything sent meanwhile waits in the
                // phone's socket buffer rather than in an unbounded one here.
                pending = data
                openDaemon()
                return
            }
            write(data)
        }
    }

    /// Ping the phone, and reap the splice when nothing answers. TCP keepalive
    /// proves only that the next hop answers, which over a tunnel is a process
    /// on this very machine.
    private func startHeartbeat() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + Self.pingInterval, repeating: Self.pingInterval)
        timer.setEventHandler { [weak self] in
            guard let self, !finished else { return }
            if ProcessInfo.processInfo.systemUptime - lastHeard > Self.silenceLimit {
                Log.companion.notice("reaping a silent phone splice")
                finish()
                return
            }
            let metadata = NWProtocolWebSocket.Metadata(opcode: .ping)
            metadata.setPongHandler(queue) { [weak self] _ in
                self?.lastHeard = ProcessInfo.processInfo.systemUptime
            }
            let context = NWConnection.ContentContext(identifier: "ping", metadata: [metadata])
            phone.send(content: Data("hb".utf8), contentContext: context, completion: .idempotent)
        }
        timer.resume()
        heartbeat = timer
    }

    /// Idempotent, and reached from either side: whichever end dies takes the
    /// other with it, because half a splice is a session nobody is reading.
    ///
    /// Always through the queue, including from the pumps already on it. The
    /// server tears splices down from the main actor when Mobile Access goes
    /// off, and every field below is queue-confined — the hop is what makes
    /// that true rather than nearly true.
    func finish() {
        queue.async { [self] in
            guard !finished else { return }
            finished = true
            heartbeat?.cancel()
            heartbeat = nil
            phone.cancel()
            // Safe before `start`: cancelling an unstarted connection is how a
            // splice refused at the handshake tears down, and the daemon side
            // of that one was never dialled.
            daemon.cancel()
            onFinish()
        }
    }
}
