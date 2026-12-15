import XCTest
@testable import termio

final class FuzzySearchTests: XCTestCase {
    private func withTemporaryRepo(_ body: (URL) throws -> Void) throws {
        let repo = FileManager.default.temporaryDirectory
            .appendingPathComponent("termio-fuzzy-search-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: repo) }
        try git(["init", "-q"], in: repo)
        // Pin git's default quoting on so the test still catches regressions on machines
        // whose global config sets `core.quotepath = false`.
        try git(["config", "core.quotepath", "true"], in: repo)
        try body(repo)
    }

    private func git(_ arguments: [String], in repo: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = arguments
        process.currentDirectoryURL = repo
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, "git \(arguments.joined(separator: " ")) failed")
    }

    private func write(_ relative: String, in repo: URL) throws {
        let url = repo.appendingPathComponent(relative)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try Data("test\n".utf8).write(to: url)
    }

    func testListFilesReturnsUnquotedNonASCIIAndQuotedPaths() throws {
        try withTemporaryRepo { repo in
            let expected: Set<String> = [
                "README.md",
                "docs/中文.md",
                "a \"quoted\".txt",
            ]
            for relative in expected {
                try write(relative, in: repo)
            }
            // Stage one non-ASCII file so both `--cached` and `--others` paths are exercised.
            try git(["add", "docs/中文.md"], in: repo)

            let files = FuzzySearch.listFiles(under: repo, limit: 100)
            XCTAssertEqual(Set(files.map(\.relative)), expected)
            for file in files {
                XCTAssertTrue(
                    FileManager.default.fileExists(atPath: file.url.path),
                    "listed file does not exist on disk: \(file.relative)"
                )
            }
            XCTAssertNotNil(FuzzySearch.score("中文", in: "docs/中文.md"))
        }
    }

    func testListFilesRespectsLimit() throws {
        try withTemporaryRepo { repo in
            for index in 0..<5 {
                try write("file-\(index).txt", in: repo)
            }
            let files = FuzzySearch.listFiles(under: repo, limit: 3)
            XCTAssertEqual(files.count, 3)
        }
    }
}
