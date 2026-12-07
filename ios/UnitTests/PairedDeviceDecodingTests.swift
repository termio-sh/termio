@testable import TermioMobile
import TermioShared
import XCTest

/// The paired-device list decodes with `try?` and returns `[]` on failure, so a
/// decode that stops working does not throw, log, or crash — it silently
/// unpairs every machine the user has, and the app looks like it was never set
/// up. That makes every field added to `PairedMac` a compatibility question,
/// and this the test that answers it.
final class PairedDeviceDecodingTests: XCTestCase {
    private func load(_ json: String) -> (kept: [PairedMac], droppedAny: Bool) {
        DeviceLink.decodePairings(Data(json.utf8))
    }

    /// What this release writes has to survive a round trip, or the next launch
    /// is the one that unpairs everything.
    func testADeviceEntryRoundTrips() throws {
        let device = PairedMac(
            id: "h_1", name: "box", address: "ws://127.0.0.1:8790/ws",
            token: "secret", origin: "http://127.0.0.1:8790"
        )
        let data = try JSONEncoder().encode([device])
        let loaded = DeviceLink.decodePairings(data)
        XCTAssertEqual(loaded.kept, [device])
        XCTAssertFalse(loaded.droppedAny)
    }

    /// An entry the previous release saved carries a `kind` this one no longer
    /// reads. It has to keep working: it is the pairing people have today.
    func testADeviceEntrySavedWithAKindStillLoads() {
        let loaded = load("""
        [{"id":"h_1","name":"box","address":"ws://127.0.0.1:8790/ws","token":"secret",
          "kind":"termiod","origin":"http://127.0.0.1:8790"}]
        """)
        XCTAssertEqual(loaded.kept.map(\.id), ["h_1"])
        XCTAssertFalse(loaded.droppedAny)
    }

    /// The token rides the subprotocol, never the URL: a `?t=` on the Upgrade
    /// line is the proxy-log leak that placement exists to close.
    func testTheTokenStaysOffTheDialURL() {
        let device = PairedMac(
            id: "h_1", name: "box", address: "ws://127.0.0.1:8790/ws",
            token: "secret", origin: "http://127.0.0.1:8790")
        XCTAssertEqual(device.endpoint?.url.absoluteString, "ws://127.0.0.1:8790/ws")
        XCTAssertEqual(device.endpoint?.token, "secret")
        XCTAssertEqual(device.endpoint?.origin, "http://127.0.0.1:8790")
    }
}

/// The wire a Mac used to serve on port 8787 is gone. What it left behind — a
/// saved entry, a printed QR, a typed host name — has to be turned away in
/// words, never dialled and never shown as a row that cannot connect.
final class RetiredPairingTests: XCTestCase {
    func testASavedEntryForTheOldWireIsDroppedOnLoad() {
        let loaded = DeviceLink.decodePairings(Data("""
        [{"id":"mac_1","name":"Studio","address":"ws://studio.local:8787","token":"abc"},
         {"id":"mac_2","name":"Mini","address":"ws://mini.local:8787","token":"abc","kind":"companion"},
         {"id":"h_1","name":"box","address":"ws://127.0.0.1:8790/ws","token":"secret",
          "kind":"termiod","origin":"http://127.0.0.1:8790"}]
        """.utf8))
        XCTAssertEqual(loaded.kept.map(\.id), ["h_1"])
        XCTAssertTrue(loaded.droppedAny)
    }

