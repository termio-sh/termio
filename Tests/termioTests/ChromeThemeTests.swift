import AppKit
import GhosttyTheme
import SwiftUI
import XCTest
@testable import termio

/// The chrome colours are derived, not picked, so one test can hold every
/// built-in theme to the same rules.
@MainActor
final class ChromeThemeTests: XCTestCase {
    private func lightness(_ color: Color) -> CGFloat {
        Oklab(NSColor(color))?.lightness ?? -1
    }

    /// Oklab is a pile of magic constants: one transposed digit would shift every surface.
    func testOklabRoundTripsSRGB() throws {
        let samples: [NSColor] = [
            .init(srgbRed: 0, green: 0, blue: 0, alpha: 1),
            .init(srgbRed: 1, green: 1, blue: 1, alpha: 1),
            .init(srgbRed: 0.5, green: 0.5, blue: 0.5, alpha: 1),
            .init(srgbRed: 0.051, green: 0.745, blue: 0.306, alpha: 1),
            .init(srgbRed: 1, green: 0.18, blue: 0.247, alpha: 1),
            .init(srgbRed: 0.11, green: 0.13, blue: 0.18, alpha: 1),
        ]
        for sample in samples {
            let back = try XCTUnwrap(Oklab(sample)).color
            XCTAssertEqual(back.redComponent, sample.redComponent, accuracy: 0.002)
            XCTAssertEqual(back.greenComponent, sample.greenComponent, accuracy: 0.002)
            XCTAssertEqual(back.blueComponent, sample.blueComponent, accuracy: 0.002)
        }
    }

    /// Dark: the same lightness step above the terminal on every theme. Light: the terminal
    /// background itself, as in Rex, so a card is set off by its hairline alone.
    func testPanelIsTheSameLightnessStepOnEveryTheme() throws {
        for definition in ThemeLibrary.builtInThemes {
            let chrome = try XCTUnwrap(ChromeTheme(definition), definition.name)
            let step = lightness(chrome.panelBackground) - lightness(chrome.background)
            if chrome.isDark {
                // Giving up chroma moves lightness a little once the colour is back in sRGB.
                XCTAssertEqual(step, 0.035, accuracy: 0.012, definition.name)
            } else {
                XCTAssertEqual(step, 0, accuracy: 0.001, definition.name)
            }
        }
    }

    /// Above the panel on a dark theme. A light panel can already be white, so there the tile
    /// only never sinks below it; its outline sets it off.
    func testRaisedSurfaceStandsAboveThePanel() throws {
        for definition in ThemeLibrary.builtInThemes {
            let chrome = try XCTUnwrap(ChromeTheme(definition), definition.name)
            let floor = lightness(chrome.panelBackground) + (chrome.isDark ? 0.02 : -0.001)
            XCTAssertGreaterThan(lightness(chrome.raisedBackground), floor, definition.name)
        }
    }

    func testMutedTextHoldsItsContrastOnThePanel() throws {
        for definition in ThemeLibrary.builtInThemes {
            let chrome = try XCTUnwrap(ChromeTheme(definition), definition.name)
            let muted = ChromeTheme.contrastRatio(chrome.secondaryForeground, chrome.panelBackground)
            let full = ChromeTheme.contrastRatio(chrome.foreground, chrome.panelBackground)
            // A theme whose own foreground is under the target keeps the foreground.
            XCTAssertGreaterThanOrEqual(muted, min(4.5, full) - 0.01, definition.name)
            XCTAssertLessThanOrEqual(muted, max(4.8, full), definition.name)
        }
    }

    /// Every theme the app ships, not only the curated list: a user can pick
    /// any of them, and Rex's hand-tuned set is 41.
    private var catalog: [GhosttyThemeDefinition] {
        var seen = Set<String>()
        return "abcdefghijklmnopqrstuvwxyz0123456789".flatMap { GhosttyThemeCatalog.search(String($0)) }
            .filter { seen.insert($0.name).inserted }
    }

    /// Each role holds its floor against what it sits on, on all of them,
    /// and the three row fills step the same way at rising strength.
    func testEveryRoleHoldsItsFloorOnEveryTheme() throws {
        let themes = catalog
        XCTAssertGreaterThan(themes.count, 400)
        typealias Floor = ChromeTheme.Floor
        var failures: [String] = []
        for definition in themes {
            let chrome = try XCTUnwrap(ChromeTheme(definition), definition.name)
            func check(_ role: String, _ ink: Color, _ ground: Color, _ floor: Double) {
                let ratio = ChromeTheme.contrastRatio(ink, ground)
                if ratio < floor - 0.01 { failures.append("\(definition.name) \(role) \(String(format: "%.2f", ratio))") }
            }
            check("text/panel", chrome.foreground, chrome.panelBackground, Floor.text)
            check("text/background", chrome.foreground, chrome.background, Floor.text)
            check("secondary/panel", chrome.secondaryForeground, chrome.panelBackground, Floor.text)
            check("tertiary/panel", chrome.tertiaryForeground, chrome.panelBackground, Floor.quiet)
            check("strongStroke/panel", chrome.strongStroke, chrome.panelBackground, Floor.quiet)
            check("stroke/panel", chrome.stroke, chrome.panelBackground, Floor.hairline)
            check("accent/background", chrome.accent, chrome.background, Floor.quiet)
            check("text/selected", chrome.foreground, chrome.selectedFill, Floor.text)
            let steps = [chrome.panelBackground, chrome.hoverFill, chrome.pressedFill, chrome.selectedFill]
                .map { abs(lightness($0) - lightness(chrome.panelBackground)) }
            if !(steps[0] < steps[1] && steps[1] < steps[2] && steps[2] < steps[3]) {
                failures.append("\(definition.name) fills do not rise")
            }
        }
        XCTAssertEqual(failures, [], "\(failures.count) failures")
    }

    /// The overlay form of each role lands on the solid step over the panel,
    /// so a chip drawn as ink at an alpha matches a row drawn solid.
    func testInkOverlaysLandOnTheSolidSteps() throws {
        for definition in catalog {
            let chrome = try XCTUnwrap(ChromeTheme(definition), definition.name)
            let overlays = ChromeInk(chrome)
            for (name, overlay, solid) in [
                ("hover", overlays.hover, chrome.hoverFill), ("selected", overlays.selected, chrome.selectedFill),
                ("stroke", overlays.stroke, chrome.stroke),
            ] {
                let alpha = NSColor(overlay).alphaComponent
                guard let ink = NSColor(overlay).withAlphaComponent(1).usingColorSpace(.sRGB),
                      let ground = NSColor(chrome.panelBackground).usingColorSpace(.sRGB)
                else { continue }
                let mixed = NSColor(
                    srgbRed: ground.redComponent + (ink.redComponent - ground.redComponent) * alpha,
                    green: ground.greenComponent + (ink.greenComponent - ground.greenComponent) * alpha,
                    blue: ground.blueComponent + (ink.blueComponent - ground.blueComponent) * alpha, alpha: 1)
                XCTAssertEqual(lightness(Color(nsColor: mixed)), lightness(solid), accuracy: 0.01, "\(definition.name) \(name)")
            }
        }
    }
}
