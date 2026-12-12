import XCTest
import TermioShared
@testable import termio

/// `Termiod.developmentDaemonCandidates` — the checkout half of daemon
/// resolution. The bundle half cannot be tested from `swift test` (the test
/// process has no `.app`, which is exactly the case the checkout half exists
/// for), so what is pinned here is the fallback that must keep a developer
/// working and, above all, that resolution is anchored at the running binary
/// rather than at the working directory: a Finder-launched app has cwd `/`, and
/// the previous fallback resolved `/termiod/target/debug/termiod` there — the
/// reason no released build could start a daemon.
final class TermiodDaemonBinaryTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("termiod-resolution-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
        try super.tearDownWithError()
    }

    private func makeCheckout(at directory: URL) throws {
        let daemon = directory.appendingPathComponent("termiod")
        try FileManager.default.createDirectory(at: daemon, withIntermediateDirectories: true)
        try Data("[package]\nname = \"termiod\"\n".utf8)
            .write(to: daemon.appendingPathComponent("Cargo.toml"))
    }

    /// The `.build/<triple>/debug/termio` case: a bare SwiftPM binary sitting
    /// three levels below the checkout it was built in.
    func testFindsTheCheckoutAboveASwiftPMBinary() throws {
        try makeCheckout(at: root)
        let binaryDirectory = root.appendingPathComponent(".build/arm64-apple-macosx/debug")
        try FileManager.default.createDirectory(at: binaryDirectory, withIntermediateDirectories: true)

        let candidates = Termiod.developmentDaemonCandidates(near: binaryDirectory)

        XCTAssertEqual(candidates, [
            root.appendingPathComponent("termiod/target/release/termio").path,
            root.appendingPathComponent("termiod/target/debug/termio").path,
        ], "release before debug, both anchored at the checkout, not at the cwd")
    }

    /// The `.app`-assembled-at-the-repo-root case: `Contents/MacOS` is two
    /// levels down, and the daemon in the checkout is the right answer when the
    /// bundle carries none (a dev build made without a Rust toolchain).
    func testFindsTheCheckoutAboveAnAppBundle() throws {
        try makeCheckout(at: root)
        let binaryDirectory = root.appendingPathComponent("termio-dev.app/Contents/MacOS")
        try FileManager.default.createDirectory(at: binaryDirectory, withIntermediateDirectories: true)

        XCTAssertEqual(Termiod.developmentDaemonCandidates(near: binaryDirectory).first,
                       root.appendingPathComponent("termiod/target/release/termio").path)
    }

    /// The shipped case: an app in /Applications has no checkout above it, and
    /// answering with a path anyway is what produced `/termiod/target/debug/termiod`.
    func testAnswersNothingWithNoCheckoutAbove() throws {
        let binaryDirectory = root.appendingPathComponent("Applications/termio.app/Contents/MacOS")
        try FileManager.default.createDirectory(at: binaryDirectory, withIntermediateDirectories: true)

        XCTAssertEqual(Termiod.developmentDaemonCandidates(near: binaryDirectory), [])
    }

    /// The walk stops rather than running to `/`: a `termiod/Cargo.toml` far
    /// enough above the binary is somebody else's checkout, not this build's.
    func testStopsWalkingBeforeTheFilesystemRoot() throws {
        try makeCheckout(at: root)
        let deep = root.appendingPathComponent("a/b/c/d/e/f/g/h/i")
        try FileManager.default.createDirectory(at: deep, withIntermediateDirectories: true)

        XCTAssertEqual(Termiod.developmentDaemonCandidates(near: deep), [])
    }

    /// The development override outranks everything, including a bundled daemon
    /// — it is what a developer sets to run a build they just made.
    func testEnvironmentOverrideWins() throws {
        let override = root.appendingPathComponent("my-termiod").path
        setenv("TERMIO_TERMIOD_BIN", override, 1)
        defer { unsetenv("TERMIO_TERMIOD_BIN") }

        XCTAssertEqual(Termiod.daemonBinaryPath(), override)
    }

    /// The one binary starts its server as `server run`; a file named
    /// `termiod*` is an older build, or an override, that knows only `serve`.
    func testStartArgumentsFollowTheFileName() {
        XCTAssertEqual(Termiod.serverStartArguments(for: "/Applications/termio.app/Contents/Resources/termio"),
                       ["server", "run"])
        XCTAssertEqual(Termiod.serverStartArguments(for: "/tmp/build/termiod"), ["serve"])
    }

    /// A dev bundle built without Rust ships `scripts/termio` under `termio-dev`.
    /// That script is executable on disk, so resolution must reject `#!` files
    /// and fall through to a native checkout build instead of spawning the script.
    func testShebangScriptInBundleFallsThroughToCheckoutBinary() throws {
        try makeCheckout(at: root)
        let resources = root.appendingPathComponent("termio-dev.app/Contents/Resources")
        let macOS = root.appendingPathComponent("termio-dev.app/Contents/MacOS")
        let debugTarget = root.appendingPathComponent("termiod/target/debug")
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: debugTarget, withIntermediateDirectories: true)

        let script = resources.appendingPathComponent("termio-dev")
        try Data("#!/bin/sh\necho not a server\n".utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

        XCTAssertFalse(Termiod.isNativeExecutable(atPath: script.path))
        XCTAssertFalse(Termiod.isNativeExecutable(atPath: resources.path))

        let native = debugTarget.appendingPathComponent("termio")
        try Data([0xCF, 0xFA, 0xED, 0xFE, 0x00, 0x00]).write(to: native)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: native.path)

        XCTAssertTrue(Termiod.isNativeExecutable(atPath: native.path))
        XCTAssertEqual(
            Termiod.daemonBinaryPath(bundledPath: script.path, executableDirectory: macOS),
            native.path
        )
    }

    /// The server runs out of `Contents/Helpers/<name>.app`, so macOS lists it
    /// by that bundle's name. A helper holding only a script is not a server.
    func testFindsTheServerInsideItsHelperBundle() throws {
        let app = root.appendingPathComponent("termio.app")
        XCTAssertNil(Termiod.serverHelperBinaryPath(in: app))

        let macOS = app.appendingPathComponent("Contents/Helpers/Termio Server.app/Contents/MacOS")
        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
        let server = macOS.appendingPathComponent(Termiod.daemonBinaryName)
        try Data("#!/bin/sh\n".utf8).write(to: server)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: server.path)
        XCTAssertNil(Termiod.serverHelperBinaryPath(in: app))

        try Data([0xCF, 0xFA, 0xED, 0xFE, 0x00, 0x00]).write(to: server)
        let found = try XCTUnwrap(Termiod.serverHelperBinaryPath(in: app))
        XCTAssertEqual(URL(fileURLWithPath: found).resolvingSymlinksInPath().path,
                       server.resolvingSymlinksInPath().path)
    }

    // MARK: - Channel scoping

    /// The dev build and the release app must not land on one socket. The socket
    /// is the rendezvous for a whole session table — in Rust `state_dir()` is the
    /// socket's own directory, so `host.id` and the roster hang off it too — and
    /// sharing it makes the two channels **one device**: each is handed the
    /// other's sessions to draw under Also Running, and each can kill them.
    func testTheDevChannelDerivesItsOwnSocket() {
        let environment = ["TMPDIR": "/var/folders/xx/T/"]
        let release = Termiod.socketPath(channelSuffix: "", environment: environment)
        let dev = Termiod.socketPath(channelSuffix: "-dev", environment: environment)

        XCTAssertNotEqual(release, dev)
        XCTAssertTrue(dev.hasSuffix("-dev/termiod.sock"), dev)
        XCTAssertEqual(URL(fileURLWithPath: release).deletingLastPathComponent().path + "-dev",
                       URL(fileURLWithPath: dev).deletingLastPathComponent().path)
    }

    /// The release channel's suffix is empty, so its path is byte-identical to
    /// the one it had before channels were scoped. Anything else would strand
    /// every session running under a shipped termio the day this ships.
    func testTheReleaseChannelSocketIsUnchanged() {
        let path = Termiod.socketPath(channelSuffix: "",
                                      environment: ["TMPDIR": "/var/folders/xx/T"])

        XCTAssertEqual(path, "/var/folders/xx/T/termiod-\(getuid())/termiod.sock")
    }

    /// `TERMIOD_SOCK` still outranks the channel. It is how the tests and a
    /// deliberate side-by-side daemon isolate, and a channel must not quietly
    /// redirect a path the user pinned by hand.
    func testAPinnedSocketOutranksTheChannel() {
        let path = Termiod.socketPath(
            channelSuffix: "-dev",
            environment: ["TERMIOD_SOCK": "/tmp/pinned/termiod.sock", "TMPDIR": "/var/folders/xx/T"])

        XCTAssertEqual(path, "/tmp/pinned/termiod.sock")
    }

    /// `$XDG_RUNTIME_DIR` is the preferred base on the systems that set it, and
    /// it carries the channel too — otherwise the scoping holds on macOS and
    /// silently does not on a Linux box reached over SSH.
    func testTheRuntimeDirectoryBaseCarriesTheChannel() {
        let path = Termiod.socketPath(channelSuffix: "-dev",
                                      environment: ["XDG_RUNTIME_DIR": "/run/user/501"])

        XCTAssertEqual(path, "/run/user/501/termiod-dev/termiod.sock")
    }

    /// What the app hands the daemon as `TERMIO_CHANNEL`. The release channel is
    /// named rather than left empty: the daemon may be spawned from a process
    /// that already has the variable set, and an unset key would let that value
    /// through to redirect it.
    func testTheReleaseChannelIsNamedNotOmitted() {
        XCTAssertFalse(Termiod.channelName.isEmpty)
    }

    /// The durable-state mirror of termiod/src/paths.rs: per channel, under
    /// Application Support — and back beside the socket the moment
    /// `TERMIOD_SOCK` pins one, so a test daemon's token never shadows the
    /// real one's.
    func testDurableStateDirectoryIsChannelScoped() {
        let release = Termiod.durableStateDirectory(
            channelSuffix: "", environment: [:], home: "/Users/u")
        let dev = Termiod.durableStateDirectory(
            channelSuffix: "-dev", environment: [:], home: "/Users/u")
        XCTAssertEqual(release, "/Users/u/Library/Application Support/termio")
        XCTAssertEqual(dev, "/Users/u/Library/Application Support/termio-dev")
    }

    func testPinnedSocketKeepsDurableStateBesideIt() {
        let pinned = Termiod.durableStateDirectory(
            channelSuffix: "",
            environment: ["TERMIOD_SOCK": "/tmp/test-daemon/termiod.sock"],
            home: "/Users/u")
        XCTAssertEqual(pinned, "/tmp/test-daemon")
    }

    /// A shipped `.app` ignores a pinned socket and stays on its channel.
    ///
    /// Every termio tab exports `TERMIOD_SOCK`, and macOS `open` hands the
    /// caller's environment to the app it launches, so without this a dev build
    /// started from a release session bound to the *release* daemon while
    /// keeping its dev bundle id, dev state directory and dev companion port.
    /// Two apps then shared one session table, each drawing and able to kill
    /// what the other was running — and every measurement taken against that
    /// app was of the wrong process.
    func testABundleIgnoresAPinnedSocketAndStaysOnItsChannel() {
        let leaked = ["TERMIOD_SOCK": "/var/tmp/termiod-501/termiod.sock",
                      "TMPDIR": "/var/folders/xx/T"]

        XCTAssertEqual(
            Termiod.socketPath(channelSuffix: "-dev", environment: leaked, bundled: true),
            "/var/folders/xx/T/termiod-\(getuid())-dev/termiod.sock")
        XCTAssertEqual(
            Termiod.socketPath(channelSuffix: "-dev", environment: leaked, bundled: false),
            "/var/tmp/termiod-501/termiod.sock",
            "the unbundled case — swift run and this test suite — still honours the pin")
    }

    /// The durable state directory follows the socket, so it has to answer the
    /// bundle question the same way. Disagreeing would put the pairing token
    /// and `host.id` beside one daemon while the app talked to another.
    func testABundleKeepsDurableStateOnItsChannelDespiteAPinnedSocket() {
        let leaked = ["TERMIOD_SOCK": "/var/tmp/termiod-501/termiod.sock"]

        XCTAssertEqual(
            Termiod.durableStateDirectory(
                channelSuffix: "-dev", environment: leaked, home: "/Users/u", bundled: true),
            "/Users/u/Library/Application Support/termio-dev")
        XCTAssertEqual(
            Termiod.durableStateDirectory(
                channelSuffix: "-dev", environment: leaked, home: "/Users/u", bundled: false),
            "/var/tmp/termiod-501")
    }
}
