import Foundation

/// Decodes the daemon's `S` snapshot frame and synthesises the ANSI byte
/// stream that repaints it into a libghostty surface.
///
/// This is what turns a reattach from M2's ring-replay tear into a clean
/// repaint: instead of replaying a torrent of historical escapes (which mangles
/// an idle TUI), the daemon's authoritative VT hands us the *current* grid and
/// we redraw exactly that frame, then live `D` bytes resume on top.
///
/// The host VT folds `inverse` into an fg/bg swap and `invisible` into a zero
/// codepoint before it packs the cell (see `termiod/vt/src/lib.rs`), and the
/// `attributes` field is reserved-zero in this format version, so
/// bold/underline/italic are intentionally not carried here (they ride the v2
/// VT payload, and this format can gain them additively).
///
/// Colour is *not* resolved by the host. Each cell names a slot — default,
/// palette index, or an exact RGB the program itself chose — and this
/// synthesiser re-emits the slot rather than a colour, so libghostty applies
/// this viewer's theme. That is the whole point: a payload rendered by a
/// light-theme surface and a dark-theme surface must not look the same.
public enum TermiodSnapshot {
    /// Mirrors `WireColor` in `termiod/src/protocol.rs`.
    public enum Color: Equatable {
        case `default`
        case palette(UInt8)
        case rgb(UInt8, UInt8, UInt8)

        /// SGR parameters selecting this colour, given the base code for the
        /// layer (30 foreground / 40 background).
        public func sgr(base: Int) -> String {
            switch self {
            // 39 / 49 hand the choice back to the terminal's own default.
            case .default: return "\(base + 9)"
            case .palette(let index): return "\(base + 8);5;\(index)"
            case .rgb(let r, let g, let b): return "\(base + 8);2;\(r);\(g);\(b)"
            }
        }
    }

    public struct Cell: Equatable {
        public var codepoint: UInt32
        public var foreground: Color
        public var background: Color
    }

    public struct Frame {
        public var rows: Int
        public var cols: Int
        public var cursorX: Int
        public var cursorY: Int
        public var alternateScreen: Bool
        public var title: String
        public var cells: [Cell]
        /// Set for payload v2 — the repaint, already in the terminal's own
        /// language. When present, `cells` is empty and `render` is a pass-through.
        public var vt: Data?
        /// Set for payload v4 — libghostty's native snapshot, which a
        /// `vt_stream` client decodes into a fresh terminal of its own. Never
        /// rendered: there is no surface to replay it into.
        public var native: Data?
    }

    /// Snapshot payload v3 (see `encode_snapshot_payload` in `protocol.rs`):
    /// version:u8, rows/cols/cursor_x/cursor_y:u16be, alt_screen:u8,
    /// title_len:u16be, UTF-8 title, then row-major 16-byte cells —
    /// codepoint:u32be, fg colour (4), bg colour (4), attributes:u16be,
    /// 2 reserved bytes. Each colour is a tag byte then its value, zero-padded.
    ///
    /// v1 carried host-resolved RGB and is not accepted: it could not say
    /// "the client's default" or "palette index N", so it overrode the viewer's
    /// theme by construction.
    public static let formatVersion: UInt8 = 3
    /// Payload v2 carries VT sequences instead of packed cells. Preferred: the
    /// host describes screen *content* and this client's libghostty decides how
    /// it looks, so the local theme, the ANSI palette, and bold/underline/OSC 8
    /// all survive. Packed cells remain the fallback when the host's formatter
    /// fails, and the seed for a grid-diff client.
    public static let vtFormatVersion: UInt8 = 2
    /// Payload v4, sent only to a client that negotiated `vt_stream`. The
    /// header is v2's; the body is libghostty's own snapshot encoding.
    public static let nativeFormatVersion: UInt8 = 4
    public static let cellSize = 16
    public static let colorTagPalette: UInt8 = 1
    public static let colorTagRGB: UInt8 = 2

