import AppKit
import CryptoKit
import Darwin
import Foundation
import TermioShared
import TermioStream

/// Whether a person currently has their hands on this app's geometry — a
/// window edge, a split divider, an inspector divider.
///
/// The cadence a viewport declaration goes out on turns on this one question
/// (`scheduleViewportLocked`): a size the user is choosing streams, everything
/// else debounces so the app's own layout animations never declare a size
/// nobody picked. AppKit answers it for a window edge and for nothing else —
/// `NSSplitView` posts no gesture boundary, and termio's own pane divider is a
/// SwiftUI gesture AppKit cannot see — so those report themselves through
/// `beginDrag`/`endDrag`.
///
/// A reported drag must be ended exactly once — an unpaired `beginDrag` pins
/// every later declaration to the streaming cadence and the animation debounce
/// stops protecting anything. Both callers close their own gesture, including
/// the case where it is torn down rather than released.
final class GeometryDragTracker: @unchecked Sendable {
    static let shared = GeometryDragTracker()

    private let lock = NSLock()
    private var resizingWindows = 0
    private var reportedDrags = 0

    var isActive: Bool {
        lock.lock()
        defer { lock.unlock() }
        return resizingWindows > 0 || reportedDrags > 0
    }

    func beginDrag() {
        lock.lock()
        reportedDrags += 1
        lock.unlock()
    }

    func endDrag() {
        lock.lock()
        reportedDrags = max(0, reportedDrags - 1)
        lock.unlock()
    }

    private init() {
        let center = NotificationCenter.default
        center.addObserver(
            forName: NSWindow.willStartLiveResizeNotification, object: nil, queue: nil
        ) { [self] _ in
            lock.lock()
            resizingWindows += 1
            lock.unlock()
        }
        center.addObserver(
            forName: NSWindow.didEndLiveResizeNotification, object: nil, queue: nil
        ) { [self] _ in
            lock.lock()
            resizingWindows = max(0, resizingWindows - 1)
            lock.unlock()
        }
    }
}

/// Attach client for the local `termiod` session host (Session Protocol v0.1,
/// see termiod/src/protocol.rs). The
/// app stops owning PTYs itself: every session lives inside the daemon, the app
/// merely attaches over the Unix socket, and quitting detaches instead of
/// killing — which is what lets sessions survive an app quit or self-update.
///
/// This is the Mac's half: where a daemon lives, how to reach it, and what to
/// do with what it says. The framing, the payload types and the encode/decode
/// tables are the protocol itself and live in `TermioShared`
/// (`Termiod.swift`), so the phone attaches over the same codec instead
/// of a second copy of it.
extension Termiod {
    /// The client banner this app puts in every `hello`.
    static let clientBanner = "termio-mac/dev"

    /// Mirrors termiod/src/paths.rs exactly — both sides must derive the same
    /// socket or the app talks to a different daemon than the CLI:
    /// `TERMIOD_SOCK` override, else `$XDG_RUNTIME_DIR/termiod[-channel]/`, else
    /// a uid-scoped directory under the temp dir (`$TMPDIR`, else `/tmp` — the
    /// same fallback order as Rust's `std::env::temp_dir()`).
    ///
    /// Scoped by channel as well as by uid. The daemon's whole session table
    /// hangs off this one path — `state_dir()` in Rust is the socket's own
    /// directory — so an unscoped socket makes a dev build and the release app
    /// **one device**: they share `host.id`, each is handed the other's roster,
    /// and each can kill what the other is running. The release channel's
    /// suffix is empty, so its path is unchanged and its sessions survive this.
    ///
    /// A shipped `.app` ignores the `TERMIOD_SOCK` override, for the same
    /// reason `AppChannel.suffix` ignores `TERMIO_CHANNEL`: every termio
    /// session exports it, and macOS `open` hands the caller's environment to
    /// the app it launches, so a dev build started from a release session was
    /// silently binding to the release channel's daemon — dev bundle id, dev
    /// state directory, dev companion port, *release* session table. That is
    /// the unscoped socket this comment already warns about, arriving through
    /// the one door the scoping did not cover. The override exists for the
    /// unbundled case — `swift run` and the test suite have no bundle
    /// identifier — which is exactly the case that still honours it.
    static func socketPath() -> String {
        socketPath(channelSuffix: AppChannel.suffix,
                   environment: ProcessInfo.processInfo.environment,
                   bundled: AppChannel.isTermioAppBundle)
    }

    /// Separate from the caller above so the derivation can be tested without a
    /// bundle and for a channel this process is not running on. The mirror to
    /// `termiod/src/paths.rs` is exactly the kind of agreement that drifts
    /// silently: nothing fails to build when the two sides disagree, the app
    /// just starts talking to a daemon nobody else can see.
    static func socketPath(channelSuffix: String,
                           environment: [String: String],
                           bundled: Bool = false) -> String {
        if !bundled, let explicit = environment["TERMIOD_SOCK"], !explicit.isEmpty {
            return explicit
        }
        if let runtimeDirectory = environment["XDG_RUNTIME_DIR"], !runtimeDirectory.isEmpty {
            return runtimeDirectory + "/termiod\(channelSuffix)/termiod.sock"
        }
        let temporaryDirectory = environment["TMPDIR"] ?? "/tmp"
        let base = temporaryDirectory.hasSuffix("/")
            ? String(temporaryDirectory.dropLast())
            : temporaryDirectory
        return "\(base)/termiod-\(getuid())\(channelSuffix)/termiod.sock"
    }

    /// The directory the daemon keeps everything that belongs to *one host* in
    /// — `host.id`, the pairing token, the durable wss settings. Mirrors
    /// `durable_state_dir()` in termiod/src/paths.rs: on macOS that is
    /// `~/Library/Application Support/termio<suffix>`, deliberately not the
    /// socket's temp directory, which the OS may clear and a reboot forgets.
    /// A `TERMIOD_SOCK` override keeps it beside the socket — the same
    /// isolation rule the Rust side follows for a daemon pointed at its own
    /// socket — and a shipped `.app` ignores that override exactly as
    /// `socketPath` does, so the two never disagree about which daemon this is.
    static func durableStateDirectory() -> String {
        durableStateDirectory(channelSuffix: AppChannel.suffix,
                              environment: ProcessInfo.processInfo.environment,
                              home: NSHomeDirectory(),
                              bundled: AppChannel.isTermioAppBundle)
    }

    /// Separate from the caller above for the same reason as `socketPath`:
    /// the mirror to termiod/src/paths.rs drifts silently, so it has to be
    /// testable without a bundle.
    static func durableStateDirectory(channelSuffix: String,
                                      environment: [String: String],
                                      home: String,
                                      bundled: Bool = false) -> String {
        if !bundled, let explicit = environment["TERMIOD_SOCK"], !explicit.isEmpty {
            return (explicit as NSString).deletingLastPathComponent
        }
        return home + "/Library/Application Support/termio" + channelSuffix
    }

    /// The pairing secret that authenticates a WebSocket pipe to this daemon —
    /// never the session write token that arbitrates who may type.
    ///
    /// Read from disk on every call rather than cached, the way `wss.rs` reads
    /// it per handshake: `termio pair --rotate` has to sign paired phones out
    /// on their next dial, and a cached copy would keep letting them in until
    /// the app was relaunched. nil means nothing has ever paired with this
    /// daemon.
    /// The socket-side path is a fallback, not a second home: a daemon from
    /// before the durable split keeps its token beside the socket until its
    /// next start adopts it, and pairing must keep working across that window.
    static func pairToken() -> String? {
        if let token = readToken(at: durableStateDirectory() + "/pair.token") {
            return token
        }
        return readToken(at: (socketPath() as NSString).deletingLastPathComponent + "/pair.token")
    }

    private static func readToken(at path: String) -> String? {
        guard let contents = try? String(contentsOfFile: path, encoding: .utf8) else {
            return nil
        }
        let token = contents.trimmingCharacters(in: .whitespacesAndNewlines)
        return token.isEmpty ? nil : token
    }

    /// What to hand the daemon as `TERMIO_CHANNEL` so it derives the same socket
    /// this app just did. Spelled out even for the release channel: the daemon
    /// may be spawned from a process that already has the variable set to
    /// something else, and inheriting that would send it elsewhere.
    static var channelName: String {
        AppChannel.suffix.isEmpty ? "release" : String(AppChannel.suffix.dropFirst())
    }

    /// The server's name inside the bundle: the `termio` binary itself, which is
    /// the server under `termio server run`. A dev bundle names it `termio-dev`.
    static var daemonBinaryName: String { CommandLineTool.toolName }

    /// How `binary` starts the server: `serve` for a file named `termiod*`, an
    /// older build or a `TERMIO_TERMIOD_BIN` override that knows no other
    /// spelling, and `server run` for the one binary.
    static func serverStartArguments(for binary: String) -> [String] {
        URL(fileURLWithPath: binary).lastPathComponent.hasPrefix("termiod")
            ? ["serve"]
            : ["server", "run"]
    }

    /// The daemon binary used for autostart. One resolution point so autostart
    /// and diagnostics can never disagree, in this order:
    ///
    /// 1. `TERMIO_TERMIOD_BIN` — the development override, unchanged.
    /// 2. `Contents/Resources/termio` in the running `.app` — what a shipped
    ///    build uses. `Bundle.main`, never `Bundle.module`: SwiftPM bakes the
    ///    latter with the build machine's path and it does not survive into a
    ///    shipped bundle.
    /// 3. `termiod/target/{release,debug}/termio` in the checkout the running
    ///    binary lives in, so a bare `swift build` binary — which has no bundle
    ///    at all, the case `CommandLineTool.bundledURL` answers `nil` for —
    ///    still finds the daemon a developer just built.
    ///
    /// The checkout fallback is anchored at the *binary*, not at
    /// `currentDirectoryPath`. A Finder-launched app has cwd `/`, which is how
    /// the previous fallback resolved `/termiod/target/debug/termiod` and why no
    /// released build could ever start a daemon.
    static func daemonBinaryPath() -> String {
        let environment = ProcessInfo.processInfo.environment
        if let explicit = environment["TERMIO_TERMIOD_BIN"], !explicit.isEmpty {
            return explicit
        }
        let bundledPath = Bundle.main.url(forResource: daemonBinaryName, withExtension: nil)?.path
        let executableDirectory = (Bundle.main.executableURL ?? Bundle.main.bundleURL)
            .deletingLastPathComponent()
        return daemonBinaryPath(bundledPath: bundledPath, executableDirectory: executableDirectory)
    }

    static func daemonBinaryPath(bundledPath: String?, executableDirectory: URL) -> String {
        var candidates: [String] = []
        if let bundledPath {
            candidates.append(bundledPath)
        }
        candidates += developmentDaemonCandidates(near: executableDirectory)
        if let usable = candidates.first(where: { isNativeExecutable(atPath: $0) }) {
            return usable
        }
        // Nothing exists yet: name the bundle location a shipped build should
        // have had, so `daemonBinaryMissing` reports the path worth fixing.
        return candidates.first
            ?? Bundle.main.bundleURL
                .appendingPathComponent("Contents/Resources/\(daemonBinaryName)").path
    }

    /// An executable file that is not a `#!` script. A dev `.app` built without
    /// Rust installs the shell client `scripts/termio` under `daemonBinaryName`,
    /// which is executable on disk but cannot host sessions.
    static func isNativeExecutable(atPath path: String) -> Bool {
        guard FileManager.default.isExecutableFile(atPath: path) else { return false }
        let descriptor = Darwin.open(path, O_RDONLY)
        guard descriptor >= 0 else { return false }
        defer { Darwin.close(descriptor) }
        var header: (UInt8, UInt8) = (0, 0)
        let count = withUnsafeMutableBytes(of: &header) { buffer in
            guard let base = buffer.baseAddress else { return -1 }
            return Darwin.read(descriptor, base, 2)
        }
        guard count == 2 else { return false }
        return !(header.0 == UInt8(ascii: "#") && header.1 == UInt8(ascii: "!"))
    }

    /// The `termio` client beside `daemonBinaryPath()`: the same file in a
    /// bundle, and the checkout's `termio` beside a development override. A dev
    /// bundle names it `termio-dev`, and a bundle holds one of the two names.
    static func clientBinaryPath() -> String {
        let directory = URL(fileURLWithPath: daemonBinaryPath()).deletingLastPathComponent()
        let candidates = [CommandLineTool.toolName, "termio"].map {
            directory.appendingPathComponent($0).path
        }
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
            ?? candidates[0]
    }

    /// The environment for running `clientBinaryPath()` against this app's own
    /// channel. A client named `termio` takes its channel from
    /// `TERMIO_SESSION_CHANNEL` and overwrites `TERMIO_CHANNEL`, so the session
    /// variable is the one that keeps a probe-channel build off the release
    /// daemon.
    static func clientEnvironment() -> [String: String] {
        var environment = ProcessInfo.processInfo.environment
        environment["TERMIO_CHANNEL"] = channelName
        environment["TERMIO_SESSION_CHANNEL"] = channelName
        return environment
    }

    /// `termio` builds inside the checkout the running binary sits in, nearest
    /// first, release before debug. The search walks up from `directory` looking
    /// for the marker that identifies the repo root — `termiod/Cargo.toml` —
    /// which places it correctly for both `.build/<triple>/debug/termio` and an
    /// `.app` assembled at the repo root. Empty when there is no checkout above
    /// the binary, which is the shipped case.
    ///
    /// Separate from `daemonBinaryPath()` so it can be tested without a bundle.
    static func developmentDaemonCandidates(near directory: URL) -> [String] {
        let fileManager = FileManager.default
        var current = directory.standardizedFileURL
        // Deep enough for `.build/<triple>/debug/` and for an `.app`'s
        // `Contents/MacOS/`, shallow enough never to walk to `/`.
        for _ in 0 ..< 8 {
            let root = current.appendingPathComponent("termiod")
            if fileManager.isReadableFile(atPath: root.appendingPathComponent("Cargo.toml").path) {
                return ["release", "debug"].map {
                    root.appendingPathComponent("target/\($0)/termio").path
                }
            }
            let parent = current.deletingLastPathComponent().standardizedFileURL
            if parent.path == current.path { break }
            current = parent
        }
        return []
    }

    // MARK: - Socket

