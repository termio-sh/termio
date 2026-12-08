import XCTest
@testable import termio

/// The Files tab's stack: a list click replaces the active tile, a split keeps
/// two tiles, the last tile never folds, and closing brings the newest folded file back.
final class ToolDetailTests: XCTestCase {
    private let a = URL(fileURLWithPath: "/repo/a.md")
    private let b = URL(fileURLWithPath: "/repo/b.swift")
    private let c = URL(fileURLWithPath: "/repo/c.pdf")

    private func opened(_ urls: URL...) -> ToolDetail {
        var detail = ToolDetail()
        for url in urls { detail.open(ToolFile(url: url)) }
        return detail
    }

    func testOpenReplacesTheActiveTile() {
        let detail = opened(a, b)
        XCTAssertEqual(detail.shown, [b])
        XCTAssertEqual(detail.active, b)
        XCTAssertEqual(detail.folded.map(\.url), [a])
    }

    func testSplitShowsTwoAndReplacesTheInactiveOne() {
        var detail = opened(a, b, c)
        detail.split(a)
        XCTAssertEqual(detail.shown, [c, a])
        XCTAssertEqual(detail.active, a)
        detail.split(b)
        XCTAssertEqual(detail.shown, [b, a])
        XCTAssertEqual(detail.active, b)
    }

    func testOpenInASplitKeepsTheOtherTile() {
        var detail = opened(a, b)
        detail.split(a)
        detail.open(ToolFile(url: c))
        XCTAssertEqual(detail.shown, [b, c])
        XCTAssertEqual(detail.active, c)
    }

    func testTheLastTileNeverFolds() {
        var detail = opened(a, b)
        detail.fold(b)
        XCTAssertEqual(detail.shown, [b])
        detail.split(a)
        detail.fold(a)
        XCTAssertEqual(detail.shown, [b])
        XCTAssertEqual(detail.active, b)
    }

    func testClosingTheLastTileShowsTheNewestFoldedFile() {
        var detail = opened(a, b, c)
        detail.remove(c)
        XCTAssertEqual(detail.shown, [b])
        XCTAssertEqual(detail.active, b)
        detail.close()
        detail.close()
        XCTAssertTrue(detail.files.isEmpty)
        XCTAssertNil(detail.active)
    }

    func testOneFileFillsTheCardUntilASplit() {
        var detail = opened(a, b)
        XCTAssertTrue(detail.showsOneFile)
        detail.split(a)
        XCTAssertFalse(detail.showsOneFile)
        detail.fold(a)
        XCTAssertTrue(detail.showsOneFile)
        detail.removeFiles()
        XCTAssertFalse(detail.showsOneFile)
    }
}
