import Foundation
import XCTest
import XFilesCore
import XFilesMac

final class FileNameMaskTests: XCTestCase {
    func testPlainSearchIsCaseInsensitiveAndTreatsDotsLiterally() {
        XCTAssertTrue(FileNameMask("PRO").matches("sample.xcodeproj"))
        XCTAssertTrue(FileNameMask(".").matches(".gitignore"))
        XCTAssertFalse(FileNameMask(".").matches("README"))
    }

    func testWildcardSearchMatchesTheWholeFilename() {
        XCTAssertTrue(FileNameMask("*.swift").matches("App.Swift"))
        XCTAssertFalse(FileNameMask("*.swift").matches("App.swift.bak"))
        XCTAssertTrue(FileNameMask("file?.txt").matches("file7.txt"))
        XCTAssertFalse(FileNameMask("file?.txt").matches("file17.txt"))
        XCTAssertTrue(FileNameMask("report(*)?.txt").matches("report(2026)1.txt"))
    }

    func testPackagesCanBeBrowsedAsDirectories() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let names = ["Sample.xcodeproj", "Sample.xcworkspace", "Sample.app"]
        for name in names {
            let package = root.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: package, withIntermediateDirectories: false)
            try Data("example".utf8).write(to: package.appendingPathComponent("contents.txt"))
        }
        let fs = MacFileSystem()
        let token = Cancellation()
        let packages = try fs.list(root, cancellation: token)
        XCTAssertEqual(Set(packages.map(\.name)), Set(names))
        for package in packages {
            XCTAssertTrue(package.opensInPanel)
            XCTAssertNotEqual(package.kind, .folder)
            XCTAssertEqual(try fs.list(package.url, cancellation: token).map(\.name), ["contents.txt"])
        }
    }
}
