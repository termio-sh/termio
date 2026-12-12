import AppKit
import PDFKit
import SwiftUI

/// One entry of a document's table of contents, flattened out of PDFKit's `PDFOutline`
/// tree so SwiftUI can render it. The destination is kept as the page index plus the
/// point on that page, rather than the `PDFDestination` object, so a node is a value.
struct PDFOutlineNode: Identifiable {
    let id = UUID()
    let label: String
    /// Zero-based page the entry points at; `nil` for a grouping row with no destination.
    let page: Int?
    /// Where on the page, in page space. `nil` means the top of the page.
    let point: CGPoint?
    let children: [PDFOutlineNode]

    /// This node and every descendant, in reading order — what "which section am I in?"
    /// scans and what the sidebar's auto-reveal walks.
    var flattened: [PDFOutlineNode] { [self] + children.flatMap(\.flattened) }

    /// Every entry's parent, keyed by child id — what "reveal where I am" walks upward.
    static func parents(in nodes: [PDFOutlineNode]) -> [UUID: UUID] {
        var map: [UUID: UUID] = [:]
        func walk(_ nodes: [PDFOutlineNode]) {
            for node in nodes {
                for child in node.children { map[child.id] = node.id }
                walk(node.children)
            }
        }
        walk(nodes)
        return map
    }

    static func tree(from root: PDFOutline?, in document: PDFDocument) -> [PDFOutlineNode] {
        guard let root else { return [] }
        return (0..<root.numberOfChildren).compactMap { index in
            guard let child = root.child(at: index) else { return nil }
            return node(from: child, in: document)
        }
    }

    private static func node(from outline: PDFOutline, in document: PDFDocument) -> PDFOutlineNode {
        // An entry's target is either a destination or a "go to" action carrying one.
        let destination = outline.destination ?? (outline.action as? PDFActionGoTo)?.destination
        let page = destination?.page.flatMap { page -> Int? in
            let index = document.index(for: page)
            return index == NSNotFound ? nil : index
        }
        let children = (0..<outline.numberOfChildren).compactMap { index in
            outline.child(at: index).map { node(from: $0, in: document) }
        }
        return PDFOutlineNode(
            label: outline.label ?? "",
            page: page,
            point: destination?.point,
            children: children
        )
    }
}

/// The state behind the PDF reader: the document, its table of contents and the page you
/// are on. It owns the single `PDFView` instance so the sidebar (contents, thumbnails) can
/// drive the same view the reader is scrolling — one document, one renderer.
@MainActor
final class PDFReaderModel: ObservableObject {
    enum Sidebar: Hashable, CaseIterable { case contents, thumbnails }

    let url: URL
    let pdfView = ContextMenuPDFView()

    @Published private(set) var outline: [PDFOutlineNode] = []
    @Published private(set) var pageCount = 0
    @Published private(set) var currentPage = 0
    @Published private(set) var opened = false
    @Published var sidebar: Sidebar = .contents
    /// Whether the rail is open. Closed to begin with — a book opens on the book, and the
    /// two segments in the header are how you ask for the rail — but the choice is
    /// remembered, so a reader who wants the contents beside them keeps them.
    @Published var showsSidebar = UserDefaults.standard.bool(forKey: PDFReaderModel.sidebarVisibleKey) {
        didSet { UserDefaults.standard.set(showsSidebar, forKey: PDFReaderModel.sidebarVisibleKey) }
    }

    private static let sidebarVisibleKey = "pdfReaderSidebarVisible"

    /// Whether there is somewhere to go back or forward to. Following a link, picking a
    /// section and landing on a search result each leave the place you came from behind you.
    @Published private(set) var canGoBack = false
    @Published private(set) var canGoForward = false