    public static func decode(_ payload: Data) -> Frame? {
        guard payload.count >= 12 else { return nil }
        return payload.withUnsafeBytes { raw -> Frame? in
            guard let base = raw.baseAddress else { return nil }
            let version = base.load(as: UInt8.self)
            guard version == formatVersion || version == vtFormatVersion || version == nativeFormatVersion else {
                return nil
            }
            let isNative = version == nativeFormatVersion
            let isVT = version == vtFormatVersion || isNative

            func u16(_ offset: Int) -> Int {
                Int(UInt16(bigEndian: base.advanced(by: offset).loadUnaligned(as: UInt16.self)))
            }
            let rows = u16(1)
            let cols = u16(3)
            let cursorX = u16(5)
            let cursorY = u16(7)
            let alternateScreen = base.advanced(by: 9).load(as: UInt8.self) != 0
            let titleLength = u16(10)

            let cellsOffset = 12 + titleLength
            guard cellsOffset <= raw.count else { return nil }
            let titleSlice = UnsafeBufferPointer(
                start: base.advanced(by: 12).assumingMemoryBound(to: UInt8.self),
                count: titleLength
            )
            guard let title = String(bytes: titleSlice, encoding: .utf8) else { return nil }

            if isVT {
                guard raw.count >= cellsOffset + 4 else { return nil }
                let length = Int(UInt32(bigEndian: base.advanced(by: cellsOffset).loadUnaligned(as: UInt32.self)))
                let start = cellsOffset + 4
                guard raw.count == start + length else { return nil }
                let bodyStart = payload.startIndex + start
                let body = Data(payload[bodyStart ..< (bodyStart + length)])
                return Frame(
                    rows: rows, cols: cols, cursorX: cursorX, cursorY: cursorY,
                    alternateScreen: alternateScreen, title: title, cells: [],
                    vt: isNative ? nil : body, native: isNative ? body : nil
                )
            }

            let cellCount = rows * cols
            guard raw.count == cellsOffset + cellCount * cellSize else { return nil }

            let bytes = base.assumingMemoryBound(to: UInt8.self)
            func color(_ start: Int) -> Color {
                switch bytes[start] {
                case colorTagPalette: return .palette(bytes[start + 1])
                case colorTagRGB: return .rgb(bytes[start + 1], bytes[start + 2], bytes[start + 3])
                default: return .default
                }
            }

            var cells = [Cell]()
            cells.reserveCapacity(cellCount)
            var offset = cellsOffset
            for _ in 0..<cellCount {
                let codepoint = UInt32(bigEndian: base.advanced(by: offset).loadUnaligned(as: UInt32.self))
                cells.append(Cell(
                    codepoint: codepoint,
                    foreground: color(offset + 4),
                    background: color(offset + 8)
                ))
                offset += cellSize
            }

            return Frame(
                rows: rows, cols: cols, cursorX: cursorX, cursorY: cursorY,
                alternateScreen: alternateScreen, title: title, cells: cells
            )
        }
    }

    /// Builds the repaint byte stream. Runs of cells sharing colours coalesce
    /// into one SGR + text run to keep the stream small. The result is
    /// idempotent — feeding it again repaints the same frame — so a mid-session
    /// keyframe (the resize barrier's fresh `S`) can reuse it verbatim.
    public static func render(_ frame: Frame) -> Data {
        // v2: the host already produced the repaint, prologue included. Replay it
        // verbatim — deciding anything about colour here is exactly the bug this
        // format exists to fix, and a client-side prelude is what the host-owned
        // prologue replaces. The old one was also asymmetric in the same way the
        // formatter is: it entered the alternate screen for an alt-screen frame
        // but never left it, so a primary-screen snapshot arriving while this
        // surface still sat in alt repainted onto the wrong buffer.
        if let vt = frame.vt {
            return vt
        }
        // A native snapshot is decoded, never replayed, and carries no cells.
        guard frame.native == nil else { return Data() }

        var output = String()
        // Alt-screen frames (vim, top) must repaint on the alternate buffer, or
        // the redraw lands on the primary screen and the live TUI paints over a
        // stale scrollback. Primary-screen frames leave the buffer alone.
        if frame.alternateScreen {
            output += "\u{1b}[?1049h"
        }
        output += "\u{1b}[2J\u{1b}[H"

        for row in 0..<frame.rows {
            output += "\u{1b}[\(row + 1);1H"
            var column = 0
            while column < frame.cols {
                let cell = frame.cells[row * frame.cols + column]
                // Extend the run while colours hold.
                var runEnd = column + 1
                while runEnd < frame.cols {
                    let next = frame.cells[row * frame.cols + runEnd]
                    if next.foreground != cell.foreground || next.background != cell.background {
                        break
                    }
                    runEnd += 1
                }
                output += "\u{1b}[\(cell.foreground.sgr(base: 30));\(cell.background.sgr(base: 40))m"
                for index in column..<runEnd {
                    let point = frame.cells[row * frame.cols + index].codepoint
                    output.unicodeScalars.append(Unicode.Scalar(point == 0 ? 32 : point)
                        ?? Unicode.Scalar(32))
                }
                column = runEnd
            }
        }

        output += "\u{1b}[0m\u{1b}[\(frame.cursorY + 1);\(frame.cursorX + 1)H"
        return Data(output.utf8)
    }
}