    /// One blocking connect attempt against the daemon socket.
    private static func openSocket() -> Int32? {
        let path = socketPath()
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return nil }
        _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(path.utf8)
        let capacity = MemoryLayout.size(ofValue: address.sun_path) - 1
        guard pathBytes.count <= capacity else {
            close(descriptor)
            return nil
        }
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: pathBytes)
        }
        let length = socklen_t(MemoryLayout<sockaddr_un>.size)
        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { rebound in
                Darwin.connect(descriptor, rebound, length)
            }
        }
        guard connected == 0 else {
            close(descriptor)
            return nil
        }
        var bufferSize: Int32 = 256 * 1024
        let optionLength = socklen_t(MemoryLayout<Int32>.size)
        _ = setsockopt(descriptor, SOL_SOCKET, SO_SNDBUF, &bufferSize, optionLength)
        _ = setsockopt(descriptor, SOL_SOCKET, SO_RCVBUF, &bufferSize, optionLength)
        return descriptor
    }

    /// Connect, auto-starting `termiod serve` when no daemon answers — the
    /// same detached-spawn-and-poll the Rust CLI performs, so whichever side
    /// touches the socket first brings the daemon up for both.
    static func connectWithAutostart() throws -> Int32 {
        if let descriptor = openSocket() { return descriptor }
        try spawnDaemon()
        for _ in 0 ..< 50 {
            usleep(40_000)
            if let descriptor = openSocket() { return descriptor }
        }
        throw TermiodClientError.daemonUnreachable(socketPath())
    }

    /// The remote `termio` invoked over SSH — `termio stdio`, `termio pair`,
    /// `termio server …`; the daemon beside it answers only `serve`. Matches the
    /// deploy target (`termio --host … server deploy` installs both to `~/.local/bin`).
    /// `TERMIOD_REMOTE_BIN` moves the daemon, and the client is found beside it.
    static func remoteClient() -> String {
        guard let daemon = ProcessInfo.processInfo.environment["TERMIOD_REMOTE_BIN"] else {
            return "$HOME/.local/bin/termio"
        }
        guard let slash = daemon.lastIndex(of: "/") else { return "$HOME/.local/bin/termio" }
        return daemon[..<slash] + "/termio"
    }

    /// Every `-o` this app puts on its own `ssh`, resolved once per host. Two
    /// concerns share one resolution because the `ssh -G` probe behind it forks
    /// and this sits on the path that opens a session.
    ///
    /// **Multiplexing** makes the connection a resource this app holds rather
    /// than one it re-establishes per session. Without a master, every session
    /// and every reconnect pays a full TCP handshake plus SSH key exchange —
    /// measured at 230–300 ms against a VPS, against 26–33 ms once a master
    /// exists.
    ///
    /// **`BatchMode` and `ConnectTimeout`** are what every other ssh call site
    /// in the app already sets and this one did not. Nobody can answer a prompt
    /// on this channel: the child's stdin is the framed protocol pipe, and ssh
    /// asks for a key passphrase on `/dev/tty` — which is whatever terminal
    /// launched the app and is not watching it, or nothing at all under Finder.
    /// A passphrase-protected key with no agent loaded therefore either blocked
    /// on that read with no timeout (still hung past 20 s on OpenSSH 10.2p1) or
    /// failed for a reason the attach never saw. `BatchMode=yes` makes it exit
    /// 255 with "Permission denied" in about a second, and `ConnectTimeout`
    /// bounds the separate case of a host that swallows the connect and never
    /// answers.
    ///
    /// A command-line `-o` outranks `~/.ssh/config`, so nothing is injected
    /// where the user already answered the question: not multiplexing when they
    /// configured either half of it, and not a timeout when they chose one for a
    /// slow link. `BatchMode` is the exception and goes on unconditionally —
    /// there is no reading of it under which a pipe nobody can type into should
    /// wait for someone to.
    static func sshArguments(host: String) -> [String] {
        if let cached = sshArgumentsLock.withLock({ sshArgumentsCache[host] }) {
            return cached
        }
        // The probe runs outside the lock (never hold a lock across a fork); a
        // rare duplicate lookup just recomputes the same answer.
        let options = effectiveSSHConfig(host: host).map(EffectiveSSHOptions.init(dump:))
        let resolved = sshArguments(options: options, controlPath: controlPath(for: host))
        sshArgumentsLock.withLock { sshArgumentsCache[host] = resolved }
        return resolved
    }

    private static let sshArgumentsLock = NSLock()
    /// `nonisolated(unsafe)` because every access goes through
    /// `sshArgumentsLock` above — the lock, not the actor, is what makes this
    /// safe, and the compiler cannot see that.
    nonisolated(unsafe) private static var sshArgumentsCache: [String: [String]] = [:]

    /// Matches the daemon's own ssh (`termiod/src/remote.rs`), so both roads
    /// to a host give up on the same clock.
    static let connectTimeoutSeconds = 10

    /// Forks the master into a process of its own, so no session's ssh is it.
    static let controlPersist = "ControlPersist=10m"

    /// The argument list itself, taking what the probe found rather than
    /// running it, so the decisions above are checkable without an ssh on the
    /// machine. `options` is `nil` when `ssh -G` could not be read: only
    /// `BatchMode` survives that, because the rest would be overriding a config
    /// this process failed to read.
    static func sshArguments(options: EffectiveSSHOptions?, controlPath: String?) -> [String] {
        var arguments = ["-o", "BatchMode=yes"]
        guard let options else { return arguments }
        if !options.setsConnectTimeout {
            arguments += ["-o", "ConnectTimeout=\(connectTimeoutSeconds)"]
        }
        if options.leavesMultiplexingToUs, let controlPath {
            arguments += ["-o", "ControlMaster=auto",
                          "-o", "ControlPath=\(controlPath)",
                          "-o", controlPersist]
        }
        return arguments
    }

    /// `nil` when multiplexing has to be skipped for this host. A Unix socket
    /// path is capped at 104 bytes, and an over-long `ControlPath` makes ssh
    /// fail outright rather than degrade. An unusually long temporary directory
    /// must cost multiplexing, never the session.
    private static func controlPath(for host: String) -> String? {
        guard let directory = controlSocketDirectory() else { return nil }
        let path = directory.appendingPathComponent(controlSocketName(for: host)).path
        guard path.utf8.count < 100 else { return nil }
        return path
    }

    /// The three lines of `ssh -G <host>`'s fully-resolved config that decide
    /// whether an option is ours to set. Parsing is separate from the fork that
    /// produces the dump so it can be tested against real OpenSSH output.
    struct EffectiveSSHOptions {
        /// The user configured neither half of multiplexing. `false` and `none`
        /// are what OpenSSH prints for those defaults.
        let leavesMultiplexingToUs: Bool
        /// The user chose a connect timeout, whatever it is; OpenSSH prints
        /// `connecttimeout none` when nobody has.
        let setsConnectTimeout: Bool

        init(dump: String) {
            var master: String?
            var path: String?
            var timeout: String?
            for line in dump.split(separator: "\n") {
                let fields = line.split(separator: " ", maxSplits: 1)
                guard fields.count == 2 else { continue }
                let value = fields[1].trimmingCharacters(in: .whitespaces).lowercased()
                switch fields[0].lowercased() {
                case "controlmaster": master = value
                case "controlpath": path = value
                case "connecttimeout": timeout = value
                default: continue
                }
            }
            // A missing `controlmaster` line means an OpenSSH too old to be read
            // this way, so leave its config alone. `connecttimeout` reads the
            // same way: absent means unreadable, and unreadable keeps the
            // decision with the config.
            let masterIsOurs = master.map { ["false", "no", "none"].contains($0) } ?? false
            // OpenSSH omits `controlpath` entirely when it is unset (confirmed on
            // 10.2p1) where older versions print `none`; both mean the user has
            // chosen no path. Requiring the line to be present made this whole
            // check answer "no" on a current macOS, which is a silent no-op —
            // the exact failure this is meant to end.
            let pathIsOurs = path == nil || path == "none"
            leavesMultiplexingToUs = masterIsOurs && pathIsOurs
            setsConnectTimeout = timeout != "none"
        }
    }

    /// `ssh -G <host>` prints the config every option resolves to for that host.
    /// `nil` when it could not be run or exited non-zero, which is what stops a
    /// broken probe from smuggling options past a config it could not read.
    private static func effectiveSSHConfig(host: String) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        process.arguments = ["-G", host]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        // Drain before waiting: a full pipe would deadlock the child.
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Masters live under the per-user temporary directory rather than
    /// `~/.ssh`: they are runtime state, and the user's ssh directory is not
    /// ours to write into. 0700 because a control socket is a live
    /// authenticated connection to the host — anyone who can open it is on the
    /// far machine without presenting a key.
    private static func controlSocketDirectory() -> URL? {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("termio-ssh" + AppChannel.suffix, isDirectory: true)
        do {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
        } catch {
            return nil
        }
        return directory
    }

    /// A short, stable name per host: stable so a master survives an app
    /// restart, short so the socket path stays inside the 104-byte cap. This is
    /// what OpenSSH's own `%C` token does, computed here so the length is ours
    /// to control rather than a property of whichever OpenSSH is installed.
    private static func controlSocketName(for host: String) -> String {
        SHA256.hash(data: Data(host.utf8))
            .prefix(8)
            .map { String(format: "%02x", $0) }
            .joined()
    }

    /// A bidirectional byte channel to a daemon. Local is one Unix-socket fd
    /// used for both directions; SSH is a pipe pair around an `ssh <host>
    /// termio stdio` child — the exact same framed protocol either way, which
    /// is the whole point of the stdio bridge. The frame helpers read from
    /// `readDescriptor` and write to `writeDescriptor`.
    final class Transport: @unchecked Sendable {
        let readDescriptor: Int32
        let writeDescriptor: Int32
        /// Read end of an internal self-pipe watched by `poll(2)` during reads
        /// and writes. Closing the write end in `cancel()` wakes blocked I/O
        /// immediately without closing `readDescriptor`/`writeDescriptor` out
        /// from under another thread.
        let cancelReadDescriptor: Int32
        /// Which road this pipe took. Carried on the transport rather than passed
        /// alongside it so `performHello` cannot record a `host_id` against the
        /// wrong route — the pipe knows where it went.
        let route: TermiodRoute
        private let closeLock = NSLock()
        private var cancelWriteDescriptor: Int32
        private var sshPid: pid_t?
        private var cancelled = false
        private var closed = false
        /// What the ssh child said on stderr, for the moment its stdout closes
        /// without explanation. `nil` on the local socket, which has no child
        /// and no stderr to keep.
        private let stderrTail: StderrTail?

        private init(readDescriptor: Int32, writeDescriptor: Int32,
                     route: TermiodRoute, sshPid: pid_t?,
                     stderrTail: StderrTail? = nil) {
            self.readDescriptor = readDescriptor
            self.writeDescriptor = writeDescriptor
            self.route = route
            self.sshPid = sshPid
            self.stderrTail = stderrTail
            var cancelPipe = [Int32](repeating: -1, count: 2)
            if pipe(&cancelPipe) == 0 {
                _ = fcntl(cancelPipe[0], F_SETFD, FD_CLOEXEC)
                _ = fcntl(cancelPipe[1], F_SETFD, FD_CLOEXEC)
                Termiod.setNonBlocking(cancelPipe[0])
                Termiod.setNonBlocking(cancelPipe[1])
                self.cancelReadDescriptor = cancelPipe[0]
                self.cancelWriteDescriptor = cancelPipe[1]
            } else {
                self.cancelReadDescriptor = -1
                self.cancelWriteDescriptor = -1
            }
            Transport.suppressSignalOnBrokenPipe(writeDescriptor)
            Termiod.setNonBlocking(writeDescriptor)
            if readDescriptor != writeDescriptor {
                Termiod.setNonBlocking(readDescriptor)
            }
        }

        deinit {
            close()
        }

        /// Builds a transport over caller-owned descriptors (sockets or pipes)
        /// for unit tests. The transport takes ownership and closes them on
        /// `close()` / `deinit`.
        static func testing(
            readDescriptor: Int32, writeDescriptor: Int32, route: TermiodRoute = .local
        ) -> Transport {
            Transport(readDescriptor: readDescriptor, writeDescriptor: writeDescriptor,
                      route: route, sshPid: nil)
        }

        /// The same failure, explained when it can be. A connection that closed
        /// or lost frame alignment on the SSH road usually means the child
        /// exited with its reason on stderr — "Permission denied", "No such
        /// file or directory" — and the generic error is what issue #498 looks
        /// like from the outside: "my ssh works, Termio says the connection
        /// closed". Every other error already names its cause and passes
        /// through untouched.
        ///
        /// For a closed connection the child has (all but) exited, so this
        /// waits briefly for its stderr to finish; a torn frame leaves the
        /// child alive, so only what has already arrived is consulted.
        func explained(_ error: TermiodClientError) -> TermiodClientError {
            guard let stderrTail else { return error }
            let words: String
            switch error {
            case .connectionClosed:
                words = stderrTail.contents(waitingUpTo: .milliseconds(500))
            case .malformedFrame:
                words = stderrTail.contents(waitingUpTo: .zero)
            default:
                return error
            }
            guard let reason = Termiod.remoteFailureDiagnosis(stderr: words) else {
                return error
            }
            return .remoteFailed(reason)
        }

        /// Makes a write to a hung-up peer return `EPIPE` instead of raising
        /// `SIGPIPE`, whose default disposition kills the process.
        ///
        /// A channel opened for one request could barely hit this — the pipe was
        /// seconds old. A pooled one is held across a laptop sleeping, a VPS
        /// rebooting and `ControlPersist` reaping the master, so discovering the
        /// far end is gone *on the way out* is an ordinary Tuesday. The control
        /// socket in `SessionControl.swift` already learned this; the transport
        /// had not needed to.
        ///
        /// Two calls because the two roads produce different objects: `.local` is
        /// a socket, where `SO_NOSIGPIPE` is the switch, and `.ssh` is a pipe,
        /// where it is the `F_SETNOSIGPIPE` descriptor flag. Each is a no-op on
        /// the other, so both go on unconditionally.
        private static func suppressSignalOnBrokenPipe(_ descriptor: Int32) {
            var on: Int32 = 1
            _ = setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on,
                           socklen_t(MemoryLayout<Int32>.size))
            _ = fcntl(descriptor, F_SETNOSIGPIPE, 1)
        }

        /// Local Unix socket; the same fd serves both directions.
        static func local() throws -> Transport {
            let descriptor = try connectWithAutostart()
            return Transport(readDescriptor: descriptor, writeDescriptor: descriptor,
                             route: .local, sshPid: nil)
        }

        /// Local Unix socket without starting a daemon. Startup reconciliation
        /// only has work to do when a previous daemon is already running; the
        /// first pane starts a missing one from this app's bundled binary.
        static func existingLocal() throws -> Transport {
            guard let descriptor = openSocket() else {
                throw TermiodClientError.daemonUnreachable(socketPath())
            }
            return Transport(readDescriptor: descriptor, writeDescriptor: descriptor,
                             route: .local, sshPid: nil)
        }

        /// Opens whichever kind of pipe the route names — the one place local and
        /// SSH differ, so no caller above this line has to branch on it.
        static func open(_ route: TermiodRoute) throws -> Transport {
            switch route {
            case .local: return try local()
            case .ssh(let alias): return try ssh(host: alias)
            }
        }

        /// `ssh <host> termio stdio`: the framed protocol rides the SSH pipe,
        /// so the remote daemon (auto-starting on first contact) is reached
        /// with the identical messages. System OpenSSH is the trust plane; no
        /// keys or crypto live in termio.
        static func ssh(host: String) throws -> Transport {
            var toChild = [Int32](repeating: -1, count: 2) // app writes [1] → child stdin [0]
            var fromChild = [Int32](repeating: -1, count: 2) // child stdout [1] → app reads [0]
            var errorPipe = [Int32](repeating: -1, count: 2) // child stderr [1] → tail reads [0]
            guard pipe(&toChild) == 0 else {
                throw TermiodClientError.daemonUnreachable("ssh:\(host)")
            }
            // Close the earlier pairs before bailing, or a later-pipe failure
            // (most likely under fd exhaustion — exactly when it happens) leaks
            // their fds.
            guard pipe(&fromChild) == 0 else {
                Darwin.close(toChild[0])
                Darwin.close(toChild[1])
                throw TermiodClientError.daemonUnreachable("ssh:\(host)")
            }
            guard pipe(&errorPipe) == 0 else {
                Darwin.close(toChild[0])
                Darwin.close(toChild[1])
                Darwin.close(fromChild[0])
                Darwin.close(fromChild[1])
                throw TermiodClientError.daemonUnreachable("ssh:\(host)")
            }

            var fileActions: posix_spawn_file_actions_t?
            posix_spawn_file_actions_init(&fileActions)
            defer { posix_spawn_file_actions_destroy(&fileActions) }
            posix_spawn_file_actions_adddup2(&fileActions, toChild[0], 0)
            posix_spawn_file_actions_adddup2(&fileActions, fromChild[1], 1)
            // stderr is captured, not inherited: it is the only witness when
            // ssh dies before the handshake, and inherited it went to a console
            // nobody reads while the UI showed a generic "connection closed".
            posix_spawn_file_actions_adddup2(&fileActions, errorPipe[1], 2)
            // Close the pipe ends the child must not keep open.
            posix_spawn_file_actions_addclose(&fileActions, toChild[1])
            posix_spawn_file_actions_addclose(&fileActions, fromChild[0])
            posix_spawn_file_actions_addclose(&fileActions, errorPipe[0])

            let command = "\(remoteClient()) stdio"
            let arguments = ["ssh", "-o", "ServerAliveInterval=15"]
                + sshArguments(host: host)
                + [host, command]
            let argv: [UnsafeMutablePointer<CChar>?] = arguments.map { strdup($0) } + [nil]
            defer { argv.forEach { free($0) } }

            var pid: pid_t = 0
            let status = posix_spawnp(&pid, "ssh", &fileActions, nil, argv, environ)
            Darwin.close(toChild[0])
            Darwin.close(fromChild[1])
            Darwin.close(errorPipe[1])
            guard status == 0 else {
                Darwin.close(toChild[1])
                Darwin.close(fromChild[0])
                Darwin.close(errorPipe[0])
                throw TermiodClientError.daemonSpawnFailed(status)
            }
            return Transport(readDescriptor: fromChild[0], writeDescriptor: toChild[1],
                             route: .ssh(host), sshPid: pid,
                             stderrTail: StderrTail(descriptor: errorPipe[0]))
        }

        /// Wakes any thread blocked reading or writing this transport without
        /// closing its descriptors while another thread still holds them.
        /// Idempotent and safe from any thread.
        func cancel() {
            let writeEnd: Int32
            let pid: pid_t?
            let socketToShutdown: Int32?
            closeLock.lock()
            guard !cancelled else {
                closeLock.unlock()
                return
            }
            cancelled = true
            writeEnd = cancelWriteDescriptor
            cancelWriteDescriptor = -1
            pid = sshPid
            sshPid = nil
            socketToShutdown = (readDescriptor == writeDescriptor && !closed) ? readDescriptor : nil
            closeLock.unlock()

            if writeEnd >= 0 {
                Darwin.close(writeEnd)
            }
            if let socketToShutdown {
                Darwin.shutdown(socketToShutdown, SHUT_RDWR)
            }
            if let pid {
                Self.reapSSHChild(pid)
            }
        }

        /// Detach: closing the pipe/socket ends the attach without killing the
        /// session, and reaps the SSH child so it can't linger. Safe to call
        /// more than once; callers that share a transport across threads prefer
        /// `cancel()` and let `deinit` close the fds once all I/O has exited.
        func close() {
            cancel()
            closeLock.lock()
            guard !closed else {
                closeLock.unlock()
                return
            }
            closed = true
            closeLock.unlock()
            Darwin.close(writeDescriptor)
            if readDescriptor != writeDescriptor {
                Darwin.close(readDescriptor)
            }
            if cancelReadDescriptor >= 0 {
                Darwin.close(cancelReadDescriptor)
            }
        }

        private static func reapSSHChild(_ sshPid: pid_t) {
            DispatchQueue.global(qos: .utility).async {
                kill(sshPid, SIGTERM)
                // Bounded, non-blocking reap: SIGTERM then poll briefly, escalate
                // to SIGKILL, and never block indefinitely. If it still lingers,
                // it is reparented to launchd, which reaps it.
                for _ in 0 ..< 20 {
                    var ignored: Int32 = 0
                    if waitpid(sshPid, &ignored, WNOHANG) != 0 { return }
                    usleep(50_000)
                }
                kill(sshPid, SIGKILL)
                var ignored: Int32 = 0
                _ = waitpid(sshPid, &ignored, WNOHANG)
            }
        }
    }

    /// The last of what an ssh child wrote to stderr, kept so a pipe that
    /// closes without a handshake can say why.
    ///
    /// A dedicated reader thread drains the pipe for the child's whole life —
    /// draining is not optional, since a child blocked on a full stderr pipe
    /// would wedge the connection it narrates — but only the newest 4KB are
    /// kept: the diagnosis is the last line, not the transcript.
    ///
    /// `@unchecked Sendable` because every access to the buffer goes through
    /// `condition`; the lock, not the type system, is what makes this safe.
    final class StderrTail: @unchecked Sendable {
        private let condition = NSCondition()
        private var buffer = Data()
        private var finished = false

        private static let keep = 4096

        init(descriptor: Int32) {
            let thread = Thread {
                var chunk = [UInt8](repeating: 0, count: 1024)
                while true {
                    let count = read(descriptor, &chunk, chunk.count)
                    if count > 0 {
                        self.condition.lock()
                        self.buffer.append(contentsOf: chunk[0 ..< count])
                        if self.buffer.count > Self.keep {
                            self.buffer.removeFirst(self.buffer.count - Self.keep)
                        }
                        self.condition.unlock()
                    } else if count < 0, errno == EINTR {
                        continue
                    } else {
                        break
                    }
                }
                Darwin.close(descriptor)
                self.condition.lock()
                self.finished = true
                self.condition.broadcast()
                self.condition.unlock()
            }
            thread.name = "sh.termio.termiod.stderr"
            thread.stackSize = 128 * 1024
            thread.start()
        }

        /// Everything kept so far, after giving the child up to `patience` to
        /// finish saying it. The wait matters on the closed-connection path:
        /// stdout's EOF and stderr's last line race out of a dying ssh, and
        /// asking at the instant of the EOF would routinely read an empty pipe
        /// that is one scheduler tick from holding the answer.
        func contents(waitingUpTo patience: Duration) -> String {
            condition.lock()
            defer { condition.unlock() }
            if !finished, patience > .zero {
                let deadline = Date().addingTimeInterval(
                    Double(patience.components.seconds)
                        + Double(patience.components.attoseconds) / 1e18)
                while !finished, condition.wait(until: deadline) {}
            }
            return String(decoding: buffer, as: UTF8.self)
        }
    }

    /// Spawns `termiod serve` in its own session (`POSIX_SPAWN_SETSID`) with
    /// stdio on /dev/null, so the daemon survives the app — and, under
    /// `swift run`, a terminal Ctrl-C aimed at the app's process group.
    private static func spawnDaemon() throws {
        let binary = daemonBinaryPath()
        Log.termiod.info("starting daemon binary=\(binary, privacy: .public)")
        guard isNativeExecutable(atPath: binary) else {
            throw TermiodClientError.daemonBinaryMissing(binary)
        }

        var fileActions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&fileActions)
        defer { posix_spawn_file_actions_destroy(&fileActions) }
        posix_spawn_file_actions_addopen(&fileActions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&fileActions, 1, "/dev/null", O_WRONLY, 0)
        posix_spawn_file_actions_addopen(&fileActions, 2, "/dev/null", O_WRONLY, 0)

        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        // CLOEXEC_DEFAULT matters as much as SETSID: without it the daemon
        // inherits every open descriptor of the app — including its listening
        // control sockets, which then stay half-alive after the app quits and
        // wedge the next binding (observed: `termio tab` hanging against
        // a socket the long-lived daemon still held open).
        posix_spawnattr_setflags(
            &attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT))

        // The daemon derives its socket path from its own environment, so it
        // must inherit ours (TMPDIR above all) or the two sides rendezvous at
        // different sockets.
        //
        // The channel is the one part it cannot inherit: this app reads its own
        // off its bundle identifier, and a spawned binary has no way to see
        // that. Passing it explicitly is what keeps a dev build's daemon off the
        // release channel's socket — without it both apps land on the same
        // session table and each is handed the other's sessions to draw and to
        // kill. Set even for the release channel, so a stale `TERMIO_CHANNEL`
        // inherited from whatever launched the app cannot redirect the daemon.
        var childEnvironment = ProcessInfo.processInfo.environment
        childEnvironment["TERMIO_CHANNEL"] = channelName
        // `TERMIOD_SOCK` outranks the channel on both sides, so a bundle that
        // ignores it for itself must also strip it here: inheriting it would
        // bind the daemon to the very socket the app just declined to use, and
        // the two would rendezvous nowhere. Left in place when this process is
        // not a bundle, which is how the test suite points a daemon at its own
        // socket.
        if AppChannel.isTermioAppBundle {
            childEnvironment["TERMIOD_SOCK"] = nil
        }
        let argumentStrings = [binary] + serverStartArguments(for: binary)
        let argv: [UnsafeMutablePointer<CChar>?] = argumentStrings.map { strdup($0) } + [nil]
        let envp: [UnsafeMutablePointer<CChar>?] =
            childEnvironment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }
        var pid: pid_t = 0
        let status = posix_spawn(&pid, binary, &fileActions, &attributes, argv, envp)
        guard status == 0 else {
            throw TermiodClientError.daemonSpawnFailed(status)
        }
        reapWhenItExits(pid)
    }

    /// Collect the daemon's exit status whenever it comes.
    ///
    /// `POSIX_SPAWN_SETSID` detaches the session, not the parentage: the daemon
    /// stays this app's child, and a child nobody waits on becomes a zombie the
    /// moment it exits — one whose pid `kill(pid, 0)` keeps answering for. That
    /// is what `termio server stop` used to read as a daemon refusing to leave (#571),
    /// and it lasted as long as the app did. The daemon this waits on outlives
    /// most launches, so the wait cannot be a parked thread.
    private static func reapWhenItExits(_ pid: pid_t) {
        let source = DispatchSource.makeProcessSource(
            identifier: pid, eventMask: .exit, queue: .global(qos: .utility))
        source.setEventHandler {
            var ignored: Int32 = 0
            _ = waitpid(pid, &ignored, WNOHANG)
            source.cancel()
        }
        source.resume()
    }

    // MARK: - Handshake and control channel

    /// Everything one handshake settles. A connection is not just a pipe to a
    /// machine: it is a pipe with an identity (`clientID`) and a contract
    /// (`capabilities`), and both are needed to act correctly afterwards —
    /// `writer_changed` names a client id, so a client that forgot its own
    /// cannot tell whether the token is its.
    struct Handshake: Sendable {
        let device: TermiodDevice
        /// This connection's daemon-assigned id. Per-connection: it changes on
        /// every reattach and must never be persisted.
        let clientID: String
        /// What the daemon actually granted — always a subset of what was
        /// offered, and empty on a daemon too old to answer. Check it before
        /// waiting on a frame the host may never send.
        let capabilities: Set<String>
        /// The account's home directory on that machine, or `/` when the daemon
        /// did not say — old enough not to send it, or unable to read `HOME`.
        /// Never empty, so a picker always has somewhere to start.
        let home: String
    }

    /// Sends `hello` and waits for `hello_ok`. Callers pass the capabilities
    /// they have consumers for — `attachCapabilities` for a session channel,
    /// and whatever a later plane needs for its own (see that table).
    ///
    /// The handshake is also the only moment a route's destination is knowable:
    /// it is what turns `ssh vps-wan` from a string into a machine, and
    /// recording it here means every path that reaches a daemon — attach, list,
    /// kill — teaches the registry for free.
    @discardableResult
    static func performHello(_ transport: Transport, role: String,
                             caps: [String] = [],
                             interruptDescriptor: Int32 = -1) throws -> Handshake {
        let hello = try helloPayload(role: role, caps: caps, client: clientBanner)
        try writeFrame(transport.writeDescriptor, kind: .control, payload: hello,
                       interruptDescriptor: interruptDescriptor)
        let reply = try readFrame(transport.readDescriptor,
                                  interruptDescriptor: interruptDescriptor)
        guard reply.kind == .control else { throw TermiodClientError.malformedFrame }
        switch try decodeControl(reply.payload) {
        case .helloOk(let payload):
            // The build stamp when the daemon has one; the banner it has always
            // sent (`termiod/0.1.0 linux-aarch64`) for one that predates it.
            let device = TermiodDeviceRegistry.shared.record(
                hostID: payload.hostId, daemonVersion: payload.version ?? payload.host,
                negotiatedProtocol: payload.proto, machine: payload.machine,
                route: transport.route)
            // An offer the daemon dropped is not an error — negotiate, never
            // lockstep — but it does change what this connection can expect, so
            // it is worth saying out loud once per channel.
            let refused = Set(caps).subtracting(payload.caps)
            if !refused.isEmpty {
                Log.termiod.info("""
                \(role, privacy: .public) channel to \(device.id, privacy: .public) \
                declined capabilities: \(refused.sorted().joined(separator: ", "), privacy: .public)
                """)
            }
            return Handshake(
                device: device, clientID: payload.clientId, capabilities: Set(payload.caps),
                home: payload.homeDirectory)
        case .helloError(let message):
            throw TermiodClientError.handshakeRejected(message)
        case .error(let payload):
            throw TermiodClientError.handshakeRejected(payload.message)
        default:
            throw TermiodClientError.handshakeRejected("unexpected reply to hello")
        }
    }

    /// One-shot control request: connect, hello as `control`, run `body`,
    /// close. Used for `list` at startup and `kill` on Close Session.
    ///
    /// `caps` is the seam for the planes that come next: a file tree opens this
    /// with `["resources", "files"]`, a git pane adds `"git"`, and neither has
    /// to touch the attach path to do it. `body` receives the handshake so it
    /// can check what was actually granted before it asks for anything.
    @discardableResult
    static func withControlChannel<Result>(
        route: TermiodRoute = .local,
        caps: [String] = controlCapabilities,
        _ body: (Transport, Handshake) throws -> Result
    ) throws -> Result {
        let transport = try Transport.open(route)
        defer { transport.close() }
        do {
            let handshake = try performHello(transport, role: "control", caps: caps)
            return try body(transport, handshake)
        } catch let error as TermiodClientError {
            throw transport.explained(error)
        }
    }

    /// Asks an already-running local daemon who it is, without the normal
    /// connect path's autostart side effect.
    @discardableResult
    static func probeExistingLocalDevice() throws -> TermiodDevice {
        let transport = try Transport.existingLocal()
        defer { transport.close() }
        do {
            return try performHello(transport, role: "control").device
        } catch let error as TermiodClientError {
            throw transport.explained(error)
        }
    }

    /// The capability the agent plane rides on. A daemon that predates it
    /// cannot install, and says so at the handshake rather than at the write —
    /// which is what turns version skew into a sentence instead of a no-op.
    static let agentCapability = "agents"

    /// Install (or remove) termio's agent integration on the machine this route
    /// reaches. One round trip for the whole roster.
    static func installAgents(
        route: TermiodRoute,
        agents: [String]?,
        hooks: Termiod.AgentHalfAction,
        skills: Termiod.AgentHalfAction,
        reporter: Termiod.AgentHookReporter,
        commands: [String: String]
    ) throws -> Termiod.AgentsInstalledPayload {
        try withControlChannel(route: route, caps: [agentCapability]) { transport, handshake in
            guard handshake.capabilities.contains(agentCapability) else {
                throw TermiodClientError.requestFailed(
                    localized("This machine’s termiod is too old to install agent integration."))
            }
            try writeFrame(
                transport.writeDescriptor, kind: .control,
                payload: installAgentsPayload(
                    agents: agents, hooks: hooks, skills: skills,
                    reporter: reporter, commands: commands))
            while true {
                let frame = try readFrame(transport.readDescriptor)
                guard frame.kind == .control else { continue }
                switch try decodeControl(frame.payload) {
                case .agentsInstalled(let payload):
                    return payload
                case .error(let payload):
                    throw TermiodClientError.requestFailed(payload.message)
                default:
                    continue
                }
            }
        }
    }

    /// Which of these agents' CLIs are on that machine. One round trip for the
    /// whole roster, where the SSH arm paid one per agent.
    static func probeAgents(
        route: TermiodRoute, agents: [String]?, commands: [String: String]
    ) throws -> [Termiod.AgentPresence] {
        try withControlChannel(route: route, caps: [agentCapability]) { transport, handshake in
            guard handshake.capabilities.contains(agentCapability) else {
                throw TermiodClientError.requestFailed(
                    localized("This machine’s termiod is too old to report its agents."))
            }
            try writeFrame(
                transport.writeDescriptor, kind: .control,
                payload: probeAgentsPayload(agents: agents, commands: commands))
            while true {
                let frame = try readFrame(transport.readDescriptor)
                guard frame.kind == .control else { continue }
                switch try decodeControl(frame.payload) {
                case .agentsProbed(let payload):
                    return payload.agents
                case .error(let payload):
                    throw TermiodClientError.requestFailed(payload.message)
                default:
                    continue
                }
            }
        }
    }

    /// What `termio server deploy --json` left a machine as — the lifecycle loop's
    /// report (`termiod/src/lifecycle.rs`), read rather than reconstructed.
    /// The daemon runs the loop; this side only says what the state means.
    struct LifecycleReport: Decodable, Sendable {
        enum State: String, Decodable, Sendable {
            case current, staged, unhealthy, unreachable, failed
        }
        struct BusySession: Decodable, Sendable {
            let name: String
            let command: String
            let title: String?
            let status: String
            let running: Bool?

            /// What to call the session on a pane. The app names daemon
            /// sessions by its own UUIDs, which say nothing to a person; the
            /// agent's title does, and the command is the fallback.
            var label: String {
                if let title, !title.isEmpty { return title }
                return UUID(uuidString: name) == nil ? "\(name) — \(command)" : command
            }
        }
        let state: State
        let node: String
        let desired: String
        let version: String?
        let hostId: String?
        let proto: Int?
        let newer: Bool?
        let daemon: String?
        let busy: [BusySession]?
        let message: String?
        let rolledBack: Bool?
        /// What is wrong with the `termio` client the deploy installs beside the
        /// daemon, or what could not be learned about it. It rides the `current`
        /// state because the daemon is the build wanted and the machine is usable
        /// — so this is a note about a machine that works, never a reason to
        /// refuse it.
        let client: String?
        /// Whether that note is the client's own fault rather than something the
        /// deploy could not find out — ssh being flaky for the length of one
        /// probe says nothing about the binary, and must not be reported as if
        /// it had.
        let clientFailed: Bool?

        static func decode(_ data: Data) throws -> LifecycleReport {
            let decoder = JSONDecoder()
            decoder.keyDecodingStrategy = .convertFromSnakeCase
            return try decoder.decode(LifecycleReport.self, from: data)
        }
    }

    /// The daemon's answer to "what is running?" — which, to be honest, has to
    /// include what *was* running: a daemon that died takes every session with
    /// it, and a live list alone would report that as "nothing". The tombstones
    /// ride the same reply, so there is no second round trip and no window where
    /// the two disagree.
    static func roster(route: TermiodRoute = .local) throws -> SessionsPayload {
        try withControlChannel(route: route) { transport, _ in
            try writeFrame(transport.writeDescriptor, kind: .control, payload: listPayload())
            while true {
                let frame = try readFrame(transport.readDescriptor)
                guard frame.kind == .control else { continue }
                switch try decodeControl(frame.payload) {
                case .sessions(let payload):
                    return payload
                case .error(let payload):
                    throw TermiodClientError.requestFailed(payload.message)
                default:
                    continue
                }
            }
        }
    }

    /// The roster and, from a host that owns a view, the view, over one
    /// connection and one round trip: both requests go out before either reply
    /// is read, and the host answers them in order. The view is `nil` from a
    /// host too old to have one, and when it cannot be read: the roster never
    /// fails because of the view.
    static func rosterAndView(route: TermiodRoute) throws -> (SessionsPayload, HostView?) {
        try withControlChannel(
            route: route, caps: [viewCapability, viewImportCapability]
        ) { transport, handshake in
            let asksView = handshake.capabilities.contains(viewCapability)
            let offersImport = handshake.capabilities.contains(viewImportCapability)
            try writeFrame(transport.writeDescriptor, kind: .control, payload: listPayload())
            if asksView {
                // A second `seq`: the host answers a repeated one from its reply
                // cache, which here is the roster.
                try writeFrame(transport.writeDescriptor, kind: .control, payload: viewPayload(seq: 2))
            }
            let sessions = try readReply(transport) { reply -> SessionsPayload? in
                if case .sessions(let payload) = reply { return payload }
                return nil
            }
            guard asksView else { return (sessions, nil) }
            do {
                var view = try readReply(transport) { reply -> HostView? in
                    if case .viewState(let payload) = reply { return payload.view }
                    return nil
                }
                view.offersImport = offersImport
                return (sessions, view)
            } catch {
                Log.termiod.error("""
                view of \(route.description, privacy: .public) unreadable: \
                \(error.localizedDescription, privacy: .public)
                """)
                return (sessions, nil)
            }
        }
    }

    /// Seeds a host's view from this app's tree, then reads the roster and
    /// the view over the same connection. `projects` holds each imported
    /// project's id in the order sent, or `nil` when the host was already
    /// seeded and kept its own view.
    static func importView(
        route: TermiodRoute, tree: ViewImport
    ) throws -> (projects: [String]?, sessions: SessionsPayload, view: HostView) {
        try withControlChannel(
            route: route, caps: [viewCapability, viewImportCapability]
        ) { transport, handshake in
            guard handshake.capabilities.contains(viewImportCapability) else {
                throw TermiodClientError.requestFailed("the host does not take view_import")
            }
            try writeFrame(transport.writeDescriptor, kind: .control,
                           payload: viewImportPayload(tree, seq: 1))
            try writeFrame(transport.writeDescriptor, kind: .control, payload: listPayload(seq: 2))
            try writeFrame(transport.writeDescriptor, kind: .control, payload: viewPayload(seq: 3))
            var projects: [String]?
            while true {
                let frame = try readFrame(transport.readDescriptor)
                guard frame.kind == .control else { continue }
                switch try decodeControl(frame.payload) {
                case .imported(let payload):
                    projects = payload.projects
                case .error(let payload) where payload.code == "conflict":
                    projects = nil
                case .error(let payload):
                    throw TermiodClientError.requestFailed(payload.message)
                default:
                    continue
                }
                break
            }
            let sessions = try readReply(transport) { reply -> SessionsPayload? in
                if case .sessions(let payload) = reply { return payload }
                return nil
            }
            var view = try readReply(transport) { reply -> HostView? in
                if case .viewState(let payload) = reply { return payload.view }
                return nil
            }
            view.offersImport = true
            return (projects, sessions, view)
        }
    }

    /// Registers a directory as a project on a host, then reads the roster
    /// and the view over the same connection.
    static func addHostProject(
        route: TermiodRoute, path: String, label: String?
    ) throws -> (project: String, sessions: SessionsPayload, view: HostView) {
        try withControlChannel(
            route: route, caps: [viewCapability, viewImportCapability]
        ) { transport, handshake in
            guard handshake.capabilities.contains(viewImportCapability) else {
                throw TermiodClientError.requestFailed("the host does not take view_import")
            }
            try writeFrame(transport.writeDescriptor, kind: .control,
                           payload: projectAddPayload(path: path, label: label, seq: 1))
            try writeFrame(transport.writeDescriptor, kind: .control, payload: listPayload(seq: 2))
            try writeFrame(transport.writeDescriptor, kind: .control, payload: viewPayload(seq: 3))
            let project = try readReply(transport) { reply -> String? in
                if case .projectAdded(let payload) = reply { return payload.project }
                return nil
            }
            let sessions = try readReply(transport) { reply -> SessionsPayload? in
                if case .sessions(let payload) = reply { return payload }
                return nil
            }
            var view = try readReply(transport) { reply -> HostView? in
                if case .viewState(let payload) = reply { return payload.view }
                return nil
            }
            view.offersImport = true
            return (project, sessions, view)
        }
    }

    /// Moves a host's project before `before`, or to the end without one,
    /// then reads the roster and the view over the same connection.
    static func moveHostProject(
        route: TermiodRoute, project: String, before: String?
    ) throws -> (sessions: SessionsPayload, view: HostView) {
        try withControlChannel(
            route: route, caps: [viewCapability, viewImportCapability, projectMoveCapability]
        ) { transport, handshake in
            guard handshake.capabilities.contains(projectMoveCapability) else {
                throw TermiodClientError.requestFailed("the host does not take project_move")
            }
            try writeFrame(transport.writeDescriptor, kind: .control,
                           payload: projectMovePayload(project: project, before: before, seq: 1))
            try writeFrame(transport.writeDescriptor, kind: .control, payload: listPayload(seq: 2))
            try writeFrame(transport.writeDescriptor, kind: .control, payload: viewPayload(seq: 3))
            _ = try readReply(transport) { reply -> UInt64? in
                if case .revised(let payload) = reply { return payload.revision }
                return nil
            }
            let sessions = try readReply(transport) { reply -> SessionsPayload? in
                if case .sessions(let payload) = reply { return payload }
                return nil
            }
            var view = try readReply(transport) { reply -> HostView? in
                if case .viewState(let payload) = reply { return payload.view }
                return nil
            }
            view.offersImport = true
            return (sessions, view)
        }
    }

    /// Pins or unpins a host's project, then reads the roster and the view
    /// over the same connection.
    static func setHostProject(
        route: TermiodRoute, project: String, pinned: Bool
    ) throws -> (sessions: SessionsPayload, view: HostView) {
        try withControlChannel(
            route: route, caps: [viewCapability, viewImportCapability]
        ) { transport, handshake in
            guard handshake.capabilities.contains(viewImportCapability) else {
                throw TermiodClientError.requestFailed("the host does not take project_set")
            }
            try writeFrame(transport.writeDescriptor, kind: .control,
                           payload: projectSetPayload(project: project, pinned: pinned, seq: 1))
            try writeFrame(transport.writeDescriptor, kind: .control, payload: listPayload(seq: 2))
            try writeFrame(transport.writeDescriptor, kind: .control, payload: viewPayload(seq: 3))
            _ = try readReply(transport) { reply -> UInt64? in
                if case .revised(let payload) = reply { return payload.revision }
                return nil
            }
            let sessions = try readReply(transport) { reply -> SessionsPayload? in
                if case .sessions(let payload) = reply { return payload }
                return nil
            }
            var view = try readReply(transport) { reply -> HostView? in
                if case .viewState(let payload) = reply { return payload.view }
                return nil
            }
            view.offersImport = true
            return (sessions, view)
        }
    }

    /// Arranges a host's panes, over one connection: it reads the roster and
    /// the view, lets `plan` work out the steps against them, sends each in
    /// order, and returns the roster and view after. `nil` from a host that
    /// does not arrange. A step the host refuses ends the push (`stopped`); the
    /// view that comes back shows how far it got, and the next push starts
    /// from there. Each arrangement carries the revision it was planned
    /// against, so a view another client changed meanwhile refuses it.
    static func arrangeHost(
        route: TermiodRoute,
        plan: (SessionsPayload, HostView) -> [ArrangeStep]
    ) throws -> (sessions: SessionsPayload, view: HostView, stopped: Bool)? {
        try withControlChannel(
            route: route, caps: [viewCapability, viewImportCapability, arrangeCapability]
        ) { transport, handshake in
            guard handshake.capabilities.contains(arrangeCapability) else { return nil }
            func read() throws -> (SessionsPayload, HostView) {
                let sessions = try readReply(transport) { reply -> SessionsPayload? in
                    if case .sessions(let payload) = reply { return payload }
                    return nil
                }
                var view = try readReply(transport) { reply -> HostView? in
                    if case .viewState(let payload) = reply { return payload.view }
                    return nil
                }
                view.offersImport = handshake.capabilities.contains(viewImportCapability)
                return (sessions, view)
            }
            var seq: UInt64 = 1
            func next() -> UInt64 {
                defer { seq += 1 }
                return seq
            }
            try writeFrame(transport.writeDescriptor, kind: .control, payload: listPayload(seq: next()))
            try writeFrame(transport.writeDescriptor, kind: .control, payload: viewPayload(seq: next()))
            let (sessions, view) = try read()
            let steps = plan(sessions, view)
            if steps.isEmpty { return (sessions, view, false) }
            var revision = view.revision
            var stopped = false
            do {
                for step in steps {
                    let payload: Data
                    switch step {
                    case let .move(pane, anchor):
                        payload = try paneMovePayload(
                            pane: pane, anchor: anchor, revision: revision, seq: next())
                    case let .arrange(group, root, focused, zoomed):
                        payload = try groupArrangePayload(
                            group: group, root: root, focused: focused, zoomed: zoomed,
                            revision: revision, seq: next())
                    }
                    try writeFrame(transport.writeDescriptor, kind: .control, payload: payload)
                    revision = try readReply(transport) { reply -> UInt64? in
                        if case .revised(let payload) = reply { return payload.revision }
                        return nil
                    }
                }
            } catch TermiodClientError.requestFailed(let message) {
                stopped = true
                Log.termiod.error("""
                arranging \(route.description, privacy: .public) stopped: \(message, privacy: .public)
                """)
            }
            try writeFrame(transport.writeDescriptor, kind: .control, payload: listPayload(seq: next()))
            try writeFrame(transport.writeDescriptor, kind: .control, payload: viewPayload(seq: next()))
            let (after, viewAfter) = try read()
            return (after, viewAfter, stopped)
        }
    }

    /// The host refused to remove a project because other live sessions are
    /// placed in it.
    struct HostProjectConflict: Error {}

    /// Removes a host's project, over one connection: it reads the roster and
    /// the view, lets `decide` pick the project and the sessions it may end,
    /// and sends `project_remove` with those as `only`. Returns the view's
    /// revision after the removal, or `nil` when the host has no view or
    /// `decide` removes nothing. A `conflict` reply throws
    /// `HostProjectConflict`.
    @discardableResult
    static func removeHostProject(
        route: TermiodRoute,
        decide: (SessionsPayload, HostView) throws -> (project: String, only: Set<String>)?
    ) throws -> UInt64? {
        try withControlChannel(route: route, caps: [viewCapability]) { transport, handshake in
            guard handshake.capabilities.contains(viewCapability) else { return nil }
            try writeFrame(transport.writeDescriptor, kind: .control, payload: listPayload())
            try writeFrame(transport.writeDescriptor, kind: .control, payload: viewPayload(seq: 2))
            let sessions = try readReply(transport) { reply -> SessionsPayload? in
                if case .sessions(let payload) = reply { return payload }
                return nil
            }
            let view = try readReply(transport) { reply -> HostView? in
                if case .viewState(let payload) = reply { return payload.view }
                return nil
            }
            guard let (project, only) = try decide(sessions, view) else { return nil }
            try writeFrame(
                transport.writeDescriptor, kind: .control,
                payload: projectRemovePayload(project: project, only: only.sorted(), seq: 3))
            while true {
                let frame = try readFrame(transport.readDescriptor)
                guard frame.kind == .control else { continue }
                switch try decodeControl(frame.payload) {
                case .revised(let payload):
                    return payload.revision
                case .error(let payload) where payload.code == "conflict":
                    throw HostProjectConflict()
                case .error(let payload):
                    throw TermiodClientError.requestFailed(payload.message)
                default:
                    continue
                }
            }
        }
    }

    /// Reads control frames until `match` accepts one. An `error` reply throws;
    /// anything else is not the reply and is skipped.
    private static func readReply<Reply>(
        _ transport: Transport, _ match: (IncomingControl) -> Reply?
    ) throws -> Reply {
        while true {
            let frame = try readFrame(transport.readDescriptor)
            guard frame.kind == .control else { continue }
            let reply = try decodeControl(frame.payload)
            if case .error(let payload) = reply {
                throw TermiodClientError.requestFailed(payload.message)
            }
            if let matched = match(reply) { return matched }
        }
    }

    /// Ends a session for real — the explicit user-facing destroy verb, never
    /// part of quit/detach. The target may be a termiod id or name (the app
    /// uses the session UUID it named the session with).
    ///
    /// `completion` runs on the main queue once the daemon has answered, however
    /// it answered. A caller that shows the device's own roster needs it: asking
    /// for the roster before the kill lands would put the row straight back.
    static func killSession(
        target: String,
        daemonID: String? = nil,
        route: TermiodRoute = .local,
        completion: (@Sendable @MainActor () -> Void)? = nil
    ) {
        DispatchQueue.global(qos: .utility).async {
            defer {
                if let completion {
                    DispatchQueue.main.async { MainActor.assumeIsolated(completion) }
                }
            }
            do {
                try withControlChannel(route: route, caps: [viewCapability]) { transport, handshake in
                    try writeFrame(transport.writeDescriptor, kind: .control,
                                   payload: killPayload(target: target))
                    let replyFrame = try readFrame(transport.readDescriptor)
                    // An already-exited session keeps its pane in `view` until
                    // `pane_close` removes it (`kill` replies `no_such_session`).
                    if replyFrame.kind == .control,
                       case .error(let error) = try? decodeControl(replyFrame.payload),
                       error.code == "no_such_session",
                       handshake.capabilities.contains(viewCapability) {
                        try writeFrame(transport.writeDescriptor, kind: .control,
                                       payload: viewPayload(seq: 2))
                        let view = try readReply(transport) { reply -> HostView? in
                            if case .viewState(let payload) = reply { return payload.view }
                            return nil
                        }
                        let paneID = daemonID.flatMap { view.paneID(forSession: $0) }
                            ?? view.paneID(forSession: target)
                        if let paneID {
                            try writeFrame(transport.writeDescriptor, kind: .control,
                                           payload: paneClosePayload(pane: paneID, seq: 3))
                            _ = try readFrame(transport.readDescriptor)
                        }
                    }
                }
            } catch {
                Log.termiod.error("""
                kill \(target, privacy: .public) failed: \
                \(error.localizedDescription, privacy: .public)
                """)
            }
        }
    }

}

