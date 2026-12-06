import AppKit
import PDFKit
import XCTest
@testable import termio

/// Getting around a document without losing your place: seeing what a link points at, and
/// remembering where you stopped.
@MainActor
final class PDFReaderNavigationTests: XCTestCase {
    private var directory: URL!
    private var defaults: UserDefaults!
    private var suiteName: String!
    private var document: URL!

    private static let pageCount = 6
    /// Where the link on page two sits, and where it goes: page five, a third of the way down.
    private static let linkBounds = CGRect(x: 72, y: 394, width: 300, height: 20)
    private static let linkTarget = (page: 4, y: CGFloat(400))

    override func setUp() async throws {
        try await super.setUp()
        suiteName = "pdf-navigation-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent(suiteName, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        document = directory.appendingPathComponent("linked.pdf")
        try writeLinkedDocument(to: document)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
        defaults.removePersistentDomain(forName: suiteName)
        try await super.tearDown()
    }

    // MARK: - Reading position

    func testReadingPositionIsKeptPerDocument() {
        let other = directory.appendingPathComponent("other.pdf")
        XCTAssertNil(PDFReadingPosition.place(for: document, defaults: defaults))
        PDFReadingPosition.remember(.init(page: 41, x: 12, y: 512.5), for: document, defaults: defaults)
        PDFReadingPosition.remember(.init(page: 3, x: 0, y: 90), for: other, defaults: defaults)
        XCTAssertEqual(PDFReadingPosition.place(for: document, defaults: defaults), .init(page: 41, x: 12, y: 512.5))
        XCTAssertEqual(PDFReadingPosition.place(for: other, defaults: defaults), .init(page: 3, x: 0, y: 90))
    }

    /// The list is bounded, and what goes is the document read longest ago — not the one
    /// that happens to sort first.
    func testReadingPositionsForgetTheOldestFirst() {
        let start = Date(timeIntervalSinceReferenceDate: 1_000)
        func url(_ index: Int) -> URL { directory.appendingPathComponent("book-\(index).pdf") }
        for index in 0..<205 {
            PDFReadingPosition.remember(.init(page: index, x: 0, y: 0), for: url(index), defaults: defaults,
                                        now: start.addingTimeInterval(TimeInterval(index)))
        }
        XCTAssertNil(PDFReadingPosition.place(for: url(0), defaults: defaults))
        XCTAssertNil(PDFReadingPosition.place(for: url(4), defaults: defaults))
        XCTAssertEqual(PDFReadingPosition.place(for: url(5), defaults: defaults)?.page, 5)
        XCTAssertEqual(PDFReadingPosition.place(for: url(204), defaults: defaults)?.page, 204)
    }

    // MARK: - Link preview

    func testPreviewIsOfferedForLinksInsideTheDocumentOnly() throws {
        let pdf = try XCTUnwrap(PDFDocument(url: document))
        let page = try XCTUnwrap(pdf.page(at: 1))
        let inside = try XCTUnwrap(PDFLinkPreview.link(at: CGPoint(x: 100, y: 400), on: page))
        let destination = try XCTUnwrap(PDFLinkPreview.destination(of: inside))
        XCTAssertEqual(destination.page.map(pdf.index(for:)), Self.linkTarget.page)
        XCTAssertNil(PDFLinkPreview.link(at: CGPoint(x: 100, y: 600), on: page), "plain text is not a link")
        XCTAssertNil(PDFLinkPreview.link(at: CGPoint(x: 100, y: 300), on: page),
                     "a web link has no page to show")
    }

    /// A highlight drawn over a citation must not hide the citation from the pointer.
    func testPreviewFindsALinkUnderAHighlight() throws {
        let pdf = try XCTUnwrap(PDFDocument(url: document))
        let page = try XCTUnwrap(pdf.page(at: 1))
        page.addAnnotation(PDFAnnotation(bounds: Self.linkBounds.insetBy(dx: -4, dy: -4),
                                         forType: .highlight, withProperties: nil))
        XCTAssertNotNil(PDFLinkPreview.link(at: CGPoint(x: 100, y: 400), on: page))
    }

