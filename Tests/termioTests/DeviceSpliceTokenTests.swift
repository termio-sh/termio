import XCTest
@testable import termio

/// The splice's handshake check is the whole gate in front of a raw daemon
/// socket, so it is tested where a socket is not needed: what it accepts, and
/// what a near miss does.
final class DeviceSpliceTokenTests: XCTestCase {
    func testAcceptsTheTokenBehindTheDaemonPrefix() {
        XCTAssertTrue(DeviceSpliceServer.carries(token: "s3cret", in: "termiod.s3cret"))
    }

    func testRefusesAnotherToken() {
        XCTAssertFalse(DeviceSpliceServer.carries(token: "s3cret", in: "termiod.s3crea"))
    }

    /// A prefix of the real token is the shape a length-agnostic comparison
    /// would let through byte by byte.
    func testRefusesAPrefixOfTheToken() {
        XCTAssertFalse(DeviceSpliceServer.carries(token: "s3cret", in: "termiod.s3cre"))
    }

    /// The subprotocol is how the daemon spells it; a bare token is what a
    /// client that guessed at the contract would send.
    func testRefusesTheTokenWithoutThePrefix() {
        XCTAssertFalse(DeviceSpliceServer.carries(token: "s3cret", in: "s3cret"))
    }

    func testRefusesAnEmptyOffer() {
        XCTAssertFalse(DeviceSpliceServer.carries(token: "s3cret", in: ""))
        XCTAssertFalse(DeviceSpliceServer.carries(token: "s3cret", in: "termiod."))
    }

    /// The phone and the daemon derive the port from the channel the same way,
    /// and the tunnel fronts the port the splice server binds.
    func testServedPortFollowsTheChannelsDevicePort() {
        XCTAssertEqual(DeviceSpliceServer.defaultPort, AppChannel.devicePort)
        XCTAssertEqual(PhoneServing.port, AppChannel.devicePort)
    }

    /// While a tunnel provider is starting or failed, `resolvedBase` must stay
    /// nil rather than falling back to the LAN address and minting a LAN QR.
    func testTunnelStartingDoesNotFallBackToLANBase() throws {
        XCTAssertNil(PairingModel.resolvedBase(
            onTunnel: true,
            tunnelStatus: .starting,
            usesBuiltInTailscale: false,
            builtInURL: nil,
            servedHost: "192.168.1.5",
            devicePort: 8795
        ))
        XCTAssertNil(PairingModel.resolvedBase(
            onTunnel: true,
            tunnelStatus: .failed("offline"),
            usesBuiltInTailscale: false,
            builtInURL: nil,
            servedHost: "192.168.1.5",
            devicePort: 8795
        ))
        let publicURL = try XCTUnwrap(URL(string: "https://example.trycloudflare.com"))
        XCTAssertEqual(
            PairingModel.resolvedBase(
                onTunnel: true,
                tunnelStatus: .running(publicURL),
                usesBuiltInTailscale: false,
                builtInURL: nil,
                servedHost: "192.168.1.5",
                devicePort: 8795
            ),
            "https://example.trycloudflare.com"
        )
        XCTAssertEqual(
            PairingModel.resolvedBase(
                onTunnel: false,
                tunnelStatus: .off,
                usesBuiltInTailscale: false,
                builtInURL: nil,
                servedHost: "192.168.1.5",
                devicePort: 8795
            ),
            "http://192.168.1.5:8795"
        )
    }
}