/// A keyframe waiting for the surface to be laid out at the grid it describes,
/// and everything that arrived behind it.
///
/// The daemon's resize barrier opens *before* `E resized` is emitted, and events
/// are deferred behind an open barrier, so `S` always reaches a client ahead of
/// the message telling it what size to become. A keyframe from a resize
/// therefore cannot arrive after the layout pass that would let it paint —
/// no client-side ordering wins that, which is why leading the declaration did
/// not. Painting it anyway draws the new screen through the old grid, and the
/// repair was a second keyframe asked for afterwards: two visible paints per
/// resize, the second a round trip late, and a slow drag crosses several cell
/// boundaries. That is what a drag looked like.
///
/// Held, it costs neither. The bytes wait, in order, until libghostty reports
/// the grid they were captured at, and the first paint is the right one. This is
/// a boundary hold, not a per-frame one: it opens only where the protocol
/// already quiesces the session (§A of the session protocol).
///
/// Pure state, with no lock and no I/O — every method answers with the bytes the
/// caller should hand to the surface, in order. Ordering is the whole mechanism
/// and the one part of it a screenshot could never show, so it is the part that
/// is pinned by tests.
struct TerminalKeyframeHold {
    var surfaceReadyAfter: DispatchTime = .now()
    /// The grid libghostty last reported this surface laid out at, or nil
    /// until it has reported one. Nil is not a guess to be filled in: a surface
    /// made before its first layout pass sits at the frame it was created with
    /// (traced at 15x40 under a 35x68 pane on relaunch), and a keyframe painted
    /// there is wrapped at that width before the pane ever reflows it.
    private(set) var surfaceGrid: TerminalGrid?
    /// Bumped whenever a hold opens or closes, so a deadline armed for an older
    /// keyframe does nothing when it fires.
    private(set) var epoch: UInt64 = 0

