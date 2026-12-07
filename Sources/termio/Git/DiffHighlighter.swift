import AppKit
import Foundation

// MARK: - Diff syntax coloring

// NSFont is documented immutable ("Font objects are immutable, so they can be
// shared by threads"); the SDK just hasn't marked it Sendable. Blessing it lets
// the resolved font cross into this actor and live in `static let` caches.
extension NSFont: @retroactive @unchecked Sendable {}

/// The colored lines handed off the actor, keyed by row id. @unchecked: the
/// values are immutable `attributedSubstring` copies built for this one call;
/// the actor keeps no reference to them once they are returned.
struct StyledLines: @unchecked Sendable {
    let byRow: [Int: NSAttributedString]
}

/// One line handed to the highlighter, and the id its colors come back under.
struct StyledLineRequest: Sendable {
    let id: Int
    let text: String
}

/// One reusable Highlightr behind an actor. Building its JavaScriptCore context and
/// parsing highlight.min.js costs on the order of 100 ms — far too much to pay per
/// file switch — and the context is not safe to share across concurrent tasks. The
/// actor amortizes the setup, serializes requests (rapid arrow-key walking queues
/// instead of racing), and re-themes only when the theme or font actually changes.
actor DiffHighlighter {
    static let shared = DiffHighlighter()

    private var highlightr: Highlightr?
    private var appliedTheme: String?
    private var appliedFont: NSFont?

    /// Colors a plain run of lines — a search excerpt — as one text, so a block
    /// comment or a raw string that opens on one line and closes on another is
    /// colored the way the file reads rather than line by line.
    func styledLines(_ lines: [StyledLineRequest], language: String,
                     theme: String, font: NSFont) -> StyledLines {
        guard let highlightr = prepared(theme: theme, font: font) else {
            return StyledLines(byRow: [:])
        }
        let joined = lines.map(\.text).joined(separator: "\n")
        guard let colored = highlightr.highlight(joined, as: language, fastRender: true),
              colored.string == joined else { return StyledLines(byRow: [:]) }
        var result: [Int: NSAttributedString] = [:]
        var location = 0
        for line in lines {
            let length = (line.text as NSString).length
            defer { location += length + 1 }
            guard length > 0 else { continue }
            result[line.id] = colored.attributedSubstring(
                from: NSRange(location: location, length: length))
        }
        return StyledLines(byRow: result)
    }

    private func prepared(theme: String, font: NSFont) -> Highlightr? {
        if highlightr == nil { highlightr = Highlightr() }
        guard let highlightr else { return nil }
        if appliedTheme != theme {
            guard highlightr.setTheme(to: theme) else { return nil }
            appliedTheme = theme
            appliedFont = nil
        }
        if appliedFont != font {
            highlightr.theme.setCodeFont(font)
            appliedFont = font
        }
        return highlightr
    }
}
