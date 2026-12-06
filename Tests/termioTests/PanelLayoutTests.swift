import XCTest
@testable import termio

/// A card's panel (`PaneCard.panelLayout`): maximizing lays the panel over the whole body while
/// the terminal keeps the rect it had beside the panel — a changed rect would resize the shell.
@MainActor
final class PanelLayoutTests: XCTestCase {
    private let wideCard = CGRect(x: 0, y: 0, width: 1400, height: 800)

    func testMaximizedPanelCoversTheBodyAndKeepsTheTerminalRect() {
        let beside = PaneCard.panelLayout(in: wideCard, isOpen: true, width: 320)
        let maximized = PaneCard.panelLayout(in: wideCard, isOpen: true, width: 320, maximized: true)

        XCTAssertFalse(beside.covers)
        XCTAssertTrue(maximized.covers)
        XCTAssertEqual(maximized.frame, PaneCard.terminalRect(in: wideCard))
        XCTAssertEqual(maximized.terminal, beside.terminal)
    }

    func testMaximizingACardTooNarrowForBothChangesNothing() {
        let narrow = CGRect(x: 0, y: 0, width: 300, height: 800)
        let covering = PaneCard.panelLayout(in: narrow, isOpen: true, width: 320)
        let maximized = PaneCard.panelLayout(in: narrow, isOpen: true, width: 320, maximized: true)

        XCTAssertTrue(covering.covers)
        XCTAssertEqual(maximized.terminal, covering.terminal)
        XCTAssertEqual(maximized.frame, covering.frame)
    }

    func testAClosedPanelIgnoresMaximize() {
        let closed = PaneCard.panelLayout(in: wideCard, isOpen: false, width: 320, maximized: true)

        XCTAssertNil(closed.frame)
        XCTAssertFalse(closed.covers)
    }
}
