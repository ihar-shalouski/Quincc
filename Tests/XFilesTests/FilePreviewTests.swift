import Foundation
import XCTest
import XFilesCore
import XFilesMac

final class FilePreviewTests: XCTestCase {
    func testDetectsTextAndHexByBytes() throws {
        let content = "Hello, café\nText 👋\t"
        let utf8 = try FilePreview(data: Data(content.utf8))
        XCTAssertEqual(utf8.mode, .text)
        XCTAssertEqual(utf8.display, content)
        let utf16 = try FilePreview(data: Data([0xFF, 0xFE]) + XCTUnwrap(content.data(using: .utf16LittleEndian)))
        XCTAssertEqual(utf16.mode, .text)
        XCTAssertEqual(utf16.display, content)
        let noBOM = try FilePreview(data: Data([0x41, 0, 0x42, 0, 0x43, 0]))
        XCTAssertEqual(noBOM.display, "ABC")
        let hex = try FilePreview(data: Data([0xFF, 0x00, 0x41, 0x0A]))
        XCTAssertEqual(hex.mode, .hex)
        XCTAssertTrue(hex.display.hasPrefix("00000000  FF 00 41 0A"))
        XCTAssertTrue(hex.display.hasSuffix("|..A.|\n"))
        XCTAssertEqual(hex.byteCount, 4)
        XCTAssertEqual(try FilePreview(data: Data()).mode, .text)
    }

    func testDeclaredOversizeSkipsTheReaderAndUnknownSizeIsBounded() throws {
        let limit = FilePreview.maximumBytes
        var requested = 0
        XCTAssertThrowsError(try FilePreview.read(declaredSize: Int64(limit + 1), cancellation: Cancellation()) {
            requested += $0.count
            return $0.count
        }) { XCTAssertEqual($0 as? PreviewProblem, .tooLarge) }
        XCTAssertEqual(requested, 0)

        XCTAssertThrowsError(try FilePreview.read(declaredSize: nil, cancellation: Cancellation()) {
            requested += $0.count
            return $0.count
        }) { XCTAssertEqual($0 as? PreviewProblem, .tooLarge) }
        XCTAssertEqual(requested, limit + 1)
    }

    func testNativeReaderAcceptsExactLimitAndRejectsLargeFilesAndDirectories() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("plain-text.bin")
        let adapter = MacFileSystem()
        let bytes = Data(repeating: 65, count: FilePreview.maximumBytes)
        try bytes.write(to: file)
        XCTAssertEqual(try adapter.readPreview(file, cancellation: Cancellation()), bytes)

        let handle = try FileHandle(forWritingTo: file)
        try handle.truncate(atOffset: 100 * 1024 * 1024)
        try handle.close()
        XCTAssertThrowsError(try adapter.readPreview(file, cancellation: Cancellation())) {
            XCTAssertEqual($0 as? PreviewProblem, .tooLarge)
        }
        XCTAssertThrowsError(try adapter.readPreview(root, cancellation: Cancellation())) {
            XCTAssertEqual($0 as? PreviewProblem, .notRegularFile)
        }
        let cancellation = Cancellation()
        cancellation.cancel()
        XCTAssertThrowsError(try adapter.readPreview(file, cancellation: cancellation)) {
            XCTAssertTrue($0 is CancellationError)
        }
    }
}