    /// The search in progress: how many places the words turn up, and which one you are on.
    @Published private(set) var findMatchCount = 0
    /// The result being shown, zero-based; `nil` until a search has shown one.
    @Published private(set) var findIndex: Int?
    /// True until the document has been read to its end. A long book takes seconds the
    /// first time, and "no results" while it is still looking would be a lie.
    @Published private(set) var isFinding = false
    private var findMatches: [PDFSelection] = []
    private(set) var findQuery = ""
    private var findCaseSensitive = false
    /// The page the search started from: the first result shown is the next one from
    /// there, not the first in the book.
    private var findOrigin = 0
    private static let findMatchColor = NSColor.findHighlightColor.withAlphaComponent(0.45)
    private static let findCurrentMatchColor = NSColor.systemOrange.withAlphaComponent(0.75)
    private var findMarkedOrigin = false
    private var findStoppedEarly = false
    private var findBackward = false
    /// History changes the search itself caused and PDFKit has yet to report.
    private var ownHistoryChanges = 0

    /// Set once the saved reading position has been applied. Until then the view sits on
    /// page one, and remembering *that* would overwrite the place it is about to return to.
    private var restoredPosition = false

    /// Which entries are open. Collapsed by default — a book's outline is a map, and a
    /// map that shows every street name at once is unreadable.
    @Published private(set) var expandedEntries: Set<UUID> = []

    private var thumbnails: [Int: NSImage] = [:]
    private var flattenedOutline: [PDFOutlineNode] = []
    /// Each entry's parent, so the rail can open the chain down to the section you are in.
    private var outlineParents: [UUID: UUID] = [:]
    /// Held in a box because `deinit` is nonisolated and may not touch main-actor state;
    /// the box drops the token when the model goes away.
    private let observers = ObserverBox()

    private final class ObserverBox: @unchecked Sendable {
        var tokens: [NSObjectProtocol] = []
        deinit { tokens.forEach(NotificationCenter.default.removeObserver) }
    }

    init(url: URL, addToChat: ((String?) -> Void)?, canAddToChat: (() -> Bool)?) {
        self.url = url
        configureView()
        wireMenu(addToChat: addToChat, canAddToChat: canAddToChat)
        open()
    }

    // MARK: - Document

    private func configureView() {
        // Continuous vertical scroll, scaled to fit the pane: the reading posture, not the
        // slide-deck one. The background stays clear so the overlay's terminal-colored fill
        // shows through around the paper.
        pdfView.displayMode = .singlePageContinuous
        pdfView.displayDirection = .vertical
        pdfView.displayBox = .cropBox
        pdfView.autoScales = true
        pdfView.pageShadowsEnabled = true
        pdfView.backgroundColor = .clear
    }

