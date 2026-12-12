import AppKit
import PDFKit
import SwiftUI
import XCTest
@testable import termio

/// The PDF reader against a real document: the table of contents PDFKit hands back, the
/// context menu, and — when `TERMIO_DUMP_DIR` is set — a PNG of the assembled reader, since layout and spacing only show up on screen.
@MainActor
final class PDFReaderTests: XCTestCase {
    private var directory: URL!
    private var defaults: UserDefaults!
    private var suiteName: String!
    private var document: URL!

    private static let sections = ["Introduction", "The Session Protocol", "Results"]

    override func setUp() async throws {
        try await super.setUp()
        suiteName = "pdf-reader-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent(suiteName, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        document = directory.appendingPathComponent("sample.pdf")
        try writeSampleDocument(to: document)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
        defaults.removePersistentDomain(forName: suiteName)
        try await super.tearDown()
    }

    // MARK: - Contents

    func testOutlineCarriesEveryEntryAndItsPage() throws {
        let pdf = try XCTUnwrap(PDFDocument(url: document))
        let outline = PDFOutlineNode.tree(from: pdf.outlineRoot, in: pdf)
        XCTAssertEqual(outline.map(\.label), Self.sections)
        XCTAssertEqual(outline.compactMap(\.page), [0, 1, 2])
    }

    /// The contents list keeps the section you are *in* selected, not the last one you
    /// clicked — so a scroll two pages on moves the highlight with you.
    func testCurrentSectionFollowsThePage() throws {
        let model = PDFReaderModel(url: document, addToChat: nil, canAddToChat: nil)
        XCTAssertTrue(model.opened)
        model.go(toPage: 2)
        let node = try XCTUnwrap(model.currentSectionID.flatMap(model.node(withID:)))
        XCTAssertEqual(node.label, "Results")
    }

    // MARK: - Context menu

    /// The reader's own menu, not PDFKit's: copy the passage, hand it to the agent, and the
    /// file verbs, with no Services submenu. A plain-shell session shows no "Add to Chat".
    func testMenuOffersTheReaderVerbsForASelection() throws {
        var runsAgent = true
        let model = PDFReaderModel(url: document, addToChat: { _ in }, canAddToChat: { runsAgent })
        let page = try XCTUnwrap(model.pdfView.document?.page(at: 0))
        model.pdfView.currentSelection = try XCTUnwrap(model.pdfView.document?.selection(
            from: page, atCharacterIndex: 0, to: page, atCharacterIndex: 30))

        XCTAssertEqual(try menuTitles(of: model), ["Copy", "Add to Chat", "", "Reveal in Finder", "Close"])
        XCTAssertFalse(try menu(of: model).allowsContextMenuPlugIns, "the menu carries no Services")

        runsAgent = false
        XCTAssertFalse(try menuTitles(of: model).contains("Add to Chat"),
                       "a plain shell has nothing to add a passage to")
    }

    private func menuTitles(of model: PDFReaderModel) throws -> [String] {
        try menu(of: model).items.map(\.title)
    }

