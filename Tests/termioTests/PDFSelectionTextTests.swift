import XCTest
@testable import termio

/// A PDF has no paragraphs, only typeset lines, so a selection comes back broken at every
/// line ending and hyphenated at every margin. Pasted into an agent's prompt that reads as
/// a column of fragments — which is the whole reason quoting a paper into a terminal is
/// miserable. These are the joins that have to be right.
final class PDFSelectionTextTests: XCTestCase {
    func testWrappedLinesRejoinIntoOneParagraph() {
        let raw = """
        The terminal is the interface, and the session
        lives on the box rather than in the
        connection.
        """
        XCTAssertEqual(
            PDFSelectionText.unwrapped(raw),
            "The terminal is the interface, and the session lives on the box rather than in the connection.")
    }

    func testHyphenAtTheMarginIsHealed() {
        XCTAssertEqual(PDFSelectionText.unwrapped("inter-\npretation"), "interpretation")
    }

    /// A hyphen the author typed is not a line break: the next line starting with a capital
    /// or a digit is the tell.
    func testAuthoredHyphenSurvives() {
        XCTAssertEqual(PDFSelectionText.unwrapped("Anti-\nBayesian"), "Anti- Bayesian")
        XCTAssertEqual(PDFSelectionText.unwrapped("COVID-\n19 data"), "COVID- 19 data")
    }

    func testBlankLineKeepsAParagraphBreak() {
        let raw = """
        First paragraph
        continues here.

        Second paragraph.
        """
        XCTAssertEqual(
            PDFSelectionText.unwrapped(raw),
            "First paragraph continues here.\n\nSecond paragraph.")
    }

    /// A list is written that way; rejoining it would turn three items into one sentence.
    func testListItemsKeepTheirOwnLines() {
        let raw = """
        Three rules:
        - never embed SSH
        - one protocol
        2. single writer
        """
        XCTAssertEqual(
            PDFSelectionText.unwrapped(raw),
            "Three rules:\n\n- never embed SSH\n- one protocol\n2. single writer")
    }

    /// A dash in front of a number is a sign, not a bullet.
    func testNegativeNumberIsNotABullet() {
        XCTAssertEqual(PDFSelectionText.unwrapped("gain of\n-3.4 dB"), "gain of -3.4 dB")
    }

    func testExtractionSpacingIsCollapsed() {
        XCTAssertEqual(PDFSelectionText.unwrapped("one    two\n   three  "), "one two three")
    }

    func testEmptySelectionStaysEmpty() {
        XCTAssertEqual(PDFSelectionText.unwrapped("   \n\n "), "")
    }
}