    private func open() {
        guard let document = PDFDocument(url: url) else { return }
        pdfView.document = document
        pageCount = document.pageCount
        outline = PDFOutlineNode.tree(from: document.outlineRoot, in: document)
        flattenedOutline = outline.flatMap(\.flattened)
        outlineParents = PDFOutlineNode.parents(in: outline)
        // A document with no table of contents opens on pages instead of an empty list.
        if outline.isEmpty { sidebar = .thumbnails }
        observers.tokens.append(NotificationCenter.default.addObserver(
            forName: .PDFViewPageChanged, object: pdfView, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.readCurrentPage() }
        })
        // Quitting removes no view from its window, so the place within the page would
        // otherwise be the one saved at the last page turn.
        observers.tokens.append(NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.rememberPosition() }
        })
        observers.tokens.append(NotificationCenter.default.addObserver(
            forName: .PDFViewChangedHistory, object: pdfView, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.readHistory() }
        })
        observers.tokens.append(NotificationCenter.default.addObserver(
            forName: .PDFDocumentDidFindMatch, object: document, queue: .main
        ) { [weak self] note in
            // The notification is delivered on the main queue; the selection is read inside
            // the isolated block so it never crosses an isolation boundary.
            nonisolated(unsafe) let note = note
            MainActor.assumeIsolated {
                guard let self,
                      let selection = note.userInfo?["PDFDocumentFoundSelection"] as? PDFSelection
                else { return }
                self.foundMatch(selection)
            }
        })
        observers.tokens.append(NotificationCenter.default.addObserver(
            forName: .PDFDocumentDidEndFind, object: document, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.finishedFinding() }
        })
        opened = true
    }

    private func readCurrentPage() {
        guard let page = pdfView.currentPage, let document = pdfView.document else { return }
        let index = document.index(for: page)
        guard index != NSNotFound, index != currentPage else { return }
        currentPage = index
        if let section = currentSectionID { revealEntry(section) }
        rememberPosition()
    }

    // MARK: - History

    func goBack() {
        guard pdfView.canGoBack else { return }
        pdfView.goBack(nil)
    }

    func goForward() {
        guard pdfView.canGoForward else { return }
        pdfView.goForward(nil)
    }

    private func readHistory() {
        // The history moved for a reason other than a search filing its own place, so that
        // place is spent or buried: the next result stepped to files a new one.
        // PDFKit reports a change after the fact, so the search's own filing is counted
        // off, not recognised by timing.
        if ownHistoryChanges > 0 {
            ownHistoryChanges -= 1
        } else {
            findMarkedOrigin = false
        }
        canGoBack = pdfView.canGoBack
        canGoForward = pdfView.canGoForward
    }

    // MARK: - Reading position

    /// Saves where the view is. Called as pages turn and when the reader goes away, so a
    /// crash costs at most the scroll within a page.
    func rememberPosition() {
        guard restoredPosition, let document = pdfView.document,
              let destination = pdfView.currentDestination, let page = destination.page else { return }
        let index = document.index(for: page)
        guard index != NSNotFound else { return }
        PDFReadingPosition.remember(
            .init(page: index, x: destination.point.x, y: destination.point.y), for: url)
    }

    /// Returns to where this document was last read. Runs once, after the view has a size —
    /// before that there is no scroll position to set.
    private func restorePosition() {
        guard !restoredPosition else { return }
        restoredPosition = true
        // The file at this path may have been replaced by a shorter one since, and asking
        // PDFKit for a page past the end raises instead of returning nil.
        guard let place = PDFReadingPosition.place(for: url), let document = pdfView.document,
              place.page < document.pageCount, let page = document.page(at: place.page) else { return }
        scrollQuietly(to: CGRect(x: place.x, y: place.y, width: 0, height: 0), on: page, centered: false)
    }

    /// Moves the view without `go(to:)`, which files every move in the history: reopening
    /// a book must not light the Back button, and stepping through forty search results
    /// must not bury the place you started from under forty entries.
    private func scrollQuietly(to rect: CGRect, on page: PDFPage, centered: Bool) {
        guard let documentView = pdfView.documentView else { return }
        let target = documentView.convert(pdfView.convert(rect, from: page), from: pdfView)
        let visible = documentView.visibleRect
        var y: CGFloat
        if centered {
            y = target.midY - visible.height / 2
        } else {
            y = documentView.isFlipped ? target.minY : target.maxY - visible.height
        }
        let bounds = documentView.bounds
        y = max(bounds.minY, min(y, bounds.maxY - visible.height))
        // Sideways only when it has to: zoomed into one column, a result in the other is
        // off screen, but a result already in view must not make the page lurch.
        var x = visible.minX
        if centered, target.minX < visible.minX || target.maxX > visible.maxX {
            x = max(bounds.minX, min(target.midX - visible.width / 2, bounds.maxX - visible.width))
        }
        documentView.scroll(CGPoint(x: x, y: y))
        // PDFKit works out which page it is on from the scroll view's live-scroll
        // notification, not from the scroll itself; without this the page field and the
        // contents rail stay on the page the view just left.
        if let scrollView = documentView.enclosingScrollView {
            NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: scrollView)
        }
    }

    // MARK: - Find

    /// Starts looking for `query` through the whole document. Results arrive as PDFKit
    /// reads pages, so the first one is on screen long before a long book is finished.
    ///
    /// `backward` is for a search started by Previous: it lands on the nearest result
    /// before the page you are on, which is only known once the reading is done.
    func find(_ query: String, caseSensitive: Bool, backward: Bool = false) {
        guard let document = pdfView.document else { return }
        stopFinding()
        resetFind()
        findQuery = query
        findCaseSensitive = caseSensitive
        findBackward = backward
        guard !query.isEmpty else { return }
        findOrigin = currentPage
        isFinding = true
        document.beginFindString(query, withOptions: caseSensitive ? [] : [.caseInsensitive])
    }

    /// Stops a search that is still reading, keeping what it has found. Called the moment
    /// the query changes: left running through the typing pause, the old search could
    /// finish, wrap to its first result, and move the page the new search starts from.
    func stopFinding() {
        guard isFinding else { return }
        // Cancelling reports the search as ended before it returns. It is marked over
        // first, so that report is ignored.
        isFinding = false
        findStoppedEarly = true
        pdfView.document?.cancelFindString()
        findMatchCount = findMatches.count
        pdfView.highlightedSelections = findMatches.isEmpty ? nil : findMatches
    }

    /// Whether the search on screen is already the whole search for these words. A search
    /// stopped partway is not: typing a letter and deleting it must start it again, or the
    /// bar would go on counting the part that was read.
    func isShowingFind(_ query: String, caseSensitive: Bool) -> Bool {
        query == findQuery && caseSensitive == findCaseSensitive && !findStoppedEarly
    }

    func stepFind(by offset: Int) {
        let count = findMatches.count
        guard count > 0 else { return }
        // With no result shown yet, the first step shows the first (or last) one.
        guard let current = findIndex else { return focusMatch(offset >= 0 ? 0 : count - 1) }
        focusMatch(((current + offset) % count + count) % count)
    }

    func endFind() {
        stopFinding()
        resetFind()
        findQuery = ""
    }

    private func resetFind() {
        // The result the search stopped on is a selection too; left behind, Copy and Add to
        // Chat would act on a passage the bar no longer shows. A selection the reader made
        // since is theirs and stays.
        if let index = findIndex, findMatches.indices.contains(index),
           let selected = pdfView.currentSelection, Self.samePlace(selected, findMatches[index]) {
            pdfView.clearSelection()
        }
        findMatches = []
        findMatchCount = 0
        findIndex = nil
        isFinding = false
        findMarkedOrigin = false
        findStoppedEarly = false
        ownHistoryChanges = 0
        pdfView.highlightedSelections = nil
    }

    private static func samePlace(_ lhs: PDFSelection, _ rhs: PDFSelection) -> Bool {
        // The words as well as the box: a selection stretched a few words past a result
        // that wraps can have the result's exact bounding box.
        guard lhs.pages == rhs.pages, lhs.string == rhs.string, let page = lhs.pages.first else { return false }
        return lhs.bounds(for: page) == rhs.bounds(for: page)
    }

    private func foundMatch(_ selection: PDFSelection) {
        guard isFinding else { return }
        selection.color = Self.findMatchColor
        findMatches.append(selection)
        // The count is published in steps: a common word turns up thousands of times, and
        // a redraw of the bar for each one is the search's whole cost.
        if findMatches.count <= 20 || findMatches.count % 50 == 0 { findMatchCount = findMatches.count }
        guard findIndex == nil, !findBackward, let page = selection.pages.first,
              let document = pdfView.document, document.index(for: page) >= findOrigin else { return }
        focusMatch(findMatches.count - 1)
    }

    private func finishedFinding() {
        guard isFinding, pdfView.document?.isFinding == false else { return }
        isFinding = false
        findMatchCount = findMatches.count
        if findIndex == nil, !findMatches.isEmpty {
            if findBackward, let document = pdfView.document {
                // The last result before the starting page, or the last in the book.
                let before = findMatches.lastIndex { match in
                    match.pages.first.map { document.index(for: $0) < findOrigin } ?? false
                }
                focusMatch(before ?? findMatches.count - 1)
            } else {
                // Nothing from the starting page onward: wrap to the first one in the book.
                focusMatch(0)
            }
        }
        pdfView.highlightedSelections = findMatches.isEmpty ? nil : findMatches
    }

    private func focusMatch(_ index: Int) {
        guard findMatches.indices.contains(index) else { return }
        let selection = findMatches[index]
        // The result you are on is inked apart from the rest; among a page of yellow
        // nothing else says which of them "9 of 130" is.
        if let previous = findIndex, findMatches.indices.contains(previous) {
            findMatches[previous].color = Self.findMatchColor
        }
        selection.color = Self.findCurrentMatchColor
        // The count is published in steps while a search runs; it must never trail the
        // result being shown, or the bar reads "21 of 20".
        if findMatchCount <= index { findMatchCount = findMatches.count }
        findIndex = index
        if !isFinding { pdfView.highlightedSelections = findMatches }
        pdfView.setCurrentSelection(selection, animate: true)
        // A "go" to where the view already is files that place in the history without
        // moving. Once per run of results: Back then returns to where the stepping began,
        // however many results came after. Any other move through the history — Back, a
        // link followed, a section picked — ends the run (see `readHistory`).
        if !findMarkedOrigin, let here = pdfView.currentDestination {
            ownHistoryChanges += 1
            pdfView.go(to: here)
            findMarkedOrigin = true
        }
        if let page = selection.pages.first {
            scrollQuietly(to: selection.bounds(for: page), on: page, centered: true)
        }
    }

    // MARK: - Navigation

    func go(toPage index: Int) {
        guard let page = pdfView.document?.page(at: index) else { return }
        pdfView.go(to: PDFDestination(page: page, at: CGPoint(x: 0, y: page.bounds(for: .cropBox).maxY)))
        currentPage = index
    }

    func go(to node: PDFOutlineNode) {
        guard let index = node.page, let page = pdfView.document?.page(at: index) else { return }
        let top = node.point ?? CGPoint(x: 0, y: page.bounds(for: .cropBox).maxY)
        pdfView.go(to: PDFDestination(page: page, at: top))
        currentPage = index
    }

    func node(withID id: UUID) -> PDFOutlineNode? {
        flattenedOutline.first { $0.id == id }
    }

    // MARK: - Contents rail

    /// The rows the contents rail draws: the tree flattened to what is currently open,
    /// each with its depth so the row can indent itself.
    struct OutlineRow: Identifiable {
        let node: PDFOutlineNode
        let depth: Int
        var id: UUID { node.id }
    }

    var outlineRows: [OutlineRow] {
        var rows: [OutlineRow] = []
        func walk(_ nodes: [PDFOutlineNode], depth: Int) {
            for node in nodes {
                rows.append(OutlineRow(node: node, depth: depth))
                guard expandedEntries.contains(node.id) else { continue }
                walk(node.children, depth: depth + 1)
            }
        }
        walk(outline, depth: 0)
        return rows
    }

    func toggleEntry(_ id: UUID) {
        if expandedEntries.contains(id) {
            // Closing a chapter closes what it holds, so reopening it starts clean.
            expandedEntries.subtract(descendants(of: id))
            expandedEntries.remove(id)
        } else {
            expandedEntries.insert(id)
        }
    }

    /// Opens the chain down to an entry, so navigating to a section reveals it in the rail
    /// rather than leaving it hidden inside a closed chapter.
    func revealEntry(_ id: UUID) {
        var walker = outlineParents[id]
        while let current = walker {
            expandedEntries.insert(current)
            walker = outlineParents[current]
        }
    }

    private func descendants(of id: UUID) -> Set<UUID> {
        guard let node = node(withID: id) else { return [] }
        return Set(node.flattened.map(\.id)).subtracting([id])
    }

    /// The deepest entry whose page you have already reached — what the contents list
    /// keeps selected as you scroll, so the sidebar always answers "where am I".
    var currentSectionID: UUID? {
        flattenedOutline.last { ($0.page ?? .max) <= currentPage }?.id
    }

    // MARK: - Thumbnails

    /// Rendered on demand and kept, so scrolling the strip back up is free. Drawn on the
    /// main actor with the same document the view is using: PDFKit page rendering is not
    /// safe to run beside the renderer from another thread.
    func thumbnail(forPage index: Int, height: CGFloat) -> NSImage? {
        if let cached = thumbnails[index] { return cached }
        guard let page = pdfView.document?.page(at: index) else { return nil }
        let bounds = page.bounds(for: .cropBox)
        let scale = height / max(bounds.height, 1)
        let image = page.thumbnail(of: CGSize(width: bounds.width * scale, height: height), for: .cropBox)
        thumbnails[index] = image
        return image
    }

    // MARK: - Context menu

    private func wireMenu(addToChat: ((String?) -> Void)?, canAddToChat: (() -> Bool)?) {
        pdfView.fileURL = url
        pdfView.onGoBack = { [weak self] in self?.goBack() }
        pdfView.onGoForward = { [weak self] in self?.goForward() }
        pdfView.onFirstLayout = { [weak self] in self?.restorePosition() }
        pdfView.onLeaveWindow = { [weak self] in self?.rememberPosition() }
        pdfView.addToChat = addToChat
        pdfView.canAddToChat = canAddToChat
        pdfView.selectionText = { [weak self] in
            guard let text = self?.pdfView.currentSelection?.string, !text.isEmpty else { return nil }
            return PDFSelectionText.unwrapped(text)
        }
    }
}