    private func menu(of model: PDFReaderModel) throws -> NSMenu {
        let event = try XCTUnwrap(NSEvent.mouseEvent(
            with: .rightMouseDown, location: CGPoint(x: 10, y: 10), modifierFlags: [],
            timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        return try XCTUnwrap(model.pdfView.menu(for: event))
    }

    // MARK: - The assembled reader

    /// Renders the reader into PNGs so its layout can actually be looked at:
    ///
    ///     TERMIO_DUMP_DIR=/tmp/pdf swift test --filter PDFReaderTests/testRendersForVisualReview
    ///
    /// The assembled reader, and each sidebar rail on its own. `cacheDisplay` captures the
    /// SwiftUI chrome but not `PDFView`'s tiled layers, so the document area comes out blank.
    /// Skipped without the variable, and on a headless machine where AppKit can't lay out.
    func testRendersForVisualReview() throws {
        guard let dump = ProcessInfo.processInfo.environment["TERMIO_DUMP_DIR"] else {
            throw XCTSkip("set TERMIO_DUMP_DIR to render the reader")
        }
        let application = NSApplication.shared
        application.setActivationPolicy(.accessory)
        guard CGSessionCopyCurrentDictionary() != nil else {
            throw XCTSkip("needs a GUI session to lay out")
        }
        let directoryURL = URL(fileURLWithPath: dump, isDirectory: true)
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)

        let generatedDocument: URL = document
        let sample: URL = ProcessInfo.processInfo.environment["TERMIO_SAMPLE_PDF"].map {
            URL(fileURLWithPath: $0)
        } ?? generatedDocument
        let settings = makeSettings()
        let store = TermioStore(workspaces: [Workspace(name: "Default")], settings: settings)
        let reader = PDFReaderView(
            url: sample, settings: settings,
            addToChat: { _ in }, canAddToChat: { true }, onClose: {}
        )
        .environmentObject(store)
        .environmentObject(settings)

        let size = CGSize(width: 1100, height: 760)
        let hosting = NSHostingView(rootView: reader)
        hosting.frame = CGRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: hosting.frame, styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.contentView = hosting
        window.appearance = NSAppearance(named: .darkAqua)
        window.makeKeyAndOrderFront(nil)
        application.activate(ignoringOtherApps: true)
        settle()

        try capture(hosting, to: directoryURL.appendingPathComponent("reader-contents.png"))
        window.orderOut(nil)

        // The other rails on their own. Hosted directly rather than clicked into, because
        // synthetic mouse events don't reach SwiftUI's gestures from a test. A real book can
        // be pointed at with TERMIO_SAMPLE_PDF — a generated three-pager has no nesting to
        // show, and the contents rail is all about nesting.
        let generated: URL = generatedDocument
        let book: URL = sample
        for (tab, name) in [(PDFReaderModel.Sidebar.contents, "contents"),
                            (PDFReaderModel.Sidebar.thumbnails, "pages")] {
            let model = PDFReaderModel(url: tab == .contents ? book : generated,
                                       addToChat: nil, canAddToChat: { true })
            model.sidebar = tab
            // Open a couple of chapters so the capture shows the tree, not a flat list.
            for entry in model.outline.prefix(4) { model.toggleEntry(entry.id) }
            // The rail is transparent in the app — it sits on the reader's own fill — so the
            // capture has to paint one, or dark-mode text lands on nothing.
            let rail = NSHostingView(rootView: PDFReaderSidebar(model: model)
                .environmentObject(settings)
                .background(Color(nsColor: .windowBackgroundColor)))
            rail.frame = CGRect(x: 0, y: 0, width: 216, height: 760)
            let railWindow = NSWindow(contentRect: rail.frame, styleMask: [.titled],
                                      backing: .buffered, defer: false)
            railWindow.contentView = rail
            // The app is dark far more often than not; render the rail the way it is read.
            railWindow.appearance = NSAppearance(named: .darkAqua)
            railWindow.makeKeyAndOrderFront(nil)
            settle()
            try capture(rail, to: directoryURL.appendingPathComponent("sidebar-\(name).png"))
            railWindow.orderOut(nil)
        }
    }

    /// Lets AppKit lay out, draw, and let PDFKit finish its own work before a capture.
    private func settle(_ seconds: TimeInterval = 1.0) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    private func capture(_ view: NSView, to url: URL) throws {
        view.layoutSubtreeIfNeeded()
        let representation = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: representation)
        let png = try XCTUnwrap(representation.representation(using: .png, properties: [:]))
        try png.write(to: url)
    }

    // MARK: - Fixtures

    private func makeSettings() -> AppSettings {
        AppSettings(
            defaults: defaults,
            settingsStore: SettingsStore(
                defaults: defaults,
                fileURL: directory.appendingPathComponent("settings.json"),
                domainName: suiteName))
    }

    /// A three-page paper with a table of contents — the shape the reader is for.
    private func writeSampleDocument(to url: URL) throws {
        var box = CGRect(x: 0, y: 0, width: 612, height: 792)
        let consumer = try XCTUnwrap(CGDataConsumer(url: url as CFURL))
        let context = try XCTUnwrap(CGContext(consumer: consumer, mediaBox: &box, nil))
        let body = String(repeating:
            "The session lives on the box, not in the connection. Detach is not kill: an agent "
            + "keeps working while the laptop is shut, and reattaching restores the screen. ", count: 12)
        for section in Self.sections {
            context.beginPDFPage(nil)
            let graphics = NSGraphicsContext(cgContext: context, flipped: false)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = graphics
            section.draw(at: CGPoint(x: 72, y: 690),
                         withAttributes: [.font: NSFont.systemFont(ofSize: 26, weight: .semibold)])
            body.draw(in: CGRect(x: 72, y: 96, width: 468, height: 560),
                      withAttributes: [.font: NSFont.systemFont(ofSize: 12)])
            NSGraphicsContext.restoreGraphicsState()
            context.endPDFPage()
        }
        context.closePDF()

        let pdf = try XCTUnwrap(PDFDocument(url: url))
        let root = PDFOutline()
        for (index, section) in Self.sections.enumerated() {
            let entry = PDFOutline()
            entry.label = section
            let page = try XCTUnwrap(pdf.page(at: index))
            entry.destination = PDFDestination(page: page, at: CGPoint(x: 0, y: 792))
            root.insertChild(entry, at: index)
        }
        pdf.outlineRoot = root
        XCTAssertTrue(pdf.write(to: url))
    }
}