    private var keyframe: Data?
    private var keyframeGrid: TerminalGrid?
    private var queued = Data()
    /// The next keyframe answers a repaint this client asked for, so it is
    /// painted whatever grid it describes. See `paintNextKeyframe`.
    private var painting = false

    var isHolding: Bool { keyframe != nil }

    /// Take the next keyframe out of the hold: it answers a resync, which is
    /// only ever asked for after a hold has already failed to deliver one.
    /// Waiting on the same grid again would give up the same way and ask again.
    mutating func paintNextKeyframe() {
        painting = true
    }

    init(surfaceGrid: TerminalGrid? = nil) {
        self.surfaceGrid = surfaceGrid
    }

    /// A keyframe off the wire. Paints straight through when the surface is
    /// already at its grid, which is every keyframe that is not a resize's.
    mutating func receive(keyframe repaint: Data, at grid: TerminalGrid) -> [Data] {
        // A keyframe supersedes whatever was queued behind an older one: the
        // daemon captures it at a sidecar boundary past those writes, so the
        // screen it describes already contains them. The client half of the rule
        // `begin_snapshot_barrier` applies to its own buffered data.
        queued.removeAll(keepingCapacity: true)
        epoch &+= 1
        let asked = painting
        painting = false
        // Not even a repaint this client asked for goes through before the
        // surface has a grid: there is no right width to paint it at yet.
        if let surfaceGrid, DispatchTime.now() >= surfaceReadyAfter,
           grid == surfaceGrid || asked {
            keyframe = nil
            keyframeGrid = nil
            return [repaint]
        }
        keyframe = repaint
        keyframeGrid = grid
        return []
    }

    /// Live output, queued behind a waiting keyframe. Past `limit` bytes the
    /// wait is given up on: a program flooding through a resize is not worth an
    /// unbounded buffer, and the flood is overwriting the screen the keyframe
    /// describes anyway. `given_up` tells the caller to arm the repaint.
    mutating func receive(output: Data, limit: Int) -> (emit: [Data], gaveUp: Bool) {
        guard keyframe != nil else { return ([output], false) }
        queued.append(output)
        guard queued.count > limit else { return ([], false) }
        return (abandon(), true)
    }

    /// The surface reached a grid. Answers what to paint, and whether the
    /// keyframe painted was the one waiting for exactly this grid — which the
    /// caller reads as "the repaint has happened, ask for nothing".
    /// The surface reported a grid while there was nowhere to paint: the link
    /// is between connections. It is still the surface's grid, and libghostty
    /// does not repeat an unchanged one.
    mutating func record(_ grid: TerminalGrid) {
        surfaceGrid = grid
    }

    mutating func surfaceReached(_ grid: TerminalGrid) -> (paint: [Data], painted: Bool) {
        surfaceGrid = grid
        guard keyframe != nil, keyframeGrid == grid else { return ([], false) }
        return (release(), true)
    }

    /// Stop waiting and give the keyframe up unpainted, answering with only the
    /// bytes that were queued behind it.
    ///
    /// A keyframe describes a screen at *its* grid. Painted into a surface laid
    /// out at another one, every row wraps somewhere the daemon never put it —
    /// a scrambled full-screen frame, guaranteed, which is what a give-up used
    /// to put on screen before asking for the repaint that replaced it a round
    /// trip later. Dropping it instead leaves the last correct screen up until
    /// the resync lands. The live bytes still go out: they are the child's, and
    /// this is not the layer that may discard them.
    ///
    /// This is the *flood* ending, where the tail is large by definition — a
    /// build log, a `cat` of something long — and is content in its own right.
    /// A resync restores the screen and not the scrollback that went past it,
    /// so dropping it here would lose output nothing brings back. The
    /// deadline's ending is `discard`, where the opposite is true.
    mutating func abandon() -> [Data] {
        guard keyframe != nil else { return [] }
        keyframe = nil
        keyframeGrid = nil
        epoch &+= 1
        let behind = queued
        queued.removeAll(keepingCapacity: false)
        return behind.isEmpty ? [] : [behind]
    }

    /// Stop waiting and drop the keyframe *and* what queued behind it.
    ///
    /// The deadline's ending. The tail here is at most a few hundred
    /// milliseconds of output, and after a resize it is the child's answer to
    /// SIGWINCH: increments computed against the screen this keyframe carried,
    /// cursor-addressed and relative to a base the surface never received.
    /// Flushing them onto the previous screen draws the new width's rows over
    /// rows still standing at the old one — two box borders at two widths,
    /// layered, which is what a window resize left on screen.
    ///
    /// The resync the caller arms carries a whole screen that supersedes every
    /// one of them, so nothing is lost that the repair does not bring back, and
    /// until it lands the last coherent screen stays up. That is the trade the
    /// flood ending cannot make, because its tail is content rather than a
    /// repaint.
    mutating func discard() {
        guard keyframe != nil else { return }
        keyframe = nil
        keyframeGrid = nil
        epoch &+= 1
        queued.removeAll(keepingCapacity: false)
    }

    /// Stop waiting and paint. Teardown ends here — a surface that is going
    /// away has no repair coming, so an imperfectly wrapped final frame beats a
    /// blank one — and so does a surface that never reported a grid at all,
    /// whose repair comes from its first report. Every other ending goes
    /// through `abandon`.
    mutating func release() -> [Data] {
        guard let repaint = keyframe else { return [] }
        keyframe = nil
        keyframeGrid = nil
        epoch &+= 1
        let behind = queued
        queued.removeAll(keepingCapacity: false)
        return behind.isEmpty ? [repaint] : [repaint, behind]
    }
}

/// One session's attach channel — everything this app knows about a running
/// session. Owns the socket, forwards surface
/// input as `D` frames and grid changes as `R` frames, and delivers the
/// daemon's output/exit back to the surface. Closing the socket is a detach —
/// the daemon keeps the session running; only `killAndClose` destroys it.
final class TermiodSessionLink: @unchecked Sendable {
    /// State mutations and non-blocking/bounded frame writes run on this serial
    /// queue. Blocking connect and handshake I/O runs on `connectQueue` so a
    /// slow or hung dial never stalls keystroke queuing or `detach()`.
    private let workQueue = DispatchQueue(label: "sh.termio.termiod.link", qos: .userInitiated)
    private let connectQueue = DispatchQueue(label: "sh.termio.termiod.link.connect", qos: .userInitiated)

    static let defaultWriteTimeout: Duration = .seconds(3)
    static let defaultDetachTimeout: Duration = .milliseconds(50)

    private let writeTimeout: Duration
    private let detachTimeout: Duration
    private let transportOpener: @Sendable (TermiodRoute, Bool) throws -> Termiod.Transport

    /// The name this channel attached under — the app session's uuid, or the
    /// name a session already had on the device when it was adopted. Readable
    /// because the store keys its tombstones by it.
    let sessionName: String
    private let specification: Termiod.CreateSpecification
    /// The road to the device this session lives on — `.local` for this Mac's
    /// daemon, `.ssh(alias)` for another box. The framed protocol and every other
    /// field are identical either way; only how the pipe is opened differs.
    let route: TermiodRoute
    private let startedAt = Date()

    private var transport: Termiod.Transport?
    private var attached = false
    private var attaching = false
    private var isWriter = false
    /// A `claim_writer` is outstanding, so further input must not send another.
    private var claimingWriter = false
    /// This connection's daemon-assigned id, from `hello_ok`. Without it a
    /// `writer_changed` naming `c_41` is unreadable — the whole point of the
    /// event is telling *this* client whether the token is still its.
    private var clientID: String?
    /// Keystrokes typed during the connect/attach window — flushed, in order,
    /// the moment the channel is writable so nothing the user typed is lost.
    private var pendingInput: [PendingInput] = []
    /// The pane's focus as it last said, resent on every stream attach.
    private var lastFocusLocked: Bool?
    private enum PendingInput {
        case bytes(Data)
        case event(Termiod.InputEvent)
    }
    /// This attachment's viewport: how much of a session this pane could show,
    /// measured from the pane's own geometry rather than read back off the
    /// surface. The two are not the same thing once the surface is laid out at a
    /// smaller shared grid — a surface that reports the grid it was shrunk to is
    /// a pane that can never say it has room for more, and the session would
    /// never grow back.
    private var viewportGrid: TerminalGrid
    /// Whether this pane is on screen. A hidden pane keeps its viewport and
    /// stops counting toward the session's size, so a window left open on
    /// another workspace does not hold every session it has a pane for down to
    /// its own width.
    private var rendering: Bool
    /// The last viewport actually written as an `R` frame, so an unchanged
    /// declaration isn't re-sent while the daemon is still applying the first.
    private var sentViewport: (grid: TerminalGrid, rendering: Bool)?
    /// Whether the viewport now pending was measured while a person was
    /// dragging geometry. See `setViewport`.
    private var viewportIsUserDriven = false
    /// Whether the pending viewport/visibility update should flush immediately
    /// once attached rather than waiting out the animation debounce.
    private var viewportImmediate = false
    /// The grid libghostty says this surface is actually laid out at, nil until
    /// it first says. Read only by the repaint arming below — it is never what
    /// goes on the wire.
    private var surfaceGrid: TerminalGrid?
    /// A local viewport growth that has not reached the daemon yet. While this
    /// is true the surface may widen with the pane instead of letterboxing at
    /// the old session grid; shrinking never takes this path.
    /// Whether the daemon said it sizes sessions by policy. Without it this is
    /// an older host that reads `R` as "set the PTY size", and the five-byte
    /// form it has never seen would drop the connection.
    private var hostSizesByPolicy = false
    /// Whether this attachment negotiated compact binary `I` input frames.
    private var usesBinaryInput = false
    /// The PTY's real size, from `attached` and then every `E resized`. This is
    /// the authority — §C.5: a client that parses at its own window size instead
    /// of this one wraps the same bytes differently and diverges from the host.
    private var authoritativeGrid: TerminalGrid?
    /// A surface still owed a repaint, because the keyframe that would have
    /// given it one was given up on before it could be laid out at that grid.
    /// Only the degraded path reaches this — the hold below timing out, or a
    /// flood behind it — and the resync it arms is the same one the observer
    /// always had.
    private var repaintPending = false

    /// Guards the seam every byte reaches the surface through. Both the reader
    /// thread and `workQueue` emit through it, and both emit while holding it:
    /// a release that dropped the lock first could be overtaken by the next `D`
    /// frame, and that order is the whole point of the hold.
    private let outputLock = NSLock()
    /// A keyframe waiting for the surface to reach its grid, and the bytes
    /// queued behind it. Guarded by `outputLock`.
    private var hold: TerminalKeyframeHold

    /// Set whenever the socket goes down — deliberately or not — so nothing
    /// writes into a dead transport. True between two attach attempts as well,
    /// which is why it is `retired`, not this, that says the link is finished.
    private var closed = false
    /// Set when this link is finished for good — detached at quit, or killed by
    /// Close Session. This is what the reconnect loop stops on.
    ///
    /// Lock-guarded rather than queue-confined, together with whether a socket
    /// is up, because `detach()` has to read both *before* deciding to wait on
    /// the work queue: that queue may be inside an attempt against a box that
    /// is gone, and app quit must not block behind one to flush a detach frame
    /// down a socket that does not exist.
    private let lifecycleLock = NSLock()
    private var retiredFlag = false
    /// Transport currently handshaking on `connectQueue`, so `detach()` can
    /// interrupt a blocked dial/hello/attach immediately.
    private var inFlightTransport: Termiod.Transport?
    /// Transport currently attached on `workQueue`, so `detach()` and
    /// `dropConnection()` can interrupt a stalled write without `workQueue.sync`.
    private var activeTransport: Termiod.Transport?
    private var retired: Bool {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        return retiredFlag
    }
    /// The reconnect cadence, shared with the phone's companion links: a fast
    /// burst, then a 30s heartbeat, never giving up.
    private var policy = ReconnectPolicy()
    /// A reattach already on the clock, so one failure does not put two timers
    /// on it.
    private var reattachPending = false
    /// Which round of retrying is current. A timer carries the generation it
    /// was scheduled in and does nothing if that has moved on, so a `retryNow`
    /// that overtakes a sleeping timer retires it instead of running alongside
    /// it — otherwise every app activation during a long outage would leave
    /// another retry chain behind, and a box that came back would be met by a
    /// burst of them at once.
    private var reattachGeneration = 0
    private var exitDelivered = false
    private var connectionLostDelivered = false
    private var startRefusedDelivered = false

    private let inputLock = NSLock()

    /// The device's description of this session while it is **running**, from the
    /// last roster push — a cache of a push, so no fresher than the daemon's
    /// sampling cadence (`closeConfirmationReason` holds why that is acceptable).
    /// Its own lock rather than the work queue because the one caller that cannot
    /// wait — the close confirmation, asked on the main thread the instant the
    /// user clicks — must read it without a hop.
    private let informationLock = NSLock()
    private var latestInformationLocked: Termiod.SessionInformation?
    /// The device's final word, from the exit event. Kept **apart** from the live
    /// cache rather than overwriting it: it is recorded on the reader thread while
    /// the link is still registered, so merging the two would put a dead session's
    /// blank sample in front of a close confirmation about a running one.
    private var finalInformationLocked: Termiod.SessionInformation?