/// A `PDFView` whose right-click menu is termio's, not PDFKit's — the same move the
/// Markdown reader makes for WebKit's. PDFKit's own menu is a viewer's (auto-size, page
/// display modes); a document open beside an agent wants the reader's verbs instead:
/// copy, and hand the passage to the agent.
final class ContextMenuPDFView: PDFView {
    /// The document on disk, for Reveal in Finder.
    var fileURL: URL?
    /// The selection as prose, or `nil` when nothing is selected.
    var selectionText: (() -> String?)?
    /// "Add to Chat": a passage goes over as the snippet, `nil` means the owner should
    /// insert the document's path instead. The gate is read when the menu opens, so a
    /// plain-shell session simply shows no item.
    var addToChat: ((String?) -> Void)?
    var canAddToChat: (() -> Bool)?

    var onGoBack: (() -> Void)?
    var onGoForward: (() -> Void)?
    /// Called once, the first time the view is laid out with a size inside a window.
    var onFirstLayout: (() -> Void)?
    var onLeaveWindow: (() -> Void)?
    private var hasLaidOut = false

    // MARK: Link preview

    private var hoveredLink: PDFAnnotation?
    private var pendingPreview: DispatchWorkItem?
    private var previewPopover: NSPopover?
    private var scrollObserver: NSObjectProtocol?
    /// Long enough that sweeping the pointer across a page of citations opens nothing.
    private static let previewDelay: TimeInterval = 0.3

