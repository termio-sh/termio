import Darwin
import os
import TermioShared
import XCTest
@testable import termio

/// A WebSocket message boundary is not a protocol frame boundary.
///
/// The daemon's listener is a splice: it copies the same framed stream a Unix
/// socket carries into binary messages of whatever size its copy loop happened
/// to read. So one message may hold three frames, or a third of one, and the
/// Mac's `readFrame` — which pulls exactly as many bytes as a header asks for
/// from a blocking descriptor — has no equivalent on that side.
///
/// Every failure here is silent by nature: a reader that mis-slices does not
/// crash, it hands the app a `hello_ok` that will not decode, or PTY bytes at a
/// garbage offset that paint as noise.
final class TermiodFrameReaderTests: XCTestCase {
    private func frame(_ kind: Termiod.FrameKind, _ payload: String) -> Data {
        Termiod.frame(kind: kind, payload: Data(payload.utf8))
    }

    func testOneMessageCarryingOneFrame() throws {
        var reader = Termiod.FrameReader()
        let frames = try reader.append(frame(.control, #"{"op":"hello_ok"}"#))
        XCTAssertEqual(frames.count, 1)
        XCTAssertEqual(frames.first?.kind, .control)
        XCTAssertEqual(frames.first?.payload, Data(#"{"op":"hello_ok"}"#.utf8))
    }

    /// The listener's own test suite proves a `hello` split across two binary
    /// messages must reassemble; this is that case from the client's side.
    func testAFrameSplitAcrossTwoMessagesReassembles() throws {
        var reader = Termiod.FrameReader()
        let whole = frame(.control, #"{"op":"hello_ok","host_id":"h_1"}"#)
        let cut = whole.index(whole.startIndex, offsetBy: 9)

        XCTAssertTrue(try reader.append(Data(whole[..<cut])).isEmpty)
        let frames = try reader.append(Data(whole[cut...]))
        XCTAssertEqual(frames.count, 1)
        XCTAssertEqual(frames.first?.payload, Data(#"{"op":"hello_ok","host_id":"h_1"}"#.utf8))
    }

    /// The header itself can straddle a message, which is the worse half: a
    /// reader that reads a length out of four bytes it does not have yet is
    /// wrong about every frame after it.
    func testAHeaderSplitMidLengthReassembles() throws {
        var reader = Termiod.FrameReader()
        let whole = frame(.data, "ok")
        let cut = whole.index(whole.startIndex, offsetBy: 3)

        XCTAssertTrue(try reader.append(Data(whole[..<cut])).isEmpty)
        let frames = try reader.append(Data(whole[cut...]))
        XCTAssertEqual(frames.map(\.kind), [.data])
        XCTAssertEqual(frames.first?.payload, Data("ok".utf8))
    }

    func testOneMessageCarryingThreeFrames() throws {
        var reader = Termiod.FrameReader()
        var chunk = frame(.control, "{}")
        chunk.append(frame(.data, "abc"))
        chunk.append(frame(.event, #"{"ev":"ready"}"#))

        let frames = try reader.append(chunk)
        XCTAssertEqual(frames.map(\.kind), [.control, .data, .event])
        XCTAssertEqual(frames[1].payload, Data("abc".utf8))
    }

    /// A zero-length payload is legal (`detach` sends none) and must not stall
    /// the loop waiting for bytes that are never coming.
    func testAnEmptyPayloadIsAWholeFrame() throws {
        var reader = Termiod.FrameReader()
        let frames = try reader.append(Termiod.frame(kind: .resize, payload: Data()))
        XCTAssertEqual(frames.map(\.kind), [.resize])
        XCTAssertEqual(frames.first?.payload.count, 0)
    }

    /// Byte-at-a-time delivery is the pathological case a proxy can produce, and
    /// the frame must appear exactly once — on the last byte, not before it.
    func testByteAtATimeDeliveryYieldsTheFrameOnce() throws {
        var reader = Termiod.FrameReader()
        let whole = frame(.data, "hello")
        var delivered: [(kind: Termiod.FrameKind, payload: Data)] = []
        for byte in whole {
            delivered += try reader.append(Data([byte]))
        }
        XCTAssertEqual(delivered.count, 1)
        XCTAssertEqual(delivered.first?.payload, Data("hello".utf8))
    }

    /// An undefined kind byte means the stream has lost alignment, and every
    /// frame read after it would be garbage at a garbage offset. Failing loudly
    /// is what turns that into a dropped connection instead of a painted mess.
    func testAnUnknownKindIsAProtocolError() {
        var reader = Termiod.FrameReader()
        var chunk = Data([0x5A]) // 'Z' — not a frame kind
        chunk.append(contentsOf: [0, 0, 0, 0])
        XCTAssertThrowsError(try reader.append(chunk))
    }

    func testAnOversizedLengthIsAProtocolError() {
        var reader = Termiod.FrameReader()
        var chunk = Data([Termiod.FrameKind.data.rawValue])
        chunk.append(contentsOf: [0xFF, 0xFF, 0xFF, 0xFF])
        XCTAssertThrowsError(try reader.append(chunk))
    }

    /// A socket that died mid-frame leaves bytes that mean nothing to the next
    /// one; the reset is what keeps a reconnect from reading the new stream at
    /// the old one's offset.
    func testResetDropsAPartialFrame() throws {
        var reader = Termiod.FrameReader()
        let whole = frame(.data, "abcdef")
        XCTAssertTrue(try reader.append(whole.prefix(7)).isEmpty)
        reader.reset()
        let frames = try reader.append(frame(.data, "xy"))
        XCTAssertEqual(frames.count, 1)
        XCTAssertEqual(frames.first?.payload, Data("xy".utf8))
    }

    // MARK: - Non-blocking and interruptible descriptor I/O

    private func makePipe() throws -> (read: Int32, write: Int32) {
        var fds = [Int32](repeating: -1, count: 2)
        XCTAssertEqual(pipe(&fds), 0)
        return (fds[0], fds[1])
    }

    private func fillPipe(_ writeDescriptor: Int32) {
        Termiod.setNonBlocking(writeDescriptor)
        let block = [UInt8](repeating: 0x41, count: 4096)
        while true {
            let written = block.withUnsafeBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return write(writeDescriptor, base, raw.count)
            }
            if written <= 0 { break }
        }
    }

    /// A full, non-draining pipe must time out promptly rather than wedging
    /// the caller forever in a blocking `write(2)`.
    func testWriteFullyTimesOutOnFullPipe() throws {
        let channel = try makePipe()
        defer {
            Darwin.close(channel.read)
            Darwin.close(channel.write)
        }
        fillPipe(channel.write)

        let start = ContinuousClock.now
        XCTAssertThrowsError(
            try Termiod.writeFully(channel.write, Data(repeating: 0x42, count: 4096), timeout: .milliseconds(50))
        ) { error in
            guard case TermiodClientError.timedOut("write") = error else {
                XCTFail("expected timedOut(\"write\"), got \(error)")
                return
            }
        }
        XCTAssertLessThan(ContinuousClock.now - start, .milliseconds(500))
    }

    /// Closing the interrupt pipe wakes a blocked `writeFully` immediately
    /// without waiting for its timeout.
    func testWriteFullyInterruptsImmediatelyOnCancelPipe() throws {
        let channel = try makePipe()
        let cancel = try makePipe()
        defer {
            Darwin.close(channel.read)
            Darwin.close(channel.write)
            Darwin.close(cancel.read)
        }
        fillPipe(channel.write)

        let finished = DispatchSemaphore(value: 0)
        var capturedError: Error?
        let start = ContinuousClock.now
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                try Termiod.writeFully(
                    channel.write,
                    Data(repeating: 0x43, count: 4096),
                    timeout: .seconds(10),
                    interruptDescriptor: cancel.read
                )
            } catch {
                capturedError = error
            }
            finished.signal()
        }

        usleep(30_000)
        Darwin.close(cancel.write)
        XCTAssertEqual(finished.wait(timeout: .now() + .seconds(1)), .success)
        XCTAssertLessThan(ContinuousClock.now - start, .milliseconds(500))
        guard case .connectionClosed = capturedError as? TermiodClientError else {
            XCTFail("expected connectionClosed, got \(String(describing: capturedError))")
            return
        }
    }

    /// Closing the interrupt pipe wakes both `readFrame` and
    /// `BufferedFrameReader.readFrame` immediately on macOS.
    func testReadFrameAndBufferedReaderInterruptOnCancelPipe() throws {
        for buffered in [false, true] {
            let channel = try makePipe()
            let cancel = try makePipe()
            defer {
                Darwin.close(channel.read)
                Darwin.close(channel.write)
                Darwin.close(cancel.read)
            }
            Termiod.setNonBlocking(channel.read)

            let finished = DispatchSemaphore(value: 0)
            var capturedError: Error?
            let start = ContinuousClock.now
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    if buffered {
                        let reader = Termiod.BufferedFrameReader(
                            descriptor: channel.read, interruptDescriptor: cancel.read)
                        _ = try reader.readFrame()
                    } else {
                        _ = try Termiod.readFrame(channel.read, interruptDescriptor: cancel.read)
                    }
                } catch {
                    capturedError = error
                }
                finished.signal()
            }

            usleep(30_000)
            Darwin.close(cancel.write)
            XCTAssertEqual(finished.wait(timeout: .now() + .seconds(1)), .success)
            XCTAssertLessThan(ContinuousClock.now - start, .milliseconds(500))
            guard case .connectionClosed = capturedError as? TermiodClientError else {
                XCTFail("expected connectionClosed (buffered=\(buffered)), got \(String(describing: capturedError))")
                return
            }
        }
    }

    /// A non-blocking read must drain final bytes written just before the peer
    /// closed (`POLLIN | POLLHUP`), then report EOF on the next read.
    func testNonBlockingReadDrainsFinalBytesBeforeEOF() throws {
        for buffered in [false, true] {
            let channel = try makePipe()
            defer { Darwin.close(channel.read) }
            Termiod.setNonBlocking(channel.read)
            try Termiod.writeFrame(channel.write, kind: .data, payload: Data("final".utf8))
            Darwin.close(channel.write)

            if buffered {
                let reader = Termiod.BufferedFrameReader(descriptor: channel.read)
                let received = try reader.readFrame()
                XCTAssertEqual(received.kind, .data)
                XCTAssertEqual(received.payload, Data("final".utf8))
                XCTAssertThrowsError(try reader.readFrame())
            } else {
                let received = try Termiod.readFrame(channel.read)
                XCTAssertEqual(received.kind, .data)
                XCTAssertEqual(received.payload, Data("final".utf8))
                XCTAssertThrowsError(try Termiod.readFrame(channel.read))
            }
        }
    }

    // MARK: - TermiodSessionLink non-blocking connect / write / detach

    private static let helloOkJSON = Data(
        #"{"op":"hello_ok","host_id":"test-host","host":"termiod/test","client_id":"c_1","proto":1,"caps":["snapshot","events","viewport"]}"#.utf8
    )
    private static let attachedJSON = Data(
        #"{"op":"attached","session_id":"s_1","writer":true,"rows":24,"cols":80}"#.utf8
    )

    private func makeSpec() -> Termiod.CreateSpecification {
        Termiod.CreateSpecification(cwd: NSTemporaryDirectory(), argv: ["/bin/sh"], env: [], rows: 24, cols: 80)
    }

    /// `detach()` must return immediately even while `connectQueue` is blocked
    /// waiting for a hung remote/SSH handshake reply.
    func testDetachDoesNotBlockDuringHungHandshake() throws {
        let toServer = try makePipe()
        let fromServer = try makePipe()
        defer {
            Darwin.close(toServer.read)
            Darwin.close(fromServer.write)
        }

        let helloReceived = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            _ = try? Termiod.readFrame(toServer.read)
            helloReceived.signal()
            // Intentionally never reply to hello.
        }

        let link = TermiodSessionLink(
            sessionName: "hung-handshake",
            specification: makeSpec(),
            route: .local,
            rows: 24, cols: 80,
            transportOpener: { _, _ in
                Termiod.Transport.testing(
                    readDescriptor: fromServer.read,
                    writeDescriptor: toServer.write,
                    route: .local
                )
            }
        )
        link.start()
        XCTAssertEqual(helloReceived.wait(timeout: .now() + .seconds(2)), .success, "hello never arrived")

        // Keystrokes during a slow/hung handshake must not block either.
        link.send(Data("abc".utf8))

        let start = ContinuousClock.now
        link.detach()
        XCTAssertLessThan(ContinuousClock.now - start, .milliseconds(250))
    }

    private func waitOnRunLoop(seconds: TimeInterval = 2, until condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition(), Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        return condition()
    }

    /// `detach()` must never freeze the calling thread behind a wedged
    /// remote/SSH `write(2)` blocking `workQueue`.
    func testDetachDoesNotFreezeOnWedgedWritePipe() throws {
        let toServer = try makePipe()
        let fromServer = try makePipe()
        defer {
            Darwin.close(toServer.read)
            Darwin.close(fromServer.write)
        }

        DispatchQueue.global(qos: .userInitiated).async {
            guard (try? Termiod.readFrame(toServer.read)) != nil else { return }
            try? Termiod.writeFrame(fromServer.write, kind: .control, payload: Self.helloOkJSON)
            guard (try? Termiod.readFrame(toServer.read)) != nil else { return }
            try? Termiod.writeFrame(fromServer.write, kind: .control, payload: Self.attachedJSON)
            // Stop reading `toServer.read` so subsequent writes wedge on a full pipe.
        }

        var isAttached = false
        let link = TermiodSessionLink(
            sessionName: "wedged-detach",
            specification: makeSpec(),
            route: .local,
            rows: 24, cols: 80,
            writeTimeout: .seconds(5),
            detachTimeout: .milliseconds(50),
            transportOpener: { _, _ in
                Termiod.Transport.testing(
                    readDescriptor: fromServer.read,
                    writeDescriptor: toServer.write,
                    route: .local
                )
            }
        )
        link.onWriter = { isWriter in
            if isWriter { isAttached = true }
        }
        link.start()
        XCTAssertTrue(waitOnRunLoop { isAttached }, "link never attached")

        // Overfill the OS pipe buffer (typically 16-64 KiB) so `workQueue`
        // stalls inside `writeFrameLocked` waiting on `POLLOUT`.
        link.send(Data(repeating: 0x58, count: 256 * 1024))
        usleep(40_000)

        let start = ContinuousClock.now
        link.detach()
        XCTAssertLessThan(ContinuousClock.now - start, .milliseconds(500))
    }

    /// A wedged remote/SSH pipe must time out and trigger reconnect instead of
    /// silently stalling `workQueue` forever.
    func testWedgedWriteTimesOutAndTriggersReconnect() throws {
        let toServer = try makePipe()
        let fromServer = try makePipe()
        defer {
            Darwin.close(toServer.read)
            Darwin.close(fromServer.write)
        }

        let opens = OSAllocatedUnfairLock(initialState: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            guard (try? Termiod.readFrame(toServer.read)) != nil else { return }
            try? Termiod.writeFrame(fromServer.write, kind: .control, payload: Self.helloOkJSON)
            guard (try? Termiod.readFrame(toServer.read)) != nil else { return }
            try? Termiod.writeFrame(fromServer.write, kind: .control, payload: Self.attachedJSON)
        }

        var isAttached = false
        var connectionLost = false
        let link = TermiodSessionLink(
            sessionName: "wedged-reconnect",
            specification: makeSpec(),
            route: .local,
            rows: 24, cols: 80,
            writeTimeout: .milliseconds(100),
            detachTimeout: .milliseconds(50),
            transportOpener: { _, _ in
                let count = opens.withLock { value -> Int in
                    value += 1
                    return value
                }
                if count == 1 {
                    return Termiod.Transport.testing(
                        readDescriptor: fromServer.read,
                        writeDescriptor: toServer.write,
                        route: .local
                    )
                }
                throw TermiodClientError.daemonUnreachable("wedged")
            }
        )
        link.onWriter = { isWriter in
            if isWriter { isAttached = true }
        }
        link.onConnectionLost = { _ in
            connectionLost = true
        }
        link.start()
        defer { link.detach() }
        XCTAssertTrue(waitOnRunLoop { isAttached }, "link never attached")

        link.send(Data(repeating: 0x59, count: 256 * 1024))
        XCTAssertTrue(waitOnRunLoop { connectionLost }, "wedged write never triggered reconnect")
    }

    /// Keystrokes typed while `connectQueue` is still handshaking queue onto
    /// `workQueue` immediately and flush in order once attached.
    func testKeystrokesQueuedDuringSlowConnectFlushOnAttach() throws {
        let toServer = try makePipe()
        let fromServer = try makePipe()
        defer {
            Darwin.close(toServer.read)
            Darwin.close(fromServer.write)
        }

        let allowReply = DispatchSemaphore(value: 0)
        let gotData = DispatchSemaphore(value: 0)
        var receivedData = Data()
        DispatchQueue.global(qos: .userInitiated).async {
            guard (try? Termiod.readFrame(toServer.read)) != nil else { return }
            _ = allowReply.wait(timeout: .now() + .seconds(2))
            try? Termiod.writeFrame(fromServer.write, kind: .control, payload: Self.helloOkJSON)
            guard (try? Termiod.readFrame(toServer.read)) != nil else { return }
            try? Termiod.writeFrame(fromServer.write, kind: .control, payload: Self.attachedJSON)
            if let frame = try? Termiod.readFrame(toServer.read), frame.kind == .data {
                receivedData = frame.payload
                gotData.signal()
            }
        }

        let link = TermiodSessionLink(
            sessionName: "queued-during-connect",
            specification: makeSpec(),
            route: .local,
            rows: 24, cols: 80,
            transportOpener: { _, _ in
                Termiod.Transport.testing(
                    readDescriptor: fromServer.read,
                    writeDescriptor: toServer.write,
                    route: .local
                )
            }
        )
        link.start()
        defer { link.detach() }

        // Typed while `connectQueue` is blocked waiting on `hello_ok`.
        link.send(Data("hello".utf8))
        usleep(30_000)
        allowReply.signal()

        XCTAssertEqual(gotData.wait(timeout: .now() + .seconds(2)), .success)
        XCTAssertEqual(receivedData, Data("hello".utf8))
    }
}
