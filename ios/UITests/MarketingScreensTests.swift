import XCTest

/// Not a test of behavior — a screenshot harness for App Store material.
/// Drives the app against a REAL device's roster (its `termio://device` invite
/// passed via the `DEVICE_INVITE` runner environment variable) and attaches a named screenshot
/// of each marketing state; `xcresulttool export attachments` pulls them out.
/// Skips itself when no invite is provided, so CI never runs it.
final class MarketingScreensTests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    private func shoot(_ app: XCUIApplication, _ name: String) {
        // Give animations and the terminal renderer a beat to settle.
        Thread.sleep(forTimeInterval: 2.5)
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// Opens the session row with the given title from the project page,
    /// captures keyboard-up and full-screen states, then pops back.
    private func captureSession(
        _ app: XCUIApplication, row: String, slug: String, keyboardShot: Bool
    ) {
        let sessionRow = app.staticTexts[row].firstMatch
        XCTAssertTrue(sessionRow.waitForExistence(timeout: 8), "no session row \(row)")
        sessionRow.tap()
        let back = app.buttons["terminal.back"]
        XCTAssertTrue(back.waitForExistence(timeout: 8))
        if keyboardShot {
            shoot(app, "\(slug)-keyboard")
        }
        // A pan on the surface resigns first responder — the keyboard drops
        // and the terminal stretches to the screen bottom.
        app.swipeDown()
        shoot(app, "\(slug)-full")
        back.tap()
    }

    /// Keyboard-up shots of a few named agent sessions — the terminal opens
    /// with the keyboard presented, so the shot is straight after the push.
    func testAgentKeyboardShots() throws {
        let fileInvite = (try? String(contentsOfFile: "/tmp/marketing-device-invite", encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let invite = ProcessInfo.processInfo.environment["DEVICE_INVITE"] ?? fileInvite,
              !invite.isEmpty
        else {
            throw XCTSkip("DEVICE_INVITE not set — marketing capture is manual-only")
        }
        let app = XCUIApplication()
        app.launchArguments = ["-device-invite", invite]
        app.launch()

        let shots: [(project: String, row: String, slug: String)] = [
            ("home", "Terminal", "terminal"),
        ]
        for shot in shots {
            let project = app.staticTexts[shot.project].firstMatch
            XCTAssertTrue(project.waitForExistence(timeout: 10), "no project \(shot.project)")
            project.tap()
            let row = app.staticTexts[shot.row].firstMatch
            XCTAssertTrue(row.waitForExistence(timeout: 8), "no session row \(shot.row)")
            row.tap()
            let back = app.buttons["terminal.back"]
            XCTAssertTrue(back.waitForExistence(timeout: 8))
            shoot(app, "\(shot.slug)-keyboard")
            back.tap()
            let home = app.buttons["project.back"].firstMatch
            if home.waitForExistence(timeout: 3) { home.tap() }
        }
    }

    func testMarketingScreens() throws {
        // Runner env when it propagates, else a host-side file — simulator
        // processes share the host filesystem, and TEST_RUNNER_ vars don't
        // reliably reach the UI-test runner from xcodebuild.
        let fileInvite = (try? String(contentsOfFile: "/tmp/marketing-device-invite", encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let invite = ProcessInfo.processInfo.environment["DEVICE_INVITE"] ?? fileInvite,
              !invite.isEmpty
        else {
            throw XCTSkip("DEVICE_INVITE not set — marketing capture is manual-only")
        }
        let app = XCUIApplication()
        app.launchArguments = ["-device-invite", invite]
        app.launch()

        // Projects root.
        XCTAssertTrue(app.staticTexts["home"].waitForExistence(timeout: 10))
        shoot(app, "projects")

        // The home project's session list.
        app.staticTexts["home"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts["Claude Code"].firstMatch.waitForExistence(timeout: 8))
        shoot(app, "sessions")

        captureSession(app, row: "Claude Code", slug: "claude", keyboardShot: true)
        captureSession(app, row: "Codex", slug: "codex", keyboardShot: true)
        captureSession(app, row: "Terminal", slug: "terminal", keyboardShot: false)
    }
}
