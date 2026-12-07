import XCTest
@testable import termio

/// A tab id is printed by two programs, this app and termiod's Rust CLI, and an
/// agent pastes one's output into the other. The vectors are shared with the
/// Rust tests, so a drift on either side fails here or there.
final class TabIDTests: XCTestCase {
    private let vectors: [(String, String)] = [
        ("00000000-0000-0000-0000-000000000000", "tab_00000000000000000000000000"),
        ("00000000-0000-0000-0000-000000000001", "tab_00000000000000000000000001"),
        ("0188bac7-4afa-78aa-bc3b-bd1eef28d881", "tab_01h2xcejqtf2nbrexx3vqjhp41"),
        ("ffffffff-ffff-ffff-ffff-ffffffffffff", "tab_7zzzzzzzzzzzzzzzzzzzzzzzzz"),
    ]

    func testEncodesEveryVector() throws {
        for (uuid, tab) in vectors {
            let id = try XCTUnwrap(UUID(uuidString: uuid))
            XCTAssertEqual(TabID.encode(id), tab)
        }
    }

    func testDecodesEveryVector() throws {
        for (uuid, tab) in vectors {
            XCTAssertEqual(TabID.decode(tab), try XCTUnwrap(UUID(uuidString: uuid)))
        }
    }

    func testRoundTripsRandomIDs() {
        for _ in 0 ..< 100 {
            let id = UUID()
            XCTAssertEqual(TabID.decode(TabID.encode(id)), id)
        }
    }

    func testAcceptsUppercaseByLoweringFirst() throws {
        XCTAssertEqual(TabID.decode("TAB_01H2XCEJQTF2NBREXX3VQJHP41"),
                       try XCTUnwrap(UUID(uuidString: "0188bac7-4afa-78aa-bc3b-bd1eef28d881")))
    }

    func testRejectsWrongLength() {
        XCTAssertNil(TabID.decode("tab_01h2xcejqtf2nbrexx3vqjhp4"))
        XCTAssertNil(TabID.decode("tab_01h2xcejqtf2nbrexx3vqjhp411"))
        XCTAssertNil(TabID.decode("tab_"))
    }

    func testRejectsCharactersOutsideTheAlphabet() {
        // Crockford leaves out i, l, o and u.
        XCTAssertNil(TabID.decode("tab_01h2xcejqtf2nbrexx3vqjhp4u"))
        XCTAssertNil(TabID.decode("tab_01h2xcejqtf2nbrexx3vqjhp4-"))
    }

    func testRejectsAValueWiderThan128Bits() {
        XCTAssertNil(TabID.decode("tab_80000000000000000000000000"))
        XCTAssertNil(TabID.decode("tab_zzzzzzzzzzzzzzzzzzzzzzzzzz"))
    }

    func testRejectsAMissingOrForeignPrefix() {
        XCTAssertNil(TabID.decode("01h2xcejqtf2nbrexx3vqjhp41"))
        XCTAssertNil(TabID.decode("user_01h2xcejqtf2nbrexx3vqjhp41"))
    }

    func testLinkIsOpaqueAndRoundTrips() throws {
        let id = try XCTUnwrap(UUID(uuidString: "0188bac7-4afa-78aa-bc3b-bd1eef28d881"))
        let link = TermioStore.tabLink(for: id)
        XCTAssertEqual(link, "\(AppChannel.urlScheme):tab_01h2xcejqtf2nbrexx3vqjhp41")
        XCTAssertEqual(TermioStore.sessionID(fromLink: link), id)
        XCTAssertEqual(TermioStore.sessionID(fromLink: link + "?host=box"), id)
        XCTAssertNil(TermioStore.sessionID(fromLink: "termio://session/\(id.uuidString.lowercased())"))
        XCTAssertNil(TermioStore.sessionID(fromLink: "other:tab_01h2xcejqtf2nbrexx3vqjhp41"))
    }
}
