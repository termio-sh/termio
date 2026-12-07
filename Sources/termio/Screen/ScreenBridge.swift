import Darwin
import Foundation
import Network

/// Carries one Screen tab's VNC bytes between its web view and the machine.
///
/// A web view can only open a WebSocket, and a VNC server speaks plain TCP, so the
/// bridge listens for one WebSocket on loopback and copies its messages to the
/// machine and back without reading them. The page must offer `token` as its
/// subprotocol from an opaque origin; any other local process or web page that
/// finds the port is refused, and the listener closes once that client connects.
///
/// The road to the machine adds nothing of its own: this Mac is a TCP connection
/// to loopback, and a box is `ssh -W` through the system OpenSSH, so the user's
/// `~/.ssh/config` decides how the box is reached and the VNC port never leaves it.
final class ScreenBridge: @unchecked Sendable {
    enum Target: Sendable {
        case thisMac(port: UInt16)
        case box(alias: String, port: UInt16)

        var failureKind: Failure.Kind {
            switch self {
            case .thisMac: .transport
            case .box: .ssh
            }
        }
    }

    struct Failure: Sendable, Equatable {
        enum Kind: Sendable, Equatable {
            case transport
            case ssh
            case sshPortRefused
        }

        let kind: Kind
        let message: String

        /// One short diagnostic line for UI display, stripping multi-line SSH banners.
        var conciseMessage: String? {
            let line = message
                .split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .last { !$0.isEmpty }
            guard let line, !line.isEmpty else { return nil }
            return line.count > 160 ? String(line.prefix(160)) + "…" : line
        }
    }

    private static let maxInFlightBytes = 512 * 1024
    private static let resumeInFlightBytes = 256 * 1024

    let token = "termio-" + UUID().uuidString.lowercased()
    private let target: Target
    private let onFailure: (@Sendable (Failure) -> Void)?
    private let queue = DispatchQueue(label: "sh.termio.screen-bridge")
    // Everything below is touched on `queue` only (or in `deinit` after all references drop).
    private var stopped = false
    private var listener: NWListener?
    private var pendingClients: [NWConnection] = []
    private var client: NWConnection?
    private var upstream: Upstream?
    private var failure: Failure?
    private var inFlightBytes = 0

    init(target: Target, onFailure: (@Sendable (Failure) -> Void)? = nil) {
        self.target = target
        self.onFailure = onFailure
    }

    deinit {
        listener?.newConnectionHandler = nil
        listener?.cancel()
        for pending in pendingClients {
            pending.stateUpdateHandler = nil
            pending.cancel()
        }
        upstream?.onData = nil
        upstream?.onClose = nil
        upstream?.close()
        client?.stateUpdateHandler = nil
        client?.cancel()
    }

