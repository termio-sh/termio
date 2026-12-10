import XCTest
@testable import termio

/// The Files tab: a list click shows one file and closes the one it replaces, Open to
/// the Side keeps two tiles, and closing a tile leaves its partner.
final class ToolDetailTests: XCTestCase {
    private let a = URL(fileURLWithPath: "/repo/a.md")
    private let b = URL(fileURLWithPath: "/repo/b.swift")
    private let c = URL(fileURLWithPath: "/repo/c.pdf")

    private func opened(_ urls: URL...) -> ToolDetail {
        var detail = ToolDetail()
        for url in urls { detail.open(ToolFile(url: url)) }
        return detail
    }

    func testOpenClosesTheFileItReplaces() {
        let detail = opened(a, b)
        XCTAssertEqual(detail.shown, [b])
        XCTAssertEqual(detail.active, b)
        XCTAssertEqual(detail.files.map(\.url), [b])
    }

    func testOpenBesideShowsTwoAndReplacesTheInactiveOne() {
        var detail = opened(a)
        detail.openBeside(ToolFile(url: b))
        XCTAssertEqual(detail.shown, [a, b])
        XCTAssertEqual(detail.active, b)
        detail.openBeside(ToolFile(url: c))
        XCTAssertEqual(detail.shown, [c, b])
        XCTAssertEqual(detail.active, c)
        XCTAssertEqual(Set(detail.files.map(\.url)), [b, c])
    }

    func testOpenBesideWithNothingOpenOpensOneTile() {
        var detail = ToolDetail()
        detail.openBeside(ToolFile(url: a))
        XCTAssertEqual(detail.shown, [a])
        XCTAssertEqual(detail.active, a)
    }

    func testOpenInASplitKeepsTheOtherTile() {
        var detail = opened(a)
        detail.openBeside(ToolFile(url: b))
        detail.open(ToolFile(url: c))
        XCTAssertEqual(detail.shown, [a, c])
        XCTAssertEqual(detail.active, c)
        XCTAssertEqual(Set(detail.files.map(\.url)), [a, c])
    }

    func testOpeningAShownFileOnlyMakesItActive() {
        var detail = opened(a)
        detail.openBeside(ToolFile(url: b))
        detail.open(ToolFile(url: a))
        XCTAssertEqual(detail.shown, [a, b])
        XCTAssertEqual(detail.active, a)
    }

    func testClosingATileLeavesItsPartner() {
        var detail = opened(a)
        detail.openBeside(ToolFile(url: b))
        detail.remove(b)
        XCTAssertEqual(detail.shown, [a])
        XCTAssertEqual(detail.active, a)
        detail.close()
        XCTAssertTrue(detail.files.isEmpty)
        XCTAssertTrue(detail.shown.isEmpty)
        XCTAssertNil(detail.active)
    }

    func testOneFileFillsTheCardUntilASplit() {
        var detail = opened(a, b)
        XCTAssertTrue(detail.showsOneFile)
        detail.openBeside(ToolFile(url: a))
        XCTAssertFalse(detail.showsOneFile)
        detail.remove(a)
        XCTAssertTrue(detail.showsOneFile)
        detail.removeFiles()
        XCTAssertFalse(detail.showsOneFile)
    }
}