    /// What the device last said about this session while it was running. `nil`
    /// once nothing has pushed a roster row — never the exit row.
    var latestInformation: Termiod.SessionInformation? {
        informationLock.lock()
        defer { informationLock.unlock() }
        return latestInformationLocked
    }

    /// Raw PTY bytes from the daemon, fed straight to the surface. Called on
    /// the reader thread; the consumer (`InMemoryTerminalSession.receive`) is
    /// thread-safe.
    ///
    /// Never called directly: everything goes through `deliverOutput`, which is
    /// where a keyframe waiting for its grid holds the stream in order.
    var onOutput: ((Data) -> Void)?
    /// Fired on the main queue once the handshake reveals which device this
    /// session actually runs on. A session knows its *route* from the start but
    /// cannot know its *device* until something answers — this is that moment.
    var onDevice: ((TermiodDevice) -> Void)?
    /// Fired on the main queue with the daemon's own id for the session this
    /// attach resolved to — minted fresh per creation, never reused. Captured
    /// off the attach reply so a respawn learns its new identity the moment the
    /// attach lands, not a roster refresh later: the closed-session journal
    /// records this id on destroy, and the window in which a close would
    /// journal a stale or missing one should be as small as the protocol allows.
    var onDaemonSessionID: ((String) -> Void)?
    /// Fired once on the main queue when the daemon **answered and refused** —
    /// a cwd that does not exist, a rejected handshake, a spawn it would not
    /// perform. Distinct from `onConnectionLost` because the daemon is right
    /// there and there is no session: telling the user their work is "still
    /// running" would be a different lie from the one this file set out to fix.
    /// Carries the daemon's own words, which name the cause.
    var onStartRefused: ((String) -> Void)?
    /// Fired on the main queue when the *connection* ends without the session
    /// having ended: the daemon went away, the SSH pipe broke, the network
    /// dropped. Deliberately not `onExit` — the child is almost certainly still
    /// running, which is the entire point of it living in a daemon, and
    /// reporting an exit for it invents a status the process never produced and
    /// parks the pane over an error that does not exist.
    ///
    /// Not a dead end either: the link is already retrying when this arrives,
    /// and the count of consecutive failed attempts rides along so the UI can
    /// tell a blip (say so quietly, once) from a box that is simply gone.
    var onConnectionLost: ((Int) -> Void)?
    /// Fired on the main queue when a retry got back in — the session is live
    /// in the pane again, repainted from the attach snapshot.
    var onReattached: (() -> Void)?
    /// Fired once on the main queue with the exit status, elapsed milliseconds
    /// since this link started (the daemon does not report the child's true
    /// runtime; elapsed-since-attach serves ghostty's abnormal-exit heuristic the
    /// same way), and the device's final word on the session when it sent one.
    var onExit: ((Int32, UInt64, Termiod.SessionInformation?) -> Void)?
    /// The device's revised description of this session, on the main queue, every
    /// time the daemon pushes one: foreground argv, the child's cwd, whether a job
    /// is running. Facts only — what they mean is decided on this side.
    var onInformation: ((Termiod.SessionInformation) -> Void)?
    /// The session's workstream status as the host reports it (`working`,
    /// `needs_you`, …) with the workstream title when one rides along. Fired on
    /// the main queue for every `E status`.
    ///
    /// This is the only status channel a *remote* agent has: hooks on a VPS
    /// cannot reach this Mac's control socket, so they report to the daemon that
    /// owns the session and it fans the event down every attachment. The host
    /// names the state and nothing more — which dot, which words, and whether a
    /// notification fires stay entirely on this side.
    var onStatus: ((Termiod.StatusPayload) -> Void)?
    /// The device's one `stalled` signal for this session. Watch-plane only —
    /// the status stays `working`, and the sidebar and menu bar are untouched.
    var onStalled: ((Termiod.StalledPayload) -> Void)?
    /// Whether this client currently holds the write token, on the main queue,
    /// on every genuine change. The link already gates its own `R` frames on
    /// this; the callback is for the UI that has to say "read-only" out loud.
    var onWriter: ((Bool) -> Void)?
    /// The PTY's actual grid, on the main queue: once from `attached` and then
    /// on every `E resized`. While another client holds the token this is the
    /// grid the bytes are wrapped for, and the surface that shows them has to
    /// be laid out at it — see `SessionRuntime.sharedGrid`.
    var onSharedGrid: ((TerminalGrid) -> Void)?
    /// Whether this session's host sizes by policy, from the handshake. A pane
    /// on an older host must not letterbox: there the writer's grid is the
    /// size, so a difference is an unanswered declaration rather than another
    /// viewer, and pinning to it never resolves.
    var onSizesByPolicy: ((Bool) -> Void)?

    /// `rendering` is whether there is a screen in front of this attachment
    /// when it arrives. Usually there is — a pane is made because it is about
    /// to be shown — but the Mac also makes surfaces for sessions nobody is
    /// showing, and the attach frame is where one says so.
    /// Whether this link asks for the `vt_stream` plane. Only a pane does: the
    /// phone bridge forwards raw bytes to a surface of its own.
    private let offersStream: Bool
    /// Whether this link offers `vt_answers`: a Mac pane, which sends its
    /// answers and routes every reply its surface makes through
    /// `sendDeviceReport`. The companion's bridge does not: the phone's theme
    /// is not the Mac's, so the phone answers for itself.
    private let offersAnswers: Bool
    /// Set when the daemon refused the plane; the link stays on keyframes.
    private var streamRefused = false
    /// termiod granted `vt_answers` on this connection.
    private var hostAnswersGranted = false
    /// Whether termiod sends Option as Alt itself (`option_as_alt`). False
    /// until a host has said so, so a key typed while attaching is sent as
    /// an older host takes it. Under `inputLock`: the pane reads it on the
    /// main thread.
    private var hostEncodesOptionAsAlt = false

    var encodesOptionAsAlt: Bool {
        inputLock.lock()
        defer { inputLock.unlock() }
        return hostEncodesOptionAsAlt
    }
    /// termiod answers this session's queries with this pane's answers on
    /// this connection, so the surface's own replies are dropped, until
    /// `vt_stale` hands answering back. Only once answers have gone out: a
    /// pane that sent none answers for itself. Work-queue state.
    private var hostAnswers = false
    private var hostAnswersStale = false
    /// What termiod answers with while this pane writes. Work-queue state.
    private var answersToSend: Termiod.HostAnswers?
    /// The client terminal while the link is on the `vt_stream` plane, replaced
    /// by every native snapshot. Lock-guarded: the reader thread swaps it and
    /// the view reads it each frame.
    private let streamLock = NSLock()
    private var streamTerminalLocked: TermiodStreamTerminal?
    private var streamingLocked = false
    private var streamThemeLocked: TermiodStreamTerminal.Theme?
    /// Where the stream terminal stands (`vt_resume`): set by `stream_position`
    /// after a snapshot, advanced by the reader as it writes each byte and
    /// applies each marker, and offered back on a reattach. Nil while the
    /// terminal follows no position termiod named.
    private let resumeLock = NSLock()
    private var resumePositionLocked: Termiod.ResumePosition?
    /// Reader-thread state: where a resumed stream's live output begins, and
    /// whether the frame being written lies before it. A query in a replayed
    /// frame was asked while this link was away; answering it now would type
    /// the answer into whatever the program is reading.
    private var replayBytesLeft: UInt64 = 0
    private var replayMarkersLeft: UInt64 = 0
    /// Set by the reader while it applies the replay, read by the stream
    /// terminal's reply and signal callbacks, which `setTheme` can also reach
    /// from the main thread.
    private let replayLock = NSLock()
    private var writingReplayLocked = false
    private var writingReplay: Bool {
        get { replayLock.lock(); defer { replayLock.unlock() }; return writingReplayLocked }
        set { replayLock.lock(); writingReplayLocked = newValue; replayLock.unlock() }
    }
    private var streamScrollbackLocked: Int?
    /// Whether the last handshake put this link on the `vt_stream` plane, on
    /// the main thread. The pane mounts the stream view while it is true.
    var onStreaming: ((Bool) -> Void)?
    /// What the program told the stream pane's terminal that the app acts on
    /// (`TermiodStreamTerminal.Signal`), on the main thread: what the embedded
    /// surface publishes for a pane that is not streaming.
    var onStreamSignal: ((TermiodStreamTerminal.Signal) -> Void)?
    /// The title and directory last reported, kept across attaches: a new
    /// terminal reports what its snapshot carries, and only a change is news,
    /// as the embedded surface's `removeDuplicates` makes it.
    private var reportedTitle: String?
    private var reportedDirectory: String?
    /// An OSC 52 copy on its way to the pasteboard, which a read that
    /// follows it in the stream must already see.
    private var unwrittenCopy: String?
    private let signalLock = NSLock()

    private func pendingCopy() -> String? {
        signalLock.withLock { unwrittenCopy }
    }