    func testPreviewImageHasTheSizeAskedFor() throws {
        let pdf = try XCTUnwrap(PDFDocument(url: document))
        let link = try XCTUnwrap(PDFLinkPreview.link(at: CGPoint(x: 100, y: 400), on: try XCTUnwrap(pdf.page(at: 1))))
        let destination = try XCTUnwrap(PDFLinkPreview.destination(of: link))
        let size = PDFLinkPreview.size(fitting: 2_000)
        XCTAssertEqual(size.width, PDFLinkPreview.maximumWidth)
        let image = try XCTUnwrap(PDFLinkPreview.image(of: destination, size: size))
        XCTAssertEqual(image.size.width, size.width, accuracy: 0.5)
        XCTAssertEqual(image.size.height, size.height, accuracy: 1)
        XCTAssertEqual(PDFLinkPreview.size(fitting: 100).width, 240, "a narrow pane still gets a readable preview")
    }

    /// A page with trimmed margins has a crop box that starts away from the page's origin.
    /// The preview must show the anchor where it says it does, not shifted by that offset.
    func testPreviewOfACroppedPageShowsTheAnchor() throws {
        let pdf = try XCTUnwrap(PDFDocument(url: document))
        let page = try XCTUnwrap(pdf.page(at: 4))
        page.setBounds(CGRect(x: 60, y: 120, width: 480, height: 600), for: .cropBox)
        // A black block on the page, and a link destination at its top edge.
        let block = CGRect(x: 300, y: 380, width: 40, height: 20)
        let ink = PDFAnnotation(bounds: block, forType: .square, withProperties: nil)
        ink.color = .black
        ink.interiorColor = .black
        page.addAnnotation(ink)
        let destination = PDFDestination(page: page, at: CGPoint(x: 0, y: block.maxY))

        let size = PDFLinkPreview.size(fitting: 480)
        let image = try XCTUnwrap(PDFLinkPreview.image(of: destination, size: size))
        let bitmap = try XCTUnwrap(image.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:)))
        // The region is as wide as the crop box, so page x maps straight across; the anchor
        // sits two fifths of the way down the preview.
        let scaleX = CGFloat(bitmap.pixelsWide) / 480
        let scaleY = CGFloat(bitmap.pixelsHigh) / image.size.height
        let x = Int((block.midX - 60) * (size.width / 480) * scaleX)
        let y = Int((image.size.height * 0.4 + 10 * (size.width / 480)) * scaleY)
        let pixel = try XCTUnwrap(bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB))
        XCTAssertLessThan(pixel.brightnessComponent, 0.3, "the block is not where the anchor says it is")
    }

    /// Six pages of numbered rows with one "needle" each. Page two links to page five, and
    /// carries a web link as well.
    private func writeLinkedDocument(to url: URL) throws {
        var box = CGRect(x: 0, y: 0, width: 612, height: 792)
        let consumer = try XCTUnwrap(CGDataConsumer(url: url as CFURL))
        let context = try XCTUnwrap(CGContext(consumer: consumer, mediaBox: &box, nil))
        for page in 1...Self.pageCount {
            context.beginPDFPage(nil)
            let graphics = NSGraphicsContext(cgContext: context, flipped: false)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = graphics
            for row in 0..<20 {
                let text = row == 10 ? "Page \(page) row \(row): see section five, the needle"
                                     : "Page \(page) row \(row): the session lives on the box"
                text.draw(at: CGPoint(x: 72, y: 736 - CGFloat(row) * 34),
                          withAttributes: [.font: NSFont.systemFont(ofSize: 14)])
            }
            NSGraphicsContext.restoreGraphicsState()
            context.endPDFPage()
        }
        context.closePDF()

        let pdf = try XCTUnwrap(PDFDocument(url: url))
        let page = try XCTUnwrap(pdf.page(at: 1))
        let inside = PDFAnnotation(bounds: Self.linkBounds, forType: .link, withProperties: nil)
        inside.action = PDFActionGoTo(destination: PDFDestination(
            page: try XCTUnwrap(pdf.page(at: Self.linkTarget.page)), at: CGPoint(x: 0, y: Self.linkTarget.y)))
        page.addAnnotation(inside)
        let web = PDFAnnotation(bounds: CGRect(x: 72, y: 292, width: 300, height: 20),
                                forType: .link, withProperties: nil)
        web.action = PDFActionURL(url: try XCTUnwrap(URL(string: "https://example.com")))
        page.addAnnotation(web)
        XCTAssertTrue(pdf.write(to: url))
    }
}