    override func layout() {
        super.layout()
        guard !hasLaidOut, window != nil, bounds.width > 1, bounds.height > 1 else { return }
        hasLaidOut = true
        // One turn later, so PDFKit has placed its pages at this size first.
        DispatchQueue.main.async { [weak self] in self?.onFirstLayout?() }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else {
            dismissPreview()
            if let scrollObserver { NotificationCenter.default.removeObserver(scrollObserver) }
            scrollObserver = nil
            onLeaveWindow?()
            return
        }
        // Clicks and wheel events go to PDFKit's inner views, not to this one, so a scroll
        // is the one signal that covers both "followed the link" and "moved on".
        guard scrollObserver == nil, let clip = documentView?.enclosingScrollView?.contentView else { return }
        clip.postsBoundsChangedNotifications = true
        scrollObserver = NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification, object: clip, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.dismissPreview() }
        }
    }

    // No tracking area of its own: PDFKit already tracks the pointer over this view to
    // choose its cursor, and delivers the moves here. A second area doubles every move,
    // entry and exit it sees, and the cursor flickers between the arrow and the hand.
    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        let point = convert(event.locationInWindow, from: nil)
        guard let page = page(for: point, nearest: false) else { return hover(nil) }
        hover(PDFLinkPreview.link(at: convert(point, to: page), on: page))
    }

    // PDFKit picks the cursor only in `mouseMoved`; its own `cursorUpdate` leaves the
    // arrow. AppKit sends a cursor update with the pointer still, after a scroll, a menu or
    // the link preview, so the page showed the arrow over text until the next move.
    override func cursorUpdate(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard page(for: point, nearest: false) != nil else { return super.cursorUpdate(with: event) }
        setCursorFor(areaOfInterest(for: point))
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        // The popover opening beside the pointer can report an exit the pointer never made.
        if let window, bounds.contains(convert(window.mouseLocationOutsideOfEventStream, from: nil)) { return }
        hover(nil)
    }

    private func hover(_ link: PDFAnnotation?) {
        guard link !== hoveredLink else { return }
        dismissPreview()
        hoveredLink = link
        guard let link else { return }
        let work = DispatchWorkItem { [weak self] in self?.showPreview(for: link) }
        pendingPreview = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.previewDelay, execute: work)
    }

    private func showPreview(for link: PDFAnnotation) {
        guard link === hoveredLink, window != nil, let page = link.page,
              let destination = PDFLinkPreview.destination(of: link),
              let image = PDFLinkPreview.image(
                of: destination, size: PDFLinkPreview.size(fitting: bounds.width - 48))
        else { return }
        let popover = PDFLinkPreview.popover(showing: image)
        previewPopover = popover
        // Below the link, where the eye is already heading; AppKit flips it when there is no room.
        popover.show(relativeTo: convert(link.bounds, from: page), of: self, preferredEdge: .minY)
    }

    private func dismissPreview() {
        pendingPreview?.cancel()
        pendingPreview = nil
        previewPopover?.close()
        previewPopover = nil
        hoveredLink = nil
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        dismissPreview()
        let selection = selectionText?()

        let menu = NSMenu()
        // No Services submenu: AppKit adds one to every text view's menu, and its system-wide
        // verbs crowd out the reader's own.
        menu.allowsContextMenuPlugIns = false
        if let selection {
            menu.addPlainItem(localized("Copy"), target: self, action: #selector(copyPassage(_:)),
                              representedObject: selection)
        }
        if canAddToChat?() == true {
            menu.addPlainItem(localized("Add to Chat"), target: self,
                              action: #selector(addToChatAction(_:)), representedObject: selection)
        }
        if menu.numberOfItems > 0 { menu.addItem(.separator()) }
        if fileURL != nil {
            menu.addPlainItem(localized("Reveal in Finder"), target: self, action: #selector(revealInFinder))
        }
        menu.addPlainItem(localized("Close"), target: self, action: #selector(closeOverlay))
        return menu
    }

    @objc private func copyPassage(_ sender: NSMenuItem) {
        guard let text = sender.representedObject as? String else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        // ⌘[ and ⌘]: back and forward, the browser's keys for the same idea. Only while the
        // document has the keyboard — key equivalents are offered to every view in the
        // window, and these two must not be taken from a terminal beside the reader.
        if modifiers == [.command], holdsKeyboard, let key = event.charactersIgnoringModifiers {
            if key == "[", canGoBack {
                onGoBack?()
                return true
            }
            if key == "]", canGoForward {
                onGoForward?()
                return true
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    private var holdsKeyboard: Bool {
        guard let responder = window?.firstResponder as? NSView else { return false }
        return responder === self || responder.isDescendant(of: self)
    }

    /// A passage goes over as the snippet; nothing selected sends `nil`, and the owner
    /// types the document's path instead.
    @objc private func addToChatAction(_ sender: NSMenuItem) {
        addToChat?(sender.representedObject as? String)
    }

    @objc private func revealInFinder() {
        guard let fileURL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([fileURL])
    }

    @objc private func closeOverlay() {
        NotificationCenter.default.post(name: .termioCloseContentOverlay, object: nil)
    }
}