    /// Called on the reader thread, from inside the terminal's `write`.
    private func deliverStreamSignal(_ signal: TermiodStreamTerminal.Signal) {
        let news: Bool = signalLock.withLock {
            switch signal {
            case .title(let title):
                guard reportedTitle != title else { return false }
                reportedTitle = title
            case .workingDirectory(let path):
                guard reportedDirectory != path else { return false }
                reportedDirectory = path
            case .clipboard(let text):
                unwrittenCopy = text
            case .bell, .notification:
                break
            }
            return true
        }
        guard news else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            onStreamSignal?(signal)
            if case .clipboard(let text) = signal {
                signalLock.withLock { if unwrittenCopy == text { unwrittenCopy = nil } }
            }
        }
    }

    var streamTerminal: TermiodStreamTerminal? {
        streamLock.lock()
        defer { streamLock.unlock() }
        return streamingLocked ? streamTerminalLocked : nil
    }

    var isStreaming: Bool {
        streamLock.lock()
        defer { streamLock.unlock() }
        return streamingLocked
    }

    /// The theme every client terminal resolves colors against, applied to the
    /// current one now and to each one a later attach decodes.
    ///
    /// Held under `streamLock` throughout, as is a snapshot's publication, so
    /// a theme change and a terminal swap cannot interleave and leave the new
    /// terminal on the old theme. The order is always `streamLock`, then the
    /// terminal's own lock.
    func setStreamTheme(_ colors: TermiodStreamTerminal.Theme) {
        streamLock.lock()
        defer { streamLock.unlock() }
        // Each view mounted for the pane hands its theme over again; the
        // current terminal already has it.
        guard streamThemeLocked != colors else { return }
        streamThemeLocked = colors
        do {
            try streamTerminalLocked?.setTheme(colors)
        } catch {
            Log.termiod.error("stream colors: \(String(describing: error), privacy: .public)")
        }
    }

    /// The Scrollback setting in bytes, kept like the theme: under
    /// `streamLock`, and applied to each terminal a snapshot replaces.
    func setStreamScrollback(bytes: Int) {
        streamLock.lock()
        defer { streamLock.unlock() }
        guard streamScrollbackLocked != bytes else { return }
        streamScrollbackLocked = bytes
        do {
            try streamTerminalLocked?.setScrollbackLimit(bytes: bytes)
        } catch {
            Log.termiod.error("stream scrollback: \(String(describing: error), privacy: .public)")
        }
    }

    /// What termiod answers this session's queries with while this pane
    /// writes: the embedded surface's terminal name and the pane's theme.
    func setHostAnswers(_ answers: Termiod.HostAnswers) {
        workQueue.async { [self] in
            guard answersToSend != answers else { return }
            answersToSend = answers
            sendAnswersLocked()
        }
    }

    private func sendAnswersLocked() {
        guard hostAnswersGranted, attached, let answers = answersToSend, let transport else { return }
        do {
            try writeFrameLocked(transport, kind: .event, payload: try answers.payload())
            hostAnswers = true
        } catch {
            handleWriteFailureLocked(error, context: "answers")
        }
    }

    /// The pane cannot draw this plane (no Metal renderer): attach again on
    /// keyframes, which the embedded surface can show.
    func abandonStream() {
        workQueue.async { [self] in
            guard !streamRefused else { return }
            streamRefused = true
            // Not attached — between attempts, or after the process exited —
            // there is nothing to reattach; the next attempt, if any, asks for
            // keyframes, and the pane leaves the stream view now.
            guard attached else {
                setStreaming(false)
                if attaching {
                    cancelInFlightTransport()
                }
                return
            }
            teardownLocked()
            scheduleReattachLocked()
        }
    }

    private func advanceResume(bytes: Int = 0, markers: UInt64 = 0) {
        resumeLock.lock()
        resumePositionLocked?.offset += UInt64(bytes)
        resumePositionLocked?.markers += markers
        resumeLock.unlock()
    }

    private func setResumePosition(_ position: Termiod.ResumePosition?) {
        resumeLock.lock()
        resumePositionLocked = position
        resumeLock.unlock()
    }

    private var resumePosition: Termiod.ResumePosition? {
        resumeLock.lock()
        defer { resumeLock.unlock() }
        return resumePositionLocked
    }

    private func setStreaming(_ streaming: Bool) {
        if !streaming { setResumePosition(nil) }
        streamLock.lock()
        let changed = streamingLocked != streaming
        streamingLocked = streaming
        if !streaming { streamTerminalLocked = nil }
        streamLock.unlock()
        guard changed else { return }
        DispatchQueue.main.async { [self] in onStreaming?(streaming) }
    }

    /// What XTVERSION names in a stream pane: the embedded surface's Ghostty.
    private static let xtversion = "ghostty \(embeddedGhosttyVersion())"

    /// A native snapshot: the session's whole state, decoded into a terminal
    /// that replaces the previous one. Called on the reader thread, so every
    /// byte after it reaches the new terminal.
    ///
    /// Returns false when it could not be decoded. The reader must then stop:
    /// the connection is being replaced, and nothing more it reads may land.
    private func receiveStreamSnapshot(_ native: Data) -> Bool {
        do {
            let terminal = try TermiodStreamTerminal(
                nativeSnapshot: native,
                xtversion: Self.xtversion,
                onReply: { [weak self] reply in
                    if self?.writingReplay == true { return }
                    // Answering is the writer's job alone (`TerminalDeviceReport`),
                    // which `sendDeviceReport` enforces.
                    self?.sendDeviceReport(reply)
                },
                onSignal: { [weak self] signal in
                    // A copy replayed from the gap would overwrite whatever the
                    // person copied since.
                    if case .clipboard = signal, self?.writingReplay == true { return }
                    self?.deliverStreamSignal(signal)
                },
                // What the embedded surface serves: a copied file is its path.
                // A copy the program made a moment ago that the main thread has
                // not written yet is what it reads back, in stream order.
                readClipboard: { [weak self] in
                    if let copy = self?.pendingCopy() { return copy }
                    return NSPasteboard.general.terminalPasteText()
                }
            )
            streamLock.lock()
            defer { streamLock.unlock() }
            if let colors = streamThemeLocked {
                try terminal.setTheme(colors)
                terminal.reportColorSchemeIfSubscribed()
            }
            if let bytes = streamScrollbackLocked { try terminal.setScrollbackLimit(bytes: bytes) }
            streamTerminalLocked = terminal
            return true
        } catch {
            Log.termiod.error("""
            native snapshot on \(self.sessionName, privacy: .public) undecodable: \
            \(String(describing: error), privacy: .public)
            """)
            // Bytes after it have no terminal to land in, so this plane cannot
            // continue: attach again on keyframes.
            workQueue.async { [self] in
                streamRefused = true
                teardownLocked()
                scheduleReattachLocked()
            }
            return false
        }
    }

    init(sessionName: String,
         specification: Termiod.CreateSpecification,
         route: TermiodRoute = .local,
         rows: Int,
         cols: Int,
         rendering: Bool = true,
         offersStream: Bool = false,
         offersAnswers: Bool = false,
         writeTimeout: Duration = TermiodSessionLink.defaultWriteTimeout,
         detachTimeout: Duration = TermiodSessionLink.defaultDetachTimeout,
         transportOpener: (@Sendable (TermiodRoute, Bool) throws -> Termiod.Transport)? = nil) {
        self.sessionName = sessionName
        self.specification = specification
        self.route = route
        self.rendering = rendering
        self.offersStream = offersStream
        self.offersAnswers = offersAnswers
        self.writeTimeout = writeTimeout
        self.detachTimeout = detachTimeout
        self.transportOpener = transportOpener ?? { route, resuming in
            resuming
                ? try Termiod.Transport.openAfterLostConnection(route)
                : try Termiod.Transport.openForAttach(route)
        }
        let grid = TerminalGrid(rows: UInt16(clamping: rows), cols: UInt16(clamping: cols))
        viewportGrid = grid
        // `rows`/`cols` are the size this attachment asks for, not one the
        // surface has been laid out at. Seeding the hold with them let the
        // attach keyframe paint into a surface still at its creation frame
        // whenever the guess matched the session, which on every relaunch it
        // does — and a matching guess also meant no repaint was ever armed.
        surfaceGrid = nil
        hold = TerminalKeyframeHold()
    }

    /// Kicks off connect → hello → attach in the background. The caller wires
    /// `onOutput`/`onExit` first; input arriving meanwhile is buffered.
    func start() {
        workQueue.async { [self] in attemptAttachLocked() }
    }

    private struct AttachOutcome: Sendable {
        let channel: Termiod.Transport
        let handshake: Termiod.Handshake
        let attachedPayload: Termiod.AttachedPayload
        let requested: TerminalGrid
        let declaredRendering: Bool
        let streamGranted: Bool
        let answersSentWithAttach: Bool
        let resuming: Bool
    }

    private enum AttachResult: Sendable {
        case connected(AttachOutcome)
        case fallbackToKeyframes
    }

    /// Must run on `workQueue`. Snapshots attach parameters and runs the
    /// blocking connect → hello → attach handshake on `connectQueue`, so
    /// `workQueue` stays responsive to keystrokes, viewport updates, and
    /// `detach()` while dialing.
    private func attemptAttachLocked() {
        reattachPending = false
        // `attached` or `attaching` here is a timer firing behind a `retryNow`
        // that already got in or is actively dialing.
        guard !retired, !attached, !attaching else { return }
        attaching = true
        reattachGeneration &+= 1
        let generation = reattachGeneration
        let resuming = connectionLostDelivered
        let offering = offersStream && !streamRefused
        let answersSnapshot = offersAnswers ? answersToSend : nil
        let requested = viewportGrid
        let currentRendering = rendering
        let resumeSnapshot = offering && streamTerminal != nil ? resumePosition : nil

        closed = false
        isWriter = false
        claimingWriter = false
        clientID = nil
        sentViewport = nil
        inputLock.lock()
        hostEncodesOptionAsAlt = false
        inputLock.unlock()

        connectQueue.async { [self] in
            guard !retired else {
                finishAttachAborted(generation: generation)
                return
            }
            var openedChannel: Termiod.Transport?
            do {
                let channel = try transportOpener(route, resuming)
                openedChannel = channel
                let alreadyRetired: Bool = lifecycleLock.withLock {
                    if retiredFlag { return true }
                    inFlightTransport = channel
                    return false
                }
                if alreadyRetired {
                    channel.cancel()
                    finishAttachAborted(generation: generation)
                    return
                }
                let result = try performAttach(
                    channel: channel,
                    offering: offering,
                    answersSnapshot: answersSnapshot,
                    requested: requested,
                    currentRendering: currentRendering,
                    resumeSnapshot: resumeSnapshot,
                    resuming: resuming
                )
                clearInFlightTransport(channel)
                workQueue.async { [self] in
                    completeAttachLocked(result, generation: generation)
                }
            } catch {
                if let openedChannel {
                    clearInFlightTransport(openedChannel)
                    openedChannel.cancel()
                }
                workQueue.async { [self] in
                    failAttachLocked(error, generation: generation)
                }
            }
        }
    }

    /// Runs on `connectQueue`. Executes the blocking `hello` and `attach`
    /// exchange using `channel.cancelReadDescriptor` so `detach()` can abort
    /// it immediately.
    private func performAttach(
        channel: Termiod.Transport,
        offering: Bool,
        answersSnapshot: Termiod.HostAnswers?,
        requested: TerminalGrid,
        currentRendering: Bool,
        resumeSnapshot: Termiod.ResumePosition?,
        resuming: Bool
    ) throws -> AttachResult {
        let handshake = try Termiod.performHello(
            channel, role: "attach",
            caps: Termiod.attachCapabilities
                + (offering ? [
                    Termiod.streamCapability,
                    Termiod.inputCapability,
                    Termiod.binaryInputCapability,
                    Termiod.resumeCapability,
                    Termiod.optionAsAltCapability,
                ] : [])
                // Only with answers to give: a pane whose theme did not
                // resolve answers for itself, or both would answer.
                + (answersSnapshot != nil ? [Termiod.answersCapability] : []),
            interruptDescriptor: channel.cancelReadDescriptor)
        // A daemon that streams but does not take input events has already
        // put this connection on the stream plane, so the link cannot
        // pretend otherwise: it attaches again, on keyframes.
        if offering, handshake.capabilities.contains(Termiod.streamCapability),
           !handshake.capabilities.contains(Termiod.inputCapability) {
            Log.termiod.info("""
            \(self.sessionName, privacy: .public): host streams without input events; \
            attaching on keyframes
            """)
            channel.cancel()
            return .fallbackToKeyframes
        }
        // Published only once the attach succeeds: a refused start has no
        // stream to show, and the pane must stay where its error is.
        let streamGranted = offering && handshake.capabilities.contains(Termiod.streamCapability)
        let sizesByPolicy = handshake.capabilities.contains(Termiod.viewportCapability)
        let answersGranted = handshake.capabilities.contains(Termiod.answersCapability)
        // A spec that names an agent command must not reach a host that
        // predates the field: the host would drop it and spawn a plain
        // shell, and a pane labeled Claude Code holding someone's login
        // shell is worse than a pane that says why it refused.
        if specification.command != nil,
           !handshake.capabilities.contains(Termiod.spawnCommandCapability) {
            throw TermiodClientError.requestFailed(localized(
                "This device’s termiod is too old to launch agents. Set up the device again in Settings › Machines."))
        }
        // An old host has no rendering concept at all — it reads every
        // attachment as one somebody is looking at, and there is no
        // form of this frame that tells it otherwise.
        let declaredRendering = sizesByPolicy ? currentRendering : true
        let answersWithAttach = answersGranted ? answersSnapshot : nil
        // Only with the terminal that position describes still here: the
        // bytes termiod replays continue it, and nothing else.
        let resume = streamGranted && handshake.capabilities.contains(Termiod.resumeCapability)
            ? resumeSnapshot : nil
        let payload = try Termiod.attachPayload(
            target: sessionName,
            specification: specification,
            rows: requested.rows,
            cols: requested.cols,
            rendering: declaredRendering,
            answers: answersWithAttach,
            resume: resume
        )
        try Termiod.writeFrame(
            channel.writeDescriptor, kind: .control, payload: payload,
            timeout: writeTimeout, interruptDescriptor: channel.cancelReadDescriptor)
        let reply = try Termiod.readFrame(
            channel.readDescriptor, interruptDescriptor: channel.cancelReadDescriptor)
        guard reply.kind == .control else {
            throw TermiodClientError.handshakeRejected("attach was not acknowledged")
        }
        let acknowledgement = try Termiod.decodeControl(reply.payload)
        // A refusal names its own cause — the directory that is not
        // there, the spawn it would not perform. Carrying that message
        // instead of a generic one is the whole reason the refusal is
        // told apart from a lost connection: the pane can say *why*
        // rather than only that something failed.
        if case .error(let refusal) = acknowledgement {
            throw TermiodClientError.requestFailed(refusal.message)
        }
        guard case .attached(let attachedPayload) = acknowledgement else {
            throw TermiodClientError.handshakeRejected("attach was not acknowledged")
        }
        return .connected(AttachOutcome(
            channel: channel,
            handshake: handshake,
            attachedPayload: attachedPayload,
            requested: requested,
            declaredRendering: declaredRendering,
            streamGranted: streamGranted,
            answersSentWithAttach: answersWithAttach != nil,
            resuming: resuming
        ))
    }

    private func finishAttachAborted(generation: Int) {
        workQueue.async { [self] in
            guard generation == reattachGeneration else { return }
            attaching = false
            closed = true
        }
    }

    /// Must run on `workQueue`. Commits a completed handshake from `connectQueue`.
    private func completeAttachLocked(_ result: AttachResult, generation: Int) {
        guard generation == reattachGeneration else {
            if case .connected(let outcome) = result { outcome.channel.cancel() }
            return
        }
        attaching = false
        switch result {
        case .fallbackToKeyframes:
            streamRefused = true
            teardownLocked()
            guard !retired else { return }
            attemptAttachLocked()
            return
        case .connected(let outcome):
            if outcome.streamGranted, streamRefused {
                outcome.channel.cancel()
                teardownLocked()
                guard !retired else { return }
                attemptAttachLocked()
                return
            }
            let accepted: Bool = lifecycleLock.withLock {
                if retiredFlag { return false }
                activeTransport = outcome.channel
                return true
            }
            guard accepted else {
                outcome.channel.cancel()
                closed = true
                return
            }
            let channel = outcome.channel
            let handshake = outcome.handshake
            let attachedPayload = outcome.attachedPayload
            transport = channel
            usesBinaryInput = handshake.capabilities.contains(Termiod.binaryInputCapability)
            clientID = handshake.clientID
            hostSizesByPolicy = handshake.capabilities.contains(Termiod.viewportCapability)
            hostAnswersGranted = handshake.capabilities.contains(Termiod.answersCapability)
            let encodesOptionAsAlt = handshake.capabilities.contains(Termiod.optionAsAltCapability)
            inputLock.lock()
            hostEncodesOptionAsAlt = encodesOptionAsAlt
            inputLock.unlock()
            hostAnswers = false
            hostAnswersStale = false
            let sizesByPolicy = hostSizesByPolicy
            DispatchQueue.main.async { [self] in onSizesByPolicy?(sizesByPolicy) }
            let device = handshake.device
            DispatchQueue.main.async { [self] in onDevice?(device) }

            attached = true
            Termiod.Transport.prepareNextAttach(route)
            setStreaming(outcome.streamGranted)
            isWriter = attachedPayload.writer
            // Sent with the attach, so termiod had them before it granted the
            // token, and once more as an event, which a termiod that predates
            // the attach field still reads (and picks up any answers that
            // arrived while dialing).
            if outcome.answersSentWithAttach || (hostAnswersGranted && answersToSend != nil) {
                sendAnswersLocked()
            }
            guard attached else { return }
            DispatchQueue.main.async { [self] in
                onDaemonSessionID?(attachedPayload.sessionId)
            }
            // The initial state has to be announced too, not just later
            // changes: a client that attaches as an observer, or that opens
            // a session a phone is already holding, is read-only from its
            // first frame and has to be able to say so. `applyWriter` only
            // ever fires on a transition, so nothing else covers this.
            DispatchQueue.main.async { [self] in onWriter?(attachedPayload.writer) }
            // `attached` reports the size the session settled at once this
            // attachment's viewport was counted — the daemon applies the
            // policy before it answers — so this is the grid the bytes
            // arriving on this channel are already wrapped for.
            let sharedGrid = TerminalGrid(
                rows: attachedPayload.rows, cols: attachedPayload.cols)
            authoritativeGrid = sharedGrid
            DispatchQueue.main.async { [self] in onSharedGrid?(sharedGrid) }
            // The attach control carried this viewport and whether anyone
            // is in front of it, so the daemon has already counted both;
            // re-sending them would be a barrier for nothing.
            sentViewport = (outcome.requested, outcome.declaredRendering)
            repaintPending = sharedGrid != surfaceGrid
            let currentRendering = hostSizesByPolicy ? rendering : true
            if viewportGrid != outcome.requested || currentRendering != outcome.declaredRendering {
                if viewportImmediate, currentRendering {
                    viewportGeneration &+= 1
                    flushViewportLocked()
                } else {
                    scheduleViewportLocked()
                }
            }
            Log.termiod.info("""
            attached session=\(self.sessionName, privacy: .public) \
            device=\(device.id, privacy: .public) \
            route=\(self.route.description, privacy: .public) \
            writer=\(attachedPayload.writer, privacy: .public) \
            caps=\(handshake.capabilities.sorted().joined(separator: ","), privacy: .public) \
            \(attachedPayload.rows, privacy: .public)x\(attachedPayload.cols, privacy: .public)
            """)
            do {
                // Only a writer may inject the keystrokes buffered during connect;
                // an observer's input would be rejected frame-by-frame by the
                // daemon. (This client always attaches `interact` today, so it is
                // normally the writer — this keeps it correct if observe is used.)
                if isWriter {
                    for input in pendingInput {
                        switch input {
                        case .bytes(let data): try sendDataLocked(data)
                        // Only the stream plane encodes events; a link that came
                        // back on keyframes has no encoder at the far end.
                        case .event(let event) where streamingNow: try sendEventLocked(event)
                        case .event:
                            // Typed into a stream pane while it fell back to
                            // keyframes: the embedded surface encodes for itself,
                            // and this event names a key, not bytes.
                            Log.termiod.info("\(self.sessionName, privacy: .public): dropped an input event typed during a fallback to keyframes")
                        }
                    }
                }
                // Whether or not this attachment holds the token: termiod keeps a
                // non-writer's focus and reports it when that pane takes over.
                if streamingNow, let focused = lastFocusLocked {
                    try sendEventLocked(.focus(focused))
                }
            } catch {
                pendingInput.removeAll(keepingCapacity: false)
                handleWriteFailureLocked(error, context: "pending input flush")
                return
            }
            pendingInput.removeAll(keepingCapacity: false)
            startReader(channel)
            // Back on the fast burst for whatever the *next* outage turns out
            // to be, and the outage just ended is reported as ended — the
            // attach reply came with a snapshot, so the screen in the pane is
            // the session's current one, not the one it froze on.
            policy.reset()
            if outcome.resuming {
                connectionLostDelivered = false
                Log.termiod.info("reattached \(self.sessionName, privacy: .public)")
                DispatchQueue.main.async { [self] in onReattached?() }
            }
        }
    }

    /// Must run on `workQueue`. Handles a failed connect/handshake from `connectQueue`.
    private func failAttachLocked(_ error: Error, generation: Int) {
        guard generation == reattachGeneration else { return }
        attaching = false
        guard !retired else {
            teardownLocked()
            return
        }
        Log.termiod.error("""
        attach session=\(self.sessionName, privacy: .public) failed: \
        \(error.localizedDescription, privacy: .public)
        """)
        teardownLocked()
        // Three outcomes, not two. Widening this arm to "lost
        // connection" was too coarse: it also catches a daemon that is
        // perfectly reachable and said no, and reporting that as a
        // session still running elsewhere is its own lie.
        switch error {
        case TermiodClientError.handshakeRejected(let message),
             TermiodClientError.requestFailed(let message):
            setStreaming(false)
            deliverStartRefusedLocked(message)
        default:
            // Could not reach it, or it stopped talking mid-handshake.
            // Same class as losing it mid-session; neither carries an
            // exit status — and neither is final, so it is retried.
            scheduleReattachLocked()
        }
    }

    private func clearInFlightTransport(_ channel: Termiod.Transport) {
        lifecycleLock.lock()
        if inFlightTransport === channel {
            inFlightTransport = nil
        }
        lifecycleLock.unlock()
    }

    private func cancelInFlightTransport() {
        let inFlight: Termiod.Transport? = lifecycleLock.withLock {
            let current = inFlightTransport
            inFlightTransport = nil
            return current
        }
        inFlight?.cancel()
    }

    func send(_ data: Data) {
        guard !data.isEmpty else { return }
        workQueue.async { [self] in
            guard !closed else { return }
            guard attached else {
                pendingInput.append(.bytes(data))
                return
            }
            do {
                // Typing is what claims the token: the size and the write both
                // follow the device whose user is actually at the keyboard.
                // Typing is the *only* thing that
                // moves the token — attaching does not, or a phone merely
                // looking at this session would mute this window and pull the
                // PTY down to its own width.
                //
                // Ordering is safe: frames on one connection are processed in
                // order, so the claim is resolved before the input behind it is
                // tested against it.
                if !isWriter { try claimWriterLocked() }
                try sendDataLocked(data)
            } catch {
                handleWriteFailureLocked(error, context: "input write")
            }
        }
    }

    /// Input on the `vt_stream` plane, as an event termiod encodes against its
    /// own VT (`Termiod.InputEvent`). Typing claims the token as `send` does;
    /// a focus change does not, and termiod reports only the writer's.
    func sendInput(_ event: Termiod.InputEvent) {
        if case .paste(let text, false) = event, text.utf8.count > Termiod.InputEvent.pastePieceBytes {
            // Each piece fits, so none comes back here.
            for piece in Termiod.InputEvent.pastePieces(text) { sendInputEvent(piece) }
            return
        }
        sendInputEvent(event)
    }

    private func sendInputEvent(_ event: Termiod.InputEvent) {
        let typing = event.claimsWriter
        workQueue.async { [self] in
            // Kept for every attach, even between them: a pane that already
            // has focus says so once, and a program that asks after a
            // reconnect must hear the pane's focus as it is now.
            if case .focus(let focused) = event { lastFocusLocked = focused }
            guard !closed else { return }
            guard attached else {
                if case .focus = event { return }
                pendingInput.append(.event(event))
                return
            }
            guard streamingNow else { return }
            do {
                // As `send` claims only for bytes: a modifier pressed on its
                // way to a shortcut, a release or a composing key moves
                // nothing, and termiod drops those from a non-writer.
                if typing, !isWriter { try claimWriterLocked() }
                try sendEventLocked(event)
            } catch {
                handleWriteFailureLocked(error, context: "input event")
            }
        }
    }

    private var streamingNow: Bool {
        streamLock.lock()
        defer { streamLock.unlock() }
        return streamingLocked
    }

    private func writeFrameLocked(
        _ transport: Termiod.Transport,
        kind: Termiod.FrameKind,
        payload: Data,
        timeout: Duration? = nil
    ) throws {
        try Termiod.writeFrame(
            transport.writeDescriptor,
            kind: kind,
            payload: payload,
            timeout: timeout ?? writeTimeout,
            interruptDescriptor: transport.cancelReadDescriptor
        )
    }

    /// A failed or timed-out write leaves a wedged or half-framed connection:
    /// tear it down and let the reconnect loop recover instead of stalling
    /// subsequent keystrokes behind a dead pipe.
    private func handleWriteFailureLocked(_ error: Error, context: String) {
        Log.termiod.error("""
        \(context, privacy: .public) to \(self.sessionName, privacy: .public) failed: \
        \(error.localizedDescription, privacy: .public)
        """)
        guard error is TermiodClientError, !closed else { return }
        teardownLocked()
        guard !retired, !exitDelivered else { return }
        scheduleReattachLocked()
    }

    private func sendEventLocked(_ event: Termiod.InputEvent) throws {
        guard let transport else { return }
        if usesBinaryInput {
            try writeFrameLocked(transport, kind: .input, payload: event.binaryPayload())
        } else {
            try writeFrameLocked(transport, kind: .event, payload: try event.payload())
        }
    }

    /// Takes the write token for this attachment because its user is now here.
    ///
    /// Typing claims it implicitly (`send`), which covers the Mac: a window is
    /// attached to every session it has a pane for, so nothing short of the
    /// keyboard distinguishes the session being *used* from the fifteen sitting
    /// behind it. A phone is the other shape — it attaches to the one session
    /// its user just opened — and needs to say so out loud, because until it
    /// holds the token its screen is painted for somebody else's grid.
    ///
    /// The grant arrives as `writer_changed`. Nothing else rides it: the token
    /// carries no size, so there is nothing to send here beyond the claim.
    func claimWriter() {
        workQueue.async { [self] in
            guard !closed, attached, !isWriter else { return }
            do {
                try claimWriterLocked()
            } catch {
                handleWriteFailureLocked(error, context: "claiming the write token")
            }
        }
    }

    /// A reply this client's libghostty generated to a host query (DA, DSR,
    /// XTVERSION, a colour query). It goes through only while this client is
    /// the writer, and it never claims: the host asked its terminal one
    /// question, and the writer's surface is that terminal. An observer's
    /// answer would arrive as a late duplicate in the agent's input line — and,
    /// through `send`, would take the token and drag the PTY back to this
    /// window's grid every time the agent probed. That silent tug-of-war was
    /// the resize storm two devices watching one session used to produce.
    func sendDeviceReport(_ data: Data) {
        guard !data.isEmpty else { return }
        workQueue.async { [self] in
            guard !closed, attached, isWriter else { return }
            // termiod answered it already; replies it does not make still go.
            if hostAnswers, !hostAnswersStale, TerminalDeviceReport.isHostAnswered(data) { return }
            do {
                try sendDataLocked(data)
            } catch {
                handleWriteFailureLocked(error, context: "device report")
            }
        }
    }

    /// Declares how much of a session this pane could show.
    ///
    /// Measured from the pane, not read back off the surface, and sent whether
    /// or not this client holds the write token. The daemon sizes the session to
    /// the viewport of whichever screen someone is in front of, and a pane that
    /// just changed shape is one somebody has their hands on. Who may *type* is
    /// a separate question, and answering it here is what used to turn a stray
    /// byte into a resize loop
    /// (`docs/design/20260901-pty-size-is-not-the-write-token.md`).
    /// `userDriven` is whether a person had their hands on the geometry at the
    /// moment it was measured, which decides the cadence below. Sampled by the
    /// caller rather than read from `GeometryDragTracker` here: this runs on
    /// `workQueue`, a drag is an AppKit fact, and the two are not the same
    /// instant.
    func setViewport(rows: Int, cols: Int, userDriven: Bool = false, immediate: Bool = false) {
        let size = TerminalGrid(rows: UInt16(clamping: rows), cols: UInt16(clamping: cols))
        workQueue.async { [self] in
            // Record the geometry even while disconnected so the next attach
            // declares it; the view deduplicates by `lastViewport` and will not
            // re-report an unchanged frame after reconnect.
            guard viewportGrid != size else { return }
            viewportGrid = size
            viewportIsUserDriven = userDriven
            viewportImmediate = immediate
            guard !closed, attached else { return }
            if immediate, !userDriven {
                viewportGeneration &+= 1
                flushViewportLocked()
            } else {
                scheduleViewportLocked()
            }
        }
    }

    /// Sends the pending viewport now instead of on its timer, for the end of a
    /// drag.
    ///
    /// The streaming cadence leads — it writes a frame and starts a 150ms
    /// window — so the last size of a drag is routinely still sitting on a
    /// timer when the user lets go. Without this the settling declaration waits
    /// out that window, or worse falls back to the 400ms debounce once the drag
    /// flag clears, and the pane spends a third of a second showing a grid the
    /// session no longer has. Costs nothing when there is nothing pending:
    /// `sendViewportLocked` skips a declaration the daemon already holds.
    func flushViewport() {
        workQueue.async { [self] in
            guard !closed, attached else { return }
            viewportGeneration &+= 1
            flushViewportLocked()
        }
    }

    /// Whether this pane is on screen. A hidden pane is not rendering and stops
    /// counting toward the session's size; showing it again puts its viewport
    /// back in the running. Passing `viewport` updates both atomically so a
    /// returning tab never declares `rendering = true` with a stale grid first.
    func setRendering(_ showing: Bool, viewport: TerminalGrid? = nil, immediate: Bool = false) {
        workQueue.async { [self] in
            var changed = false
            if let viewport, viewport.rows > 0, viewport.cols > 0, viewportGrid != viewport {
                viewportGrid = viewport
                viewportIsUserDriven = false
                changed = true
            }
            let becameVisible = showing && !rendering
            if rendering != showing {
                rendering = showing
                changed = true
            }
            if immediate, showing {
                viewportImmediate = true
            }
            guard !closed, attached else { return }
            if changed {
                if immediate, showing {
                    viewportGeneration &+= 1
                    flushViewportLocked()
                } else {
                    scheduleViewportLocked()
                }
            }
            // Coming back on screen is a boundary for the embedded surface, which
            // keeps parsing into a stale grid while hidden and needs a fresh
            // keyframe. On `vt_stream`, the client VT follows `vt_resize` markers
            // in band and never drifts — requesting a snapshot there would tear
            // down and rebuild the terminal on every tab switch.
            if becameVisible, !streamingNow {
                requestResyncLocked(paintImmediately: false)
            }
        }
    }

    /// The grid libghostty laid this surface out at, which under a size policy
    /// is the *shared* grid rather than the pane's — the pane is letterboxed
    /// around it. Never sent: it would tell the daemon this pane has room for
    /// only what it was already shrunk to, and the session could never grow.
    ///
    /// Geometry arrives before the parser's queued resize. This experiment
    /// waits past ghostty's 25ms coalescing window before releasing the hold.
    /// Leaving the grid — a font
    /// change reports the old frame at new cell metrics before the letterbox
    /// puts it back — arms the resync, so the bytes parsed in between are
    /// repainted too.
    func noteSurfaceGrid(rows: Int, cols: Int) {
        let size = TerminalGrid(rows: UInt16(clamping: rows), cols: UInt16(clamping: cols))
        let readyAfter = DispatchTime.now() + .milliseconds(30)
        outputLock.lock()
        hold.surfaceReadyAfter = readyAfter
        outputLock.unlock()
        workQueue.asyncAfter(deadline: readyAfter) { [self] in
            outputLock.lock()
            guard hold.surfaceReadyAfter == readyAfter else {
                outputLock.unlock()
                return
            }
            // Dropping a report made between connections left the next attach
            // waiting on a grid nobody would report again: a pane that does not
            // move is not re-measured, and its keyframe stayed held.
            guard !closed else {
                hold.record(size)
                outputLock.unlock()
                surfaceGrid = size
                return
            }
            let (paint, painted) = hold.surfaceReached(size)
            for chunk in paint { onOutput?(chunk) }
            let holding = hold.isHolding
            outputLock.unlock()
            let firstReport = surfaceGrid == nil
            let changed = surfaceGrid != size
            surfaceGrid = size
            if changed {
                Log.termiod.info("""
                resize-trace \(self.sessionName.prefix(8), privacy: .public) surface-at \
                \(size.rows, privacy: .public)x\
                \(size.cols, privacy: .public)
                """)
            }
            guard attached else { return }
            if painted {
                // The keyframe that was waiting for this grid has just been
                // painted onto it. It *is* the fresh repaint the resync used to
                // go and fetch a round trip later, so there is nothing left to
                // ask for and nothing to repair.
                repaintPending = false
            } else if firstReport, repaintPending, !holding {
                // A repair owed from before the surface had a grid — a keyframe
                // painted blind, or a flood that abandoned one. The arming that
                // was deferred for want of a grid happens now, backstop included,
                // so a first report a column off the session is still repaired.
                armRepaintLocked()
            } else if authoritativeGrid != size {
                repaintPending = true
            } else if repaintPending {
                repaintPending = false
                requestResyncLocked()
            }
        }
    }

    /// How long a keyframe waits for the surface before it is given up on.
    ///
    /// A layout pass is one frame; this is several, so a busy main thread still
    /// gets the ordered paint. It is a deadline rather than a promise because
    /// nothing guarantees the surface ever reaches the grid — a pane too small
    /// to hold it is laid out at it and clipped, but a pane mid-teardown, or one
    /// whose window is being destroyed, simply stops reporting. Missing it costs
    /// a resync round trip and nothing else: the keyframe is dropped rather than
    /// painted through the wrong grid.
    private static let keyframeHoldDeadline = DispatchTimeInterval.milliseconds(250)

    /// The further wait for a surface that has not reported any grid yet. A
    /// mounted pane reports within its first layout pass; this bounds the wait
    /// for one that never will.
    private static let unreportedSurfaceGrace = DispatchTimeInterval.milliseconds(1750)

    /// How much output may queue behind a held keyframe before the wait is not
    /// worth it. A program that floods through a resize would otherwise grow
    /// this buffer without bound; past the cap the keyframe is given up on and
    /// the surface is repaired by resync.
    private static let keyframeHoldByteLimit = 1 << 20

    /// Hands bytes to the surface, or queues them behind a keyframe that is
    /// still waiting for the surface to reach its grid.
    ///
    /// Called on the reader thread. It emits under `outputLock`, as every other
    /// path to the surface does: a release running on `workQueue` that dropped
    /// the lock before emitting could be overtaken by the next `D` frame, and
    /// that order is the whole point of the hold.
    private func deliverOutput(_ data: Data) {
        outputLock.lock()
        let outcome = hold.receive(output: data, limit: Self.keyframeHoldByteLimit)
        for chunk in outcome.emit { onOutput?(chunk) }
        outputLock.unlock()
        guard outcome.gaveUp else { return }
        Log.termiod.info("""
        resize-trace \(self.sessionName.prefix(8), privacy: .public) keyframe-flooded-out
        """)
        workQueue.async { [self] in armRepaintLocked() }
    }

    /// Takes a keyframe off the wire, holding it back when it describes a grid
    /// the surface is not laid out at yet — see `TerminalKeyframeHold` for why
    /// that is every keyframe a resize produces.
    ///
    /// Called on the reader thread, the only place a hold begins. The deadline
    /// is what makes it a hold and not a stall: a surface that never reports the
    /// grid — a pane mid-teardown, a window being destroyed — stops the wait and
    /// gets the resync instead. The keyframe itself is *not* painted there; see
    /// `TerminalKeyframeHold.abandon`.
    private func receiveKeyframe(_ frame: TermiodSnapshot.Frame) {
        let grid = TerminalGrid(
            rows: UInt16(clamping: frame.rows), cols: UInt16(clamping: frame.cols))
        let repaint = TermiodSnapshot.render(frame)
        outputLock.lock()
        for chunk in hold.receive(keyframe: repaint, at: grid) { onOutput?(chunk) }
        let waiting = hold.isHolding
        let epoch = hold.epoch
        outputLock.unlock()
        guard waiting else { return }
        armKeyframeDeadline(for: epoch)
    }

    private func armKeyframeDeadline(for epoch: UInt64, surfaceUnreported: Bool = false) {
        let delay = surfaceUnreported ? Self.unreportedSurfaceGrace : Self.keyframeHoldDeadline
        workQueue.asyncAfter(deadline: .now() + delay) { [self] in
            outputLock.lock()
            guard epoch == hold.epoch else {
                outputLock.unlock()
                return
            }
            // A surface that has never reported is usually one about to be laid
            // out — the launch case — and giving up would only ask for a repaint
            // with no grid to land on either, so it gets one longer wait. Past
            // that it is a surface nobody mounts (a session surfaced for the
            // phone or the CLI) or a bridge whose phone never sent a size, and
            // the keyframe is painted the way it always was: the screen stays
            // readable, and the surface's first report finds `repaintPending`
            // and asks for the repair.
            guard hold.surfaceGrid != nil else {
                guard surfaceUnreported else {
                    outputLock.unlock()
                    armKeyframeDeadline(for: epoch, surfaceUnreported: true)
                    return
                }
                for chunk in hold.release() { onOutput?(chunk) }
                outputLock.unlock()
                repaintPending = true
                Log.termiod.info("""
                resize-trace \(self.sessionName.prefix(8), privacy: .public) keyframe-unreported-surface
                """)
                return
            }
            hold.discard()
            outputLock.unlock()
            Log.termiod.info("""
            resize-trace \(self.sessionName.prefix(8), privacy: .public) keyframe-held-out
            """)
            // Ask for the repair here, not when the surface finally arrives.
            //
            // The screen on the surface is now the pre-resize one, and the
            // increments that would have carried it forward went with the
            // keyframe they were computed against. Waiting for `noteSurfaceGrid`
            // to notice and arm the resync left a stale screen up for the rest
            // of the layout — measured at 322ms on a busy app, on top of the
            // 250ms hold that had already passed. Nothing else is coming that
            // repairs this, so it is asked for the moment the hold is given up.
            //
            // `paintImmediately` lets the answering keyframe through the hold
            // rather than queueing behind another wait: it is the repair, and
            // holding the repair is how a stale screen becomes a permanent one.
            requestResyncLocked()
            armRepaintLocked()
        }
    }

    /// A hold ended without the surface ever reaching the keyframe's grid, so
    /// the screen is the last one that was painted correctly plus whatever live
    /// bytes came past. Ask for the repaint: now, if the surface is already
    /// where the session is and nothing further will move it, otherwise when it
    /// gets there.
    ///
    /// Must run on `workQueue`.
    private func armRepaintLocked() {
        guard !closed, attached else { return }
        // A surface with no grid yet cannot take the repair, and asking for it
        // anyway only queues the answer behind the same unknown: a flood on a
        // surface nobody mounts turned that into a resync every 500ms. The debt
        // is kept, and `noteSurfaceGrid` pays it on the first report.
        guard surfaceGrid != nil else {
            repaintPending = true
            return
        }
        if authoritativeGrid == surfaceGrid {
            repaintPending = false
            requestResyncLocked()
            return
        }
        repaintPending = true
        // The surface is expected to reach the session's grid on its next layout
        // pass, and `noteSurfaceGrid` asks for the repaint when it does. Nothing
        // guarantees it ever reports that *exact* grid: a pane that fills itself
        // is measured in points here and floored in pixels by libghostty, and
        // the two can disagree by a column. Without this the arming would wait
        // on a report that never comes and the pane would keep its pre-resize
        // screen indefinitely — which is worse than the wrong frame this whole
        // path exists to stop showing.
        workQueue.asyncAfter(deadline: .now() + Self.repaintBackstop) { [self] in
            guard !closed, attached, repaintPending else { return }
            repaintPending = false
            requestResyncLocked()
        }
    }

    /// How long the arming above waits for a surface that may never report the
    /// grid it was asked for. Long enough that the ordinary path — one layout
    /// pass — always wins it, so the backstop only ever fires for a surface that
    /// genuinely settled somewhere else.
    private static let repaintBackstop = DispatchTimeInterval.milliseconds(500)

    /// How long a moving pane must hold still before its size goes to the
    /// daemon, and the shortest gap between two declarations.
    ///
    /// Not ghostty's 25ms, and deliberately: ghostty's resize is an ioctl on a
    /// PTY it owns alone, while this one is a **barrier** — the session
    /// quiesces, resizes, and pushes a fresh keyframe to every attachment. A
    /// drag flushed on a cadence is therefore twenty full repaints a second
    /// racing the child's own redraw, which is visible as the terminal shaking
    /// and, when an agent TUI's incremental repaint loses that race, as rows
    /// left behind at the width they were drawn at. Every multiplexer coalesces
    /// harder than ghostty for this reason — tmux rate-limits a pane to one
    /// resize per 250ms, zellij collapses a burst to its last, cmux debounces
    /// 180ms — and none of them are wrong about it.
    ///
    /// 400ms rather than 150 because a pane's width also moves when the *app*
    /// animates layout — opening a session, toggling the sidebar — and those
    /// animations pause long enough mid-flight that a 150ms timer declared a
    /// size nobody chose (a traced session open declared 68 cols on its way
    /// from 97 to 97). A transient declaration is not merely wasted work: the
    /// child's repaint for it races the next resize, and bytes drawn for the
    /// transient width parsed into the final grid are what a user reports as
    /// glued, miswrapped rows after every session open.
    private static let viewportCoalescingInterval = DispatchTimeInterval.milliseconds(400)

    /// The cadence a drag streams at instead. Every size under the user's hand
    /// is one they chose, so the transient-width argument above does not apply
    /// — what applies is Ghostty's behaviour, where the screen reflows
    /// continuously while the edge moves. A split divider is as much under the
    /// hand as a window edge; it only lacked a way to say so
    /// (`GeometryDragTracker`). On the `vt_stream` plane a resize is an in-band
    /// `vt_resize` marker, not a keyframe barrier, so a drag paces at one
    /// display frame and the text reflows under the hand as it does in Rex.
    /// The embedded surface still gets a barrier with a keyframe to every
    /// attached device per declaration, so it keeps a handful per second.
    private static let liveResizeStreamNanoseconds = UInt64(16_000_000)
    private static let liveResizeBarrierNanoseconds = UInt64(150_000_000)

    /// When the last viewport declaration actually went out, for the throttle's
    /// leading edge. Must only be touched on `workQueue`.
    private var lastViewportFlush = DispatchTime(uptimeNanoseconds: 0)

    /// Bumped by every viewport change inside a burst; only the newest scheduled
    /// send may write its frame. See `scheduleViewportLocked`.
    private var viewportGeneration: UInt64 = 0

    /// Schedules the viewport send, on one of two cadences: a drag streams on a
    /// leading-edge throttle so the session reflows under the user's hand,
    /// everything else debounces so the app's own layout animations don't
    /// declare a size nobody chose. Generation-stamped rather than cancelled,
    /// so the send re-reads the size at fire time and only the newest one
    /// writes.
    ///
    /// Must run on `workQueue`.
    private func scheduleViewportLocked() {
        viewportGeneration &+= 1
        let generation = viewportGeneration
        if viewportIsUserDriven {
            let now = DispatchTime.now()
            let elapsed = now.uptimeNanoseconds - lastViewportFlush.uptimeNanoseconds
            let interval = streamingNow ? Self.liveResizeStreamNanoseconds : Self.liveResizeBarrierNanoseconds
            if elapsed >= interval {
                flushViewportLocked()
                return
            }
            let remainder = interval - elapsed
            workQueue.asyncAfter(
                deadline: .now() + .nanoseconds(Int(min(remainder, UInt64(Int.max))))
            ) { [self] in
                guard !closed, attached, generation == viewportGeneration else { return }
                flushViewportLocked()
            }
            return
        }
        workQueue.asyncAfter(deadline: .now() + Self.viewportCoalescingInterval) { [self] in
            guard !closed, attached, generation == viewportGeneration else { return }
            flushViewportLocked()
        }
    }

    /// Must run on `workQueue`.
    private func flushViewportLocked() {
        viewportImmediate = false
        lastViewportFlush = DispatchTime.now()
        do {
            try sendViewportLocked()
        } catch {
            handleWriteFailureLocked(error, context: "viewport")
        }
    }

    /// Writes one `R` frame, unless the daemon already has this exact
    /// declaration. The skip is not a micro-optimisation: a viewport that moves
    /// the session is a **barrier** host-side (§C.5), so re-declaring what the
    /// daemon already knows can cost every viewer a full repaint.
    ///
    /// An older daemon reads `R` as "set the PTY size" and refuses it from
    /// anyone but the writer, so on one of those this stays gated the way it
    /// always was — and never sends the five-byte form, which such a daemon
    /// reads as a malformed frame and hangs up on.
    ///
    /// Must run on `workQueue`.
    private func sendViewportLocked() throws {
        guard let transport else { return }
        guard hostSizesByPolicy || isWriter else { return }
        let showing = hostSizesByPolicy ? rendering : true
        if let sent = sentViewport, sent.grid == viewportGrid, sent.rendering == showing { return }
        // A shrinking surface stays at the session's grid until this declaration
        // is answered; leading there would split rows at widths the child never
        // drew. A growing surface may already have widened with the pane, and the
        // keyframe hold still covers the case where its layout trails the reply.
        Log.termiod.info("""
        resize-trace \(self.sessionName.prefix(8), privacy: .public) declare \
        \(self.viewportGrid.rows, privacy: .public)x\
        \(self.viewportGrid.cols, privacy: .public) rendering=\(showing, privacy: .public)
        """)
        try writeFrameLocked(
            transport, kind: .resize,
            payload: Termiod.viewportPayload(
                rows: viewportGrid.rows, cols: viewportGrid.cols, rendering: showing))
        sentViewport = (viewportGrid, showing)
    }

    /// Leaves the stream but keeps the session alive in the daemon — the
    /// app-quit and surface-teardown path. Makes a bounded, non-blocking
    /// attempt to flush the `detach` frame so `applicationWillTerminate` sends
    /// it on healthy connections without ever freezing the main thread behind
    /// a slow handshake or a wedged remote write.
    func detach() {
        let (inFlight, active) = lifecycleLock.withLock { () -> (Termiod.Transport?, Termiod.Transport?) in
            retiredFlag = true
            let inFlight = inFlightTransport
            inFlightTransport = nil
            let active = activeTransport
            return (inFlight, active)
        }
        inFlight?.cancel()
        guard let active else {
            workQueue.async { [self] in teardownLocked() }
            return
        }
        let done = DispatchSemaphore(value: 0)
        let budget = detachTimeout
        workQueue.async { [self] in
            defer { done.signal() }
            guard !closed, let transport else {
                closed = true
                return
            }
            if let payload = try? Termiod.detachPayload() {
                try? writeFrameLocked(transport, kind: .control, payload: payload, timeout: budget)
            }
            teardownLocked()
        }
        let waitNanoseconds = Int(clamping: budget.components.seconds * 1_000_000_000
            + budget.components.attoseconds / 1_000_000_000)
        if done.wait(timeout: .now() + .nanoseconds(max(1, waitNanoseconds))) == .timedOut {
            // `workQueue` is wedged in a stalled write or behind queued work:
            // cancel the transport now so blocked I/O wakes immediately.
            active.cancel()
        }
    }

    /// The destroy verb: asks the daemon to kill the session, then closes.
    func killAndClose(daemonID: String? = nil) {
        let (inFlight, active) = lifecycleLock.withLock { () -> (Termiod.Transport?, Termiod.Transport?) in
            retiredFlag = true
            let inFlight = inFlightTransport
            inFlightTransport = nil
            let active = activeTransport
            return (inFlight, active)
        }
        inFlight?.cancel()
        active?.cancel()
        Termiod.killSession(target: sessionName, daemonID: daemonID, route: route)
        workQueue.async { [self] in
            teardownLocked()
        }
    }

    /// Must run on `workQueue`.
    /// Trace only: a repaint was asked for because the surface reached the
    /// session's grid with bytes parsed at another one behind it.
    private func traceResync() {
        Log.termiod.info("""
        resize-trace \(self.sessionName.prefix(8), privacy: .public) resync-requested
        """)
    }

    /// `paintImmediately` says which kind of repair this is. A repaint asked
    /// for because the hold already failed to deliver one must not be put
    /// through the hold again: it would wait on the grid the surface did not
    /// reach the first time, give up the same way, and ask again — a loop that
    /// leaves the surface stale for as long as it runs. A repaint asked for at
    /// a *boundary* is the opposite case: the pane is about to be laid out, so
    /// the answer belongs in the hold like any other, and force-painting it
    /// would draw the session's screen through the stale grid the boundary
    /// exists to get rid of.
    private func requestResyncLocked(paintImmediately: Bool = true) {
        traceResync()
        if paintImmediately {
            outputLock.lock()
            hold.paintNextKeyframe()
            outputLock.unlock()
        }
        guard !closed, attached, let transport else { return }
        do {
            try writeFrameLocked(transport, kind: .control, payload: Termiod.requestSnapshotPayload())
        } catch {
            handleWriteFailureLocked(error, context: "resync request")
        }
    }

    /// Asks the daemon for the write token. The grant arrives as a
    /// `writer_changed` event rather than as this call's reply, because every
    /// other attachment has to learn about it too — `applyWriter` is what flips
    /// `isWriter` and re-asserts this client's size.
    ///
    /// Sent at most once per lost token: `claimingWriter` clears when the
    /// answer lands either way, so a burst of keystrokes on a muted attachment
    /// does not become a burst of claims.
    private func claimWriterLocked() throws {
        guard let transport, !claimingWriter else { return }
        claimingWriter = true
        try writeFrameLocked(transport, kind: .control, payload: Termiod.claimWriterPayload())
    }

    private func sendDataLocked(_ data: Data) throws {
        guard let transport else { return }
        if data.count <= Termiod.maximumDataFrameSize {
            try writeFrameLocked(transport, kind: .data, payload: data)
            return
        }
        var offset = 0
        while offset < data.count {
            let end = min(offset + Termiod.maximumDataFrameSize, data.count)
            try writeFrameLocked(transport, kind: .data, payload: data.subdata(in: offset ..< end))
            offset = end
        }
    }

    private func teardownLocked() {
        closed = true
        attached = false
        let current = transport
        transport = nil
        lifecycleLock.lock()
        if activeTransport === current {
            activeTransport = nil
        }
        lifecycleLock.unlock()
        current?.cancel()
        // A keyframe still waiting for a surface that is going away would take
        // the last screen with it. Paint it: an imperfectly wrapped final frame
        // beats a blank one.
        outputLock.lock()
        for chunk in hold.release() { onOutput?(chunk) }
        outputLock.unlock()
    }

    /// Must run on `workQueue` — `exitDelivered` is queue-confined state.
    ///
    /// The final row is read from its own field rather than passed in, so both
    /// arrivals answer the same thing: the daemon emits `E session_exited` before
    /// the `exited` control frame and this reader is serial, so the row is already
    /// recorded by the time either lands. The live roster cache is deliberately
    /// *not* a fallback — a row sampled seconds before the exit answers a
    /// different question — so `nil` here means the daemon never sent one.
    private func deliverExitLocked(status: Int32) {
        guard !exitDelivered else { return }
        exitDelivered = true
        let runtimeMilliseconds = UInt64(max(0, Date().timeIntervalSince(startedAt) * 1000))
        informationLock.lock()
        let information = finalInformationLocked
        informationLock.unlock()
        DispatchQueue.main.async { [self] in
            onExit?(status, runtimeMilliseconds, information)
        }
    }

    /// Records a roster push — the device revising what it knows about a session
    /// that is still running — and publishes it. Called from the reader thread.
    private func recordRosterInformation(_ information: Termiod.SessionInformation) {
        informationLock.lock()
        latestInformationLocked = information
        informationLock.unlock()
        DispatchQueue.main.async { [self] in onInformation?(information) }
    }

    /// Records the row riding the exit. `onExit` is its only reader: it describes
    /// a session that has *ended*, so letting it reach the live consumers would
    /// answer "is a command running in here" with a dead process's blank sample,
    /// and demote an agent row a beat before the exit path decides what the pane
    /// becomes.
    private func recordFinalInformation(_ information: Termiod.SessionInformation) {
        informationLock.lock()
        finalInformationLocked = information
        informationLock.unlock()
    }

    /// Dedicated blocking-read thread (the frame stream has no natural
    /// dispatch-source shape once payloads span multiple reads). Ends on EOF,
    /// error, cancel, or the session's exit notice.
    private func startReader(_ channel: Termiod.Transport) {
        // Events from this connection carry it, so one that arrives after a
        // reconnect does not act on the next connection.
        let generation = reattachGeneration
        let thread = Thread { [weak self] in
            // A frame kind this client never negotiated is a host bug, not
            // traffic — logged once per kind so a misbehaving daemon is visible
            // without a stream of identical lines.
            var reportedUnexpected = Set<Termiod.FrameKind>()
            let reader = Termiod.BufferedFrameReader(
                descriptor: channel.readDescriptor,
                interruptDescriptor: channel.cancelReadDescriptor
            )
            while true {
                let frame: (kind: Termiod.FrameKind, payload: Data)
                do {
                    frame = try reader.readFrame()
                } catch {
                    self?.handleStreamEnd(generation: generation)
                    return
                }
                guard let self else { return }
                switch frame.kind {
                case .data:
                    if let terminal = self.streamTerminal {
                        // A replay ends where live output starts, so a frame is
                        // all one or all the other.
                        let replayed = self.replayBytesLeft > 0
                        if replayed {
                            self.replayBytesLeft -= min(self.replayBytesLeft, UInt64(frame.payload.count))
                            self.writingReplay = true
                        }
                        terminal.write(frame.payload)
                        if replayed { self.writingReplay = false }
                        self.advanceResume(bytes: frame.payload.count)
                    } else {
                        self.deliverOutput(frame.payload)
                    }
                case .snapshot:
                    // The daemon guarantees `S` before any post-attach `D`, and
                    // this reader is a single serial thread, so S-before-D is
                    // preserved by construction. What it does *not* guarantee is
                    // that the surface is laid out at the grid the keyframe
                    // describes — see `receiveKeyframe`, which is where a
                    // keyframe waits for it.
                    guard let keyframe = TermiodSnapshot.decode(frame.payload) else {
                        Log.termiod.error("""
                        undecodable snapshot frame on \(self.sessionName, privacy: .public)
                        """)
                        break
                    }
                    if let native = keyframe.native {
                        // A new terminal follows no position until termiod
                        // names the one this snapshot was taken at.
                        self.setResumePosition(nil)
                        self.replayBytesLeft = 0
                        self.replayMarkersLeft = 0
                        guard self.receiveStreamSnapshot(native) else { return }
                    } else {
                        self.receiveKeyframe(keyframe)
                    }
                case .control:
                    if self.handleControl(frame.payload, generation: generation) { return }
                case .event:
                    if self.handleEvent(frame.payload, generation: generation) { return }
                case .file, .upload, .input:
                    // `F`/`U` never ride an attach channel at all — transfers use
                    // their own control channel, so the hot path stays raw.
                    break
                case .resize, .history, .grid:
                    // `R` is client-to-host only, and `H`/`G` require the
                    // `scrollback`/`grid_diff` capabilities this client
                    // deliberately does not offer (see `attachCapabilities`).
                    // Receiving one means the host sent a frame nobody asked
                    // for — say so instead of dropping it silently.
                    if reportedUnexpected.insert(frame.kind).inserted {
                        Log.termiod.error("""
                        unnegotiated \(String(UnicodeScalar(frame.kind.rawValue)), privacy: .public) \
                        frame on \(self.sessionName, privacy: .public) — ignored
                        """)
                    }
                }
            }
        }
        thread.name = "termiod-read-\(sessionName.prefix(8))"
        thread.start()
    }

    /// Returns true when the reader should stop (the session is over).
    private func handleControl(_ payload: Data, generation: Int) -> Bool {
        let control: Termiod.IncomingControl
        do {
            control = try Termiod.decodeControl(payload)
        } catch {
            Log.termiod.error("""
            undecodable control frame on \(self.sessionName, privacy: .public): \
            \(error.localizedDescription, privacy: .public)
            """)
            return false
        }
        switch control {
        case .exited(let exit):
            workQueue.async { [self] in
                guard generation == reattachGeneration else { return }
                teardownLocked()
                deliverExitLocked(status: exit.status)
            }
            return true
        case .resizeClaim(let claim):
            applyWriter(claim.writer)
            return false
        case .error(let failure):
            Log.termiod.error("""
            daemon error on \(self.sessionName, privacy: .public): \
            \(failure.message, privacy: .public)
            """)
            if failure.code == Termiod.streamUnavailableCode {
                // The daemon has no exact screen to hand this plane — its VT
                // went stale — and lets the client go. The next attempt asks
                // for the keyframe plane instead, for the rest of this link.
                workQueue.async { [self] in streamRefused = true }
            }
            // A refused claim answers here rather than with `writer_changed`,
            // and the flag has to clear either way: left set, one refusal would
            // mute this attachment for the rest of its life.
            workQueue.async { [self] in claimingWriter = false }
            return false
        default:
            return false
        }
    }

    /// Routes one `E` frame. Returns true when the reader should stop.
    ///
    /// Unlocked by the `events` capability, and each arm is why it is offered:
    /// `status` is the product's core signal (an agent on a VPS has no other way
    /// to reach this Mac), `writer_changed` keeps write gating honest as the
    /// token moves, `resized` carries the authoritative dimensions §C.5 requires
    /// every client to know, and `roster` is what the device says the process is.
    ///
    /// Not private so the routing can be driven with real frames — which of the
    /// two information caches an arriving frame lands in is the kind of thing
    /// that goes wrong silently.
    func handleEvent(_ payload: Data, generation: Int? = nil) -> Bool {
        let event: Termiod.IncomingEvent
        do {
            event = try Termiod.decodeEvent(payload)
        } catch {
            Log.termiod.error("""
            undecodable event frame on \(self.sessionName, privacy: .public): \
            \(error.localizedDescription, privacy: .public)
            """)
            return false
        }
        switch event {
        case .status(let status):
            DispatchQueue.main.async { [self] in onStatus?(status) }
        case .stalled(let stall):
            DispatchQueue.main.async { [self] in onStalled?(stall) }
        case .writerChanged(let change):
            applyWriter(change.writer)
        case .resized(let size):
            applyAuthoritativeGrid(TerminalGrid(rows: size.rows, cols: size.cols))
        case .vtResize(let resize):
            // Read on this thread, before the next `D`: the marker's position
            // in the stream is the whole contract.
            // A replayed marker's size report (mode 2048) was answered while
            // this link was away, by termiod's VT with nobody writing.
            let replayed = replayMarkersLeft > 0
            if replayed {
                replayMarkersLeft -= 1
                writingReplay = true
            }
            defer { if replayed { writingReplay = false } }
            do {
                try streamTerminal?.resize(rows: resize.rows, cols: resize.cols, reflow: resize.reflow)
                advanceResume(markers: 1)
            } catch {
                // The terminal left the stream here; a resume would continue
                // from a screen termiod never had.
                setResumePosition(nil)
                Log.termiod.error("""
                vt_resize on \(self.sessionName, privacy: .public) failed: \
                \(String(describing: error), privacy: .public)
                """)
            }
        case .streamPosition(let position):
            replayBytesLeft = 0
            replayMarkersLeft = 0
            setResumePosition(Termiod.ResumePosition(
                epoch: position.epoch, offset: position.offset, markers: position.markers))
        case .streamResumed(let resumed):
            replayBytesLeft = resumed.live - min(resumed.live, resumed.offset)
            replayMarkersLeft = resumed.liveMarkers - min(resumed.liveMarkers, resumePosition?.markers ?? resumed.liveMarkers)
            Log.termiod.info("""
            \(self.sessionName, privacy: .public) resumed its stream at byte \(resumed.offset, privacy: .public)
            """)
        case .vtStale:
            // termiod encodes this pane's input with its VT's modes, and those
            // just stopped following the program. The embedded surface encodes
            // for itself, so the pane goes back to it.
            if isStreaming { abandonStream() }
            // termiod's VT no longer follows the program, so its answers
            // would be wrong: this pane answers again. Queries termiod's VT
            // never parsed before it went stale go unanswered; that needs a
            // VT 16 MiB behind its PTY.
            workQueue.async { [self] in
                if generation == nil || generation == reattachGeneration { hostAnswersStale = true }
            }
        case .roster(let update):
            // Not filtered by name: events are fanned per session, so everything
            // arriving on this channel is about the session it was opened for.
            // A delta with no row is an arrival/departure notice with nothing to
            // update — the roster fetch is what answers those.
            if let information = update.info { recordRosterInformation(information) }
        case .sessionExited(let exit):
            // Recorded before the exit is delivered, and *before* the `exited`
            // control frame the daemon sends next: this is the device's last word
            // on the process, and the exit policy reads it.
            if let information = exit.info { recordFinalInformation(information) }
            // The `exited` control frame says the same thing and normally lands
            // right after; both funnel into the same idempotent delivery, so
            // whichever arrives is enough and neither can double-report.
            workQueue.async { [self] in
                teardownLocked()
                deliverExitLocked(status: exit.status)
            }
            return true
        case .ready:
            // Snapshot-complete. No action: this reader is serial, so `S` has
            // already been rendered by the time this frame is read.
            break
        case .searchResults:
            // Addressed to a request, not to a session: the files channel that
            // asked reads its own hits (`Termiod.searchContents`). Nothing on a
            // session's channel can have asked, so there is nobody to give it to.
            break
        case .viewChanged:
            // The `view:host` resource, which a session's channel never
            // subscribes to: this app reads the view with `view` on its own
            // channel.
            break
        case .fsChanged, .statusChanged:
            // Addressed to a *channel*, not to a session: only a channel
            // carrying a resource subscription can have asked, and a session's
            // link never does (`Termiod.ResourceWatch`). This link hears about
            // its own session's status through `E status` on this very channel,
            // which is what that event is for.
            break
        case .unknown(let name):
            Log.termiod.debug("""
            ignoring \(name, privacy: .public) event on \(self.sessionName, privacy: .public)
            """)
        }
        return false
    }

    /// Applies a writer-token change. The daemon names the writer by client id,
    /// so this is the one comparison that tells this connection whether its `D`
    /// frames will be honoured or answered with `not_writer`.
    ///
    /// The token no longer carries the grid with it. It used to: gaining it
    /// re-asserted this client's size, which made every misclassified byte a
    /// resize, and two devices trading the token a resize loop. The size is the
    /// daemon's policy over what is being rendered and does not move when the
    /// token does.
    private func applyWriter(_ writer: String?) {
        workQueue.async { [self] in
            guard !closed else { return }
            let mine = writer != nil && writer == clientID
            claimingWriter = false
            guard mine != isWriter else { return }
            isWriter = mine
            Log.termiod.info("""
            write token on \(self.sessionName, privacy: .public) \
            \(mine ? "claimed" : "lost", privacy: .public)
            """)
            // An older daemon still reads `R` as "set the PTY size" and refuses
            // it from anyone but the writer, so on one of those the token is
            // still the only moment this pane may state its size. Nothing here
            // runs against a daemon that sizes by policy.
            if mine, !hostSizesByPolicy {
                do {
                    try sendViewportLocked()
                } catch {
                    handleWriteFailureLocked(error, context: "reclaiming size")
                }
            }
            DispatchQueue.main.async { [self] in onWriter?(mine) }
        }
    }

    /// Records the PTY's real size — the viewport of the screen being used,
    /// which is what every attachment's bytes are wrapped for.
    ///
    /// Only noted, never answered. A writer used to answer a divergence by
    /// putting its own size back, which is how two devices watching one session
    /// sawed the PTY between their two grids. The pane's answer is on the other
    /// side of `onSharedGrid`: it lays the surface out at the shared grid and
    /// leaves the rest of the pane blank (`SharedGridLetterbox`), the way tmux
    /// pads and screen leaves space.
    private func applyAuthoritativeGrid(_ grid: TerminalGrid) {
        workQueue.async { [self] in
            guard authoritativeGrid != grid else { return }
            authoritativeGrid = grid
            Log.termiod.info("""
            resize-trace \(self.sessionName.prefix(8), privacy: .public) session-is \
            \(grid.rows, privacy: .public)x\
            \(grid.cols, privacy: .public)
            """)
            DispatchQueue.main.async { [self] in onSharedGrid?(grid) }
            repaintPending = grid != surfaceGrid
            guard grid != viewportGrid else { return }
            Log.termiod.info("""
            \(self.sessionName, privacy: .public) PTY is now \
            \(grid.rows, privacy: .public)x\(grid.cols, privacy: .public); \
            this pane has room for \
            \(self.viewportGrid.rows, privacy: .public)x\(self.viewportGrid.cols, privacy: .public)
            """)
        }
    }

    /// EOF or read error. After a deliberate detach/kill this is expected and
    /// silent; otherwise the transport died under a session that is very
    /// probably still running.
    ///
    /// This used to deliver `exit 1`. A transport failure and a process exit
    /// are different events and only one of them carries a status: the child
    /// never produced that 1, and the exit policy would park the pane over an
    /// error with no error output behind it. A session surviving the loss of
    /// its viewer is what the daemon is for, so the pane says the connection
    /// went, not that the work did.
    private func handleStreamEnd(generation: Int) {
        workQueue.async { [self] in
            guard generation == reattachGeneration else { return }
            // `retired`, not `closed`: `closed` is also true between two attach
            // attempts, and reading that as "the user asked for this" would
            // stop the reconnect loop the first time a retry's socket died.
            let wasDeliberate = retired
            teardownLocked()
            guard !wasDeliberate, !exitDelivered else { return }
            Log.termiod.error("connection to \(self.sessionName, privacy: .public) ended unexpectedly")
            scheduleReattachLocked()
        }
    }

    /// Announces the transport's death exactly once, and only when no exit has
    /// already been delivered — a session that ended normally closes its stream
    /// straight afterwards, and that EOF must not be reported a second time as
    /// a disconnection.
    private func deliverStartRefusedLocked(_ message: String) {
        guard !exitDelivered, !connectionLostDelivered, !startRefusedDelivered else { return }
        startRefusedDelivered = true
        DispatchQueue.main.async { [self] in onStartRefused?(message) }
    }

    /// The transport is down under a session that has not ended, so the link
    /// brings *itself* back: a fast burst, then a 30s heartbeat, for as long as
    /// the session exists. A session outliving its viewer is the whole point of
    /// running it in a daemon, and a pane that dead-ends in "disconnected"
    /// until somebody restarts the app throws that away (#658).
    ///
    /// The exit and refusal arms are still final and still exclusive with this
    /// one: a session that ended has nothing to reattach to, and a daemon that
    /// answered and said no will say no again. (The refusal arm cannot reach
    /// here today — a refusal happens before `startReader` exists, so no EOF
    /// follows it — but the guard states the invariant rather than relying on
    /// that ordering.)
    private func scheduleReattachLocked() {
        guard !retired, !exitDelivered, !startRefusedDelivered, !reattachPending else { return }
        reattachPending = true
        let delay = policy.nextDelay()
        let attempts = policy.attempts
        // Said on every attempt, not once: the first one is what puts the
        // notice on screen, and the ones after it are how the wording earns the
        // right to change from "reconnecting" to "can't reach it".
        connectionLostDelivered = true
        DispatchQueue.main.async { [self] in onConnectionLost?(attempts) }
        let generation = reattachGeneration
        workQueue.asyncAfter(deadline: .now() + delay) { [self] in
            guard generation == reattachGeneration else { return }
            attemptAttachLocked()
        }
    }

    /// Somebody just came back to the app, which is better evidence that the
    /// box is reachable again than any timer — so the backoff is dropped and
    /// the attempt happens now. A link that is attached, retired, or done does
    /// nothing. This is what a "Reattach" button would have been, minus the
    /// button.
    func retryNow() {
        workQueue.async { [self] in
            guard !retired, !attached, !attaching, !exitDelivered, !startRefusedDelivered,
                  connectionLostDelivered else { return }
            policy.reset()
            attemptAttachLocked()
        }
    }

    /// Cuts the attach channel the way a lost network does: the reader sees
    /// the end of its stream and the reconnect loop takes over. `shutdown`,
    /// not `close`, so the descriptor cannot be reused under the reader.
    func dropConnection() {
        let active = lifecycleLock.withLock { activeTransport }
        if let active {
            Darwin.shutdown(active.readDescriptor, SHUT_RDWR)
            return
        }
        dispatchPrecondition(condition: .notOnQueue(workQueue))
        workQueue.sync { [self] in
            guard let transport else { return }
            Darwin.shutdown(transport.readDescriptor, SHUT_RDWR)
        }
    }
}