    /// Starts listening and returns the loopback port the page connects to.
    func start() async throws -> UInt16 {
        let webSocket = NWProtocolWebSocket.Options()
        webSocket.autoReplyPing = true
        webSocket.setClientRequestHandler(queue) { [token] subprotocols, headers in
            // Only our local WKWebView page (opaque origin: absent or "null") with the per-tab token.
            let originAllowed = headers
                .filter { $0.0.caseInsensitiveCompare("Origin") == .orderedSame }
                .allSatisfy { $0.1 == "null" }
            guard originAllowed, subprotocols.contains(token) else {
                return NWProtocolWebSocket.Response(status: .reject, subprotocol: nil)
            }
            return NWProtocolWebSocket.Response(status: .accept, subprotocol: token)
        }
        let parameters = NWParameters.tcp
        parameters.defaultProtocolStack.applicationProtocols.insert(webSocket, at: 0)
        parameters.requiredInterfaceType = .loopback
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: parameters)
        return try await withCheckedThrowingContinuation { continuation in
            queue.async { [weak self, listener] in
                guard let self, !self.stopped else {
                    listener.cancel()
                    continuation.resume(throwing: CancellationError())
                    return
                }
                self.listener = listener
                let once = Once()
                listener.stateUpdateHandler = { [weak self, weak activeListener = listener] state in
                    guard !once.done else { return }
                    switch state {
                    case .ready:
                        once.done = true
                        activeListener?.stateUpdateHandler = nil
                        continuation.resume(returning: activeListener?.port?.rawValue ?? 0)
                    case .failed(let error):
                        once.done = true
                        activeListener?.stateUpdateHandler = nil
                        activeListener?.newConnectionHandler = nil
                        if let self, self.listener === activeListener { self.listener = nil }
                        continuation.resume(throwing: error)
                    case .cancelled:
                        once.done = true
                        activeListener?.stateUpdateHandler = nil
                        activeListener?.newConnectionHandler = nil
                        if let self, self.listener === activeListener { self.listener = nil }
                        continuation.resume(throwing: CancellationError())
                    default:
                        break
                    }
                }
                listener.newConnectionHandler = { [weak self] connection in
                    self?.accept(connection)
                }
                listener.start(queue: self.queue)
            }
        }
    }

    func stop() {
        queue.async { [self] in
            stopped = true
            listener?.newConnectionHandler = nil
            listener?.cancel()
            listener = nil
            for pending in pendingClients {
                pending.stateUpdateHandler = nil
                pending.cancel()
            }
            pendingClients.removeAll()
            closeConnection()
        }
    }

    // MARK: On `queue`

    private func accept(_ connection: NWConnection) {
        guard !stopped else {
            connection.cancel()
            return
        }
        // Do not tear down an active session until the WebSocket handshake authenticates.
        pendingClients.append(connection)
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection else { return }
            switch state {
            case .ready:
                self.pendingClients.removeAll { $0 === connection }
                guard !self.stopped else {
                    connection.cancel()
                    return
                }
                // One-shot bridge: stop accepting further clients once our viewer is ready.
                self.listener?.newConnectionHandler = nil
                self.listener?.cancel()
                self.listener = nil
                for pending in self.pendingClients {
                    pending.stateUpdateHandler = nil
                    pending.cancel()
                }
                self.pendingClients.removeAll()
                self.closeConnection()
                self.failure = nil
                self.client = connection
                self.openUpstream(for: connection)
            case .failed, .cancelled:
                self.pendingClients.removeAll { $0 === connection }
                if self.client === connection { self.closeConnection() }
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    private func openUpstream(for connection: NWConnection) {
        inFlightBytes = 0
        let upstream: Upstream
        switch target {
        case .thisMac(let port):
            upstream = TCPUpstream(port: port, queue: queue)
        case .box(let alias, let port):
            upstream = SSHUpstream(alias: alias, port: port, queue: queue)
        }
        self.upstream = upstream
        upstream.onData = { [weak self, weak connection, weak upstream] data in
            guard let self, let connection, let upstream,
                  self.client === connection, self.upstream === upstream
            else { return }
            self.inFlightBytes += data.count
            if self.inFlightBytes >= Self.maxInFlightBytes {
                upstream.setReadingPaused(true)
            }
            let metadata = NWProtocolWebSocket.Metadata(opcode: .binary)
            let context = NWConnection.ContentContext(identifier: "vnc", metadata: [metadata])
            let chunkBytes = data.count
            connection.send(
                content: data,
                contentContext: context,
                isComplete: true,
                completion: .contentProcessed { [weak self, weak connection, weak upstream] error in
                    guard let self, let connection, let upstream,
                          self.client === connection, self.upstream === upstream
                    else { return }
                    if let error {
                        self.end(because: Failure(kind: .transport, message: error.localizedDescription))
                        return
                    }
                    self.inFlightBytes = max(0, self.inFlightBytes - chunkBytes)
                    if self.inFlightBytes <= Self.resumeInFlightBytes {
                        upstream.setReadingPaused(false)
                    }
                }
            )
        }
        upstream.onClose = { [weak self, weak upstream] failure in
            guard let self, let upstream, self.upstream === upstream else { return }
            self.end(because: failure)
        }
        do {
            try upstream.open()
        } catch {
            end(because: Failure(kind: target.failureKind, message: error.localizedDescription))
            return
        }
        receive(from: connection)
    }

    private func receive(from connection: NWConnection) {
        connection.receiveMessage { [weak self, weak connection] data, context, isComplete, error in
            guard let self, let connection, self.client === connection else { return }
            if let error {
                self.end(because: Failure(kind: .transport, message: error.localizedDescription))
                return
            }
            let metadata = context?.protocolMetadata(definition: NWProtocolWebSocket.definition)
                as? NWProtocolWebSocket.Metadata
            if let metadata {
                switch metadata.opcode {
                case .binary:
                    if let data, !data.isEmpty {
                        self.upstream?.send(data)
                    }
                case .close:
                    self.closeConnection()
                    return
                case .ping, .pong, .cont, .text:
                    break
                @unknown default:
                    break
                }
            } else if isComplete && (data == nil || data?.isEmpty == true) {
                self.closeConnection()
                return
            }
            self.receive(from: connection)
        }
    }

    private func end(because failure: Failure?) {
        if self.failure == nil, let failure, !failure.message.isEmpty {
            self.failure = failure
            onFailure?(failure)
        }
        closeConnection()
    }

    private func closeConnection() {
        inFlightBytes = 0
        upstream?.onData = nil
        upstream?.onClose = nil
        upstream?.close()
        upstream = nil
        client?.stateUpdateHandler = nil
        client?.cancel()
        client = nil
    }
}

// MARK: - The machine's side

/// Whether the listener's start has been answered. Touched on the bridge's queue only.
private final class Once: @unchecked Sendable {
    var done = false
}

/// The VNC server's end of one connection. Lives on the bridge's queue, which is
/// what makes the unchecked `Sendable` true.
private class Upstream: @unchecked Sendable {
    var onData: ((Data) -> Void)?
    /// Called once, with a failure when the end was not asked for.
    var onClose: ((ScreenBridge.Failure?) -> Void)?
    func open() throws {}
    func send(_ data: Data) {}
    func setReadingPaused(_ paused: Bool) {}
    func close() {}
}

/// This Mac's VNC server, on loopback.
private final class TCPUpstream: Upstream, @unchecked Sendable {
    private let connection: NWConnection
    private let queue: DispatchQueue
    private var closed = false
    private var readingPaused = false
    private var readInFlight = false

    init(port: UInt16, queue: DispatchQueue) {
        self.queue = queue
        connection = NWConnection(host: .ipv4(.loopback),
                                  port: NWEndpoint.Port(rawValue: port) ?? 5900, using: .tcp)
    }

    override func open() throws {
        connection.stateUpdateHandler = { [weak self] state in
            guard let self, !self.closed else { return }
            switch state {
            case .ready:
                self.receiveIfNeeded()
            case .waiting(let error), .failed(let error):
                self.finish(ScreenBridge.Failure(kind: .transport, message: error.localizedDescription))
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    override func setReadingPaused(_ paused: Bool) {
        readingPaused = paused
        if !paused {
            receiveIfNeeded()
        }
    }

    private func receiveIfNeeded() {
        guard !closed, !readingPaused, !readInFlight else { return }
        readInFlight = true
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            self.readInFlight = false
            guard !self.closed else { return }
            if let data, !data.isEmpty { self.onData?(data) }
            if let error { return self.finish(ScreenBridge.Failure(kind: .transport, message: error.localizedDescription)) }
            if isComplete { return self.finish(nil) }
            self.receiveIfNeeded()
        }
    }

    override func send(_ data: Data) {
        guard !closed else { return }
        connection.send(content: data, completion: .contentProcessed { [weak self] error in
            guard let self, !self.closed else { return }
            if let error {
                self.finish(ScreenBridge.Failure(kind: .transport, message: error.localizedDescription))
            }
        })
    }

    override func close() {
        closed = true
        connection.stateUpdateHandler = nil
        connection.cancel()
    }

    private func finish(_ failure: ScreenBridge.Failure?) {
        guard !closed else { return }
        close()
        onClose?(failure)
    }
}

/// A box's VNC server, reached by `ssh -W` so its port stays on loopback there.
private final class SSHUpstream: Upstream, @unchecked Sendable {
    private static let readChunkSize = 64 * 1024
    private static let maxStderrBytes = 8 * 1024
    private static let maxPendingWriteBytes = 4 * 1024 * 1024
    private static let eofTerminationGraceSeconds = 1.5
    private static let sigkillGraceSeconds = 2.0

    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private let errors = Pipe()
    private let queue: DispatchQueue

    private var closed = false
    private var sourcesInstalled = false
    private var stdoutSource: DispatchSourceRead?
    private var stdoutSuspended = false
    private var stderrSource: DispatchSourceRead?
    private var writeSource: DispatchSourceWrite?
    private var writeSuspended = true
    private var pendingWrites: [Data] = []
    private var writeOffset = 0
    private var pendingWriteBytes = 0
    private var stderrBuffer = Data()
    private var eofFallbackTimer: DispatchWorkItem?

    init(alias: String, port: UInt16, queue: DispatchQueue) {
        self.queue = queue
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        process.arguments = [
            "-o", "BatchMode=yes",
            "-o", "ConnectTimeout=10",
            "-o", "ClearAllForwardings=yes",
            "-o", "ForwardAgent=no",
            "-o", "PermitLocalCommand=no",
            "-o", "ServerAliveInterval=15",
            "-o", "ServerAliveCountMax=3",
            "-W", "127.0.0.1:\(port)",
            "--", alias,
        ]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors
    }

    override func open() throws {
        process.terminationHandler = { [weak self] process in
            guard let self else { return }
            let status = process.terminationStatus
            self.queue.async {
                guard !self.closed else { return }
                self.eofFallbackTimer?.cancel()
                self.eofFallbackTimer = nil
                self.drainStderrRemaining()
                self.finish(self.failureForExit(status: status))
            }
        }
        try process.run()

        // Configure parent pipe ends non-blocking after spawn so child fds are untouched.
        let stdinHandle = input.fileHandleForWriting
        let stdoutHandle = output.fileHandleForReading
        let stderrHandle = errors.fileHandleForReading
        Self.setNonBlocking(stdinHandle.fileDescriptor)
        Self.setNoSigPipe(stdinHandle.fileDescriptor)
        Self.setNonBlocking(stdoutHandle.fileDescriptor)
        Self.setNonBlocking(stderrHandle.fileDescriptor)

        let stdoutSource = DispatchSource.makeReadSource(fileDescriptor: stdoutHandle.fileDescriptor, queue: queue)
        stdoutSource.setEventHandler { [weak self] in self?.readStdout() }
        stdoutSource.setCancelHandler { try? stdoutHandle.close() }
        self.stdoutSource = stdoutSource

        let stderrSource = DispatchSource.makeReadSource(fileDescriptor: stderrHandle.fileDescriptor, queue: queue)
        stderrSource.setEventHandler { [weak self] in self?.readStderr() }
        stderrSource.setCancelHandler { try? stderrHandle.close() }
        self.stderrSource = stderrSource

        let writeSource = DispatchSource.makeWriteSource(fileDescriptor: stdinHandle.fileDescriptor, queue: queue)
        writeSource.setEventHandler { [weak self] in self?.drainWrites() }
        writeSource.setCancelHandler { try? stdinHandle.close() }
        self.writeSource = writeSource
        self.writeSuspended = true

        sourcesInstalled = true
        stdoutSource.resume()
        stderrSource.resume()
    }

    override func setReadingPaused(_ paused: Bool) {
        guard !closed, let stdoutSource else { return }
        if paused && !stdoutSuspended {
            stdoutSuspended = true
            stdoutSource.suspend()
        } else if !paused && stdoutSuspended {
            stdoutSuspended = false
            stdoutSource.resume()
        }
    }

    override func send(_ data: Data) {
        guard !closed, !data.isEmpty else { return }
        if pendingWriteBytes + data.count > Self.maxPendingWriteBytes {
            finish(ScreenBridge.Failure(kind: .ssh, message: "SSH input buffer full."))
            return
        }
        pendingWrites.append(data)
        pendingWriteBytes += data.count
        drainWrites()
    }

    override func close() {
        closed = true
        eofFallbackTimer?.cancel()
        eofFallbackTimer = nil
        process.terminationHandler = nil
        pendingWrites.removeAll()
        writeOffset = 0
        pendingWriteBytes = 0

        if sourcesInstalled {
            cancelStdoutSource()
            cancelStderrSource()
            cancelWriteSource()
        } else {
            try? input.fileHandleForWriting.close()
            try? output.fileHandleForReading.close()
            try? errors.fileHandleForReading.close()
        }

        if process.isRunning {
            let runningProcess = process
            runningProcess.terminate()
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + Self.sigkillGraceSeconds) {
                if runningProcess.isRunning {
                    let pid = runningProcess.processIdentifier
                    if pid > 0 { kill(pid, SIGKILL) }
                }
            }
        }
    }

    // MARK: Non-blocking pipe I/O on `queue`

    private func readStdout() {
        guard !closed, !stdoutSuspended, stdoutSource != nil else { return }
        let fd = output.fileHandleForReading.fileDescriptor
        var buffer = [UInt8](repeating: 0, count: Self.readChunkSize)
        let count = Darwin.read(fd, &buffer, buffer.count)
        if count > 0 {
            onData?(Data(buffer[..<count]))
        } else if count == 0 {
            // Wait briefly for `terminationHandler` so real stderr isn't lost to an stdout EOF race.
            cancelStdoutSource()
            let fallback = DispatchWorkItem { [weak self] in
                guard let self, !self.closed else { return }
                self.drainStderrRemaining()
                let text = self.stderrText()
                let failure = text.isEmpty ? nil : self.classifyStderr(text)
                self.finish(failure)
            }
            eofFallbackTimer = fallback
            queue.asyncAfter(deadline: .now() + Self.eofTerminationGraceSeconds, execute: fallback)
        } else if errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR {
            let message = String(cString: strerror(errno))
            finish(ScreenBridge.Failure(kind: .ssh, message: message))
        }
    }

    private func readStderr() {
        guard !closed, stderrSource != nil else { return }
        if !drainStderrNonBlocking() {
            cancelStderrSource()
        }
    }

    private func drainStderrRemaining() {
        guard stderrSource != nil else { return }
        _ = drainStderrNonBlocking()
        cancelStderrSource()
    }

    /// Reads until EAGAIN; returns `false` on EOF or unrecoverable error.
    private func drainStderrNonBlocking() -> Bool {
        let fd = errors.fileHandleForReading.fileDescriptor
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count > 0 {
                stderrBuffer.append(contentsOf: buffer[..<count])
                if stderrBuffer.count > Self.maxStderrBytes {
                    stderrBuffer = Data(stderrBuffer.suffix(Self.maxStderrBytes))
                }
            } else if count == 0 {
                return false
            } else if errno == EINTR {
                continue
            } else if errno == EAGAIN || errno == EWOULDBLOCK {
                return true
            } else {
                return false
            }
        }
    }

    private func drainWrites() {
        guard !closed, writeSource != nil else { return }
        let fd = input.fileHandleForWriting.fileDescriptor
        while !pendingWrites.isEmpty {
            let chunk = pendingWrites[0]
            let remaining = chunk.count - writeOffset
            let written: Int = chunk.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return 0 }
                return Darwin.write(fd, base.advanced(by: writeOffset), remaining)
            }
            if written > 0 {
                writeOffset += written
                pendingWriteBytes = max(0, pendingWriteBytes - written)
                if writeOffset >= chunk.count {
                    pendingWrites.removeFirst()
                    writeOffset = 0
                }
            } else if written < 0 {
                if errno == EINTR { continue }
                if errno == EAGAIN || errno == EWOULDBLOCK {
                    if writeSuspended {
                        writeSuspended = false
                        writeSource?.resume()
                    }
                    return
                }
                let message = String(cString: strerror(errno))
                finish(ScreenBridge.Failure(kind: .ssh, message: message))
                return
            } else {
                break
            }
        }
        if pendingWrites.isEmpty && !writeSuspended {
            writeSuspended = true
            writeSource?.suspend()
        }
    }

    private func stderrText() -> String {
        String(decoding: stderrBuffer, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func failureForExit(status: Int32) -> ScreenBridge.Failure? {
        guard status != 0 else { return nil }
        let text = stderrText()
        if !text.isEmpty {
            Log.screen.error("ssh exited \(status, privacy: .public): \(text, privacy: .public)")
            return classifyStderr(text)
        }
        return ScreenBridge.Failure(kind: .ssh, message: "ssh exited \(status)")
    }

    private func classifyStderr(_ text: String) -> ScreenBridge.Failure {
        // OpenSSH prints `open failed: connect failed: Connection refused` when SSH itself
        // succeeded and only the remote loopback VNC port refused the connection.
        if text.contains("open failed: connect failed")
            || (text.contains("stdio forwarding failed") && text.contains("Connection refused"))
        {
            return ScreenBridge.Failure(kind: .sshPortRefused, message: text)
        }
        return ScreenBridge.Failure(kind: .ssh, message: text)
    }

    private func cancelStdoutSource() {
        guard let source = stdoutSource else { return }
        stdoutSource = nil
        if stdoutSuspended {
            stdoutSuspended = false
            source.resume()
        }
        source.cancel()
    }

    private func cancelStderrSource() {
        guard let source = stderrSource else { return }
        stderrSource = nil
        source.cancel()
    }

    private func cancelWriteSource() {
        guard let source = writeSource else { return }
        writeSource = nil
        if writeSuspended {
            writeSuspended = false
            source.resume()
        }
        source.cancel()
    }

    private func finish(_ failure: ScreenBridge.Failure?) {
        guard !closed else { return }
        close()
        onClose?(failure)
    }

    private static func setNonBlocking(_ fd: Int32) {
        let flags = fcntl(fd, F_GETFL)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }
    }

    private static func setNoSigPipe(_ fd: Int32) {
        _ = fcntl(fd, F_SETNOSIGPIPE, 1)
    }
}