    func testAListOfOnlyOldEntriesLoadsEmpty() {
        let loaded = DeviceLink.decodePairings(Data(
            #"[{"id":"mac_1","name":"Studio","address":"ws://studio.local:8787"}]"#.utf8))
        XCTAssertTrue(loaded.kept.isEmpty)
        XCTAssertTrue(loaded.droppedAny)
    }

    func testAnOldAddressIsRefusedWithTheSentenceThatSaysWhatToDo() {
        for old in ["ws://studio.local:8787/?t=abc", "https://box.trycloudflare.com", "studio.local"] {
            var outcome: Result<Void, DeviceLink.PairingFailure>?
            XCTAssertFalse(DeviceLink.pair(rawAddress: old) { outcome = $0 }, old)
            guard case .failure(let failure) = outcome else {
                XCTFail("\(old) was not refused")
                continue
            }
            XCTAssertEqual(failure, .retiredAddress, old)
            XCTAssertTrue(failure.message.contains("Mac"), failure.message)
        }
    }

    func testSomethingThatWasNeverAnAddressIsSimplyUnreadable() {
        for junk in ["", "   ", "WIFI:S:home;T:WPA;P:secret;;", "termio://session/abc", "ssh://studio.local"] {
            var outcome: Result<Void, DeviceLink.PairingFailure>?
            XCTAssertFalse(DeviceLink.pair(rawAddress: junk) { outcome = $0 }, junk)
            guard case .failure(let failure) = outcome else {
                XCTFail("\(junk) was not refused")
                continue
            }
            XCTAssertEqual(failure, .unreadableAddress, junk)
        }
    }

    /// The dev launch argument takes the same invite a scan does, and nothing
    /// else — an old `ws://` URL points a dev run at nothing.
    func testTheLaunchArgumentTakesAnInviteOnly() {
        let invite = "termio://device?url=http%3A%2F%2F127.0.0.1%3A8790%2F&token=abc&host_id=h_1&proto=1"
        let endpoint = RosterStore.launchEndpoint(in: ["app", "-device-invite", invite])
        XCTAssertEqual(endpoint?.url.absoluteString, "ws://127.0.0.1:8790/ws")
        XCTAssertEqual(endpoint?.token, "abc")
        XCTAssertEqual(endpoint?.origin, "http://127.0.0.1:8790")
        XCTAssertNil(RosterStore.launchEndpoint(in: ["app", "-device-invite", "ws://127.0.0.1:8787/?t=abc"]))
        XCTAssertNil(RosterStore.launchEndpoint(in: ["app", "-device-invite"]))
        XCTAssertNil(RosterStore.launchEndpoint(in: ["app"]))
    }
}

/// The invite is the only thing between a QR code and a saved pairing, and a
/// half-read one must refuse rather than pair against a guess.
final class DeviceInviteParsingTests: XCTestCase {
    func testAWholeInviteParses() throws {
        let invite = try XCTUnwrap(DeviceLink.parseDeviceInvite(
            "termio://device?url=http%3A%2F%2F127.0.0.1%3A8790%2F&token=abc&host_id=h_1&proto=1"
        ))
        XCTAssertEqual(invite.url.absoluteString, "ws://127.0.0.1:8790/ws")
        XCTAssertEqual(invite.token, "abc")
        XCTAssertEqual(invite.hostID, "h_1")
        XCTAssertEqual(invite.origin, "http://127.0.0.1:8790")
    }

    /// Behind a TLS terminator the listener is published under a path
    /// (Tailscale Serve's `--set-path=/termio`), which does not get rewritten —
    /// so `/ws` hangs off whatever the operator published.
    func testAPublishedPathKeepsItsPrefix() throws {
        let invite = try XCTUnwrap(DeviceLink.parseDeviceInvite(
            "termio://device?url=https%3A%2F%2Fbox.tailnet.ts.net%2Ftermio%2F&token=abc&host_id=h_1&proto=1"
        ))
        XCTAssertEqual(invite.url.absoluteString, "wss://box.tailnet.ts.net/termio/ws")
        XCTAssertEqual(invite.origin, "https://box.tailnet.ts.net")
    }

    func testAnInviteMissingAFieldIsRefused() {
        XCTAssertNil(DeviceLink.parseDeviceInvite(
            "termio://device?url=http%3A%2F%2F127.0.0.1%3A8790%2F&host_id=h_1"))
        XCTAssertNil(DeviceLink.parseDeviceInvite("termio://device?token=abc&host_id=h_1"))
    }

    /// An address for the retired wire is not an invite, and must not be
    /// misread as one.
    func testAnOldAddressIsNotAnInvite() {
        XCTAssertNil(DeviceLink.parseDeviceInvite("ws://studio.local:8787/?t=abc"))
        XCTAssertNil(DeviceLink.parseDeviceInvite("studio.local"))
    }

    /// A hostless base URL parses in `URLComponents` with an empty `host`
    /// rather than `nil`, and must be refused here instead of timing out at dial.
    func testAnInviteWithAnEmptyHostIsRefused() {
        for bad in [
            "termio://device?url=http%3A%2F%2F&token=abc&host_id=h_1&proto=1",
            "termio://device?url=http%3A%2F%2F%2Fpath&token=abc&host_id=h_1&proto=1",
            "termio://device?url=http%3A%2F%2F%3A8790&token=abc&host_id=h_1&proto=1",
        ] {
            XCTAssertNil(DeviceLink.parseDeviceInvite(bad), bad)
        }
    }
}
