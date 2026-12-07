import XCTest
@testable import termio

final class CommandIconCatalogTests: XCTestCase {
    private let catalog = CommandIconCatalog.shared

    func testNamesTheProgramDirectly() {
        XCTAssertEqual(catalog.icon(forForegroundArguments: ["/opt/homebrew/bin/nvim", "README.md"])?.id, "nvim")
        XCTAssertEqual(catalog.icon(forForegroundArguments: ["htop"])?.id, "htop")
        XCTAssertEqual(catalog.icon(forForegroundArguments: ["kubectl", "get", "pods"])?.id, "kubectl")
    }

    func testLooksPastARuntimeOrWrapper() {
        XCTAssertEqual(catalog.icon(forForegroundArguments: ["node", "/usr/local/lib/node_modules/vite/bin/vite.js"])?.id, "vite")
        XCTAssertEqual(catalog.icon(forForegroundArguments: ["sudo", "-E", "docker", "ps"])?.id, "docker")
        XCTAssertEqual(catalog.icon(forForegroundArguments: ["env", "FOO=1", "cargo", "build"])?.id, "cargo")
        // A runtime running a script nobody knows is still the runtime.
        XCTAssertEqual(catalog.icon(forForegroundArguments: ["python3", "train.py"])?.id, "python")
    }

    func testAShellAtItsPromptHasNoIcon() {
        XCTAssertNil(catalog.icon(forForegroundArguments: ["-zsh"]))
        XCTAssertNil(catalog.icon(forForegroundArguments: ["/bin/bash", "--login"]))
        XCTAssertNil(catalog.icon(forForegroundArguments: []))
    }

    func testUnknownProgramHasNoIcon() {
        XCTAssertNil(catalog.icon(forForegroundArguments: ["./my-script"]))
    }
}
