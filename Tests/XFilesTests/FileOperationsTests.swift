import Foundation
import XCTest
import XFilesCore
import XFilesMac

final class FileOperationsTests: XCTestCase {
    private let adapter = MacFileSystem()
    private var root: URL!
    private var source: URL!
    private var destination: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        source = root.appendingPathComponent("left", isDirectory: true)
        destination = root.appendingPathComponent("right", isDirectory: true)
        for folder in [source!, destination!] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: root)
    }

    private func file(_ name: String, in folder: URL? = nil, text: String = "test") throws -> URL {
        let url = (folder ?? source).appendingPathComponent(name)
        try Data(text.utf8).write(to: url)
        return url
    }

    func testListingIncludesHiddenAndStaysShallow() throws {
        _ = try file(".hidden")
        _ = try file("image.png")
        let nested = source.appendingPathComponent("folder", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: false)
        _ = try file("nested", in: nested)

        let entries = try adapter.list(source, cancellation: Cancellation())
        XCTAssertEqual(Set(entries.map(\.name)), [".hidden", "image.png", "folder"])
        XCTAssertEqual(entries.first { $0.name == "image.png" }?.kind, .image)
        XCTAssertEqual(entries.first { $0.name == ".hidden" }?.isHidden, true)
        XCTAssertThrowsError(try adapter.list(source.appendingPathComponent("missing"), cancellation: Cancellation()))
    }

    func testFolderUsageIsRecursiveAndDoesNotFollowLinks() throws {
        let nested = source.appendingPathComponent("folder", isDirectory: true)
        let deeper = nested.appendingPathComponent("deeper", isDirectory: true)
        let empty = source.appendingPathComponent("empty", isDirectory: true)
        try FileManager.default.createDirectory(at: deeper, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: false)
        _ = try file(".hidden", text: "abc")
        _ = try file("nested.txt", in: deeper, text: "123456")
        _ = try file("sibling.txt", in: nested, text: "12")
        _ = try file("outside.txt", in: destination, text: "not included")
        let link = nested.appendingPathComponent("external")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: destination)

        var progress: [Int] = []
        let sizes = FolderSizeCache()
        var depths: [String: Int] = [:]
        let usage = try adapter.folderUsage(at: source, cancellation: Cancellation(), folderLimit: sizes.capacity, completedFolder: { url, size, depth in
            sizes.record(size, at: url, depth: depth)
            depths[url.lastPathComponent] = depth
        }) {
            progress.append($0.itemsScanned)
        }
        XCTAssertEqual(usage.bytes, 11)
        XCTAssertEqual(usage.regularFiles, 3)
        XCTAssertEqual(usage.itemsScanned, 7)
        XCTAssertEqual(usage.skippedItems, 0)
        XCTAssertEqual(progress, Array(1...7))
        XCTAssertEqual(sizes.size(at: source), 11)
        XCTAssertEqual(sizes.size(at: nested), 8)
        XCTAssertEqual(sizes.size(at: deeper), 6)
        XCTAssertEqual(sizes.size(at: empty), 0)
        XCTAssertEqual(depths, ["left": 0, "folder": 1, "deeper": 2, "empty": 1])
        XCTAssertNil(sizes.size(at: link))
        XCTAssertThrowsError(try adapter.folderUsage(at: link, cancellation: Cancellation()) { _ in
            XCTFail("Folder usage must not follow a symbolic link")
        })
    }

    func testFolderUsageStopsAfterCancellation() throws {
        _ = try file("first")
        _ = try file("second")
        let cancellation = Cancellation()
        var updates = 0
        XCTAssertThrowsError(try adapter.folderUsage(at: source, cancellation: cancellation, folderLimit: 16, completedFolder: { _, _, _ in
            XCTFail("A cancelled scan must not publish the unfinished root")
        }) { _ in
            updates += 1
            cancellation.cancel()
        }) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertEqual(updates, 1)
    }

    func testFolderUsageDeduplicatesHardLinksWithinEachSubtreeAndIgnoresSymbolicCycles() throws {
        let left = source.appendingPathComponent("left", isDirectory: true)
        let right = source.appendingPathComponent("right", isDirectory: true)
        let nested = right.appendingPathComponent("nested", isDirectory: true)
        for folder in [left, nested] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let original = try file("original", in: left, text: "123456")
        try FileManager.default.linkItem(at: original, to: left.appendingPathComponent("alias"))
        try FileManager.default.linkItem(at: original, to: right.appendingPathComponent("alias"))
        try FileManager.default.linkItem(at: original, to: nested.appendingPathComponent("alias"))
        try FileManager.default.createSymbolicLink(at: nested.appendingPathComponent("cycle"), withDestinationURL: source)
        _ = try file("independent", in: right, text: "123")

        let sizes = FolderSizeCache()
        let usage = try adapter.folderUsage(at: source, cancellation: Cancellation(), folderLimit: sizes.capacity, completedFolder: { url, size, depth in
            sizes.record(size, at: url, depth: depth)
        }) { _ in }
        XCTAssertEqual(usage.bytes, 9)
        XCTAssertEqual(usage.regularFiles, 2)
        XCTAssertEqual(usage.itemsScanned, 9)
        XCTAssertEqual(usage.skippedItems, 0)
        XCTAssertEqual(sizes.size(at: left), 6)
        XCTAssertEqual(sizes.size(at: right), 9)
        XCTAssertEqual(sizes.size(at: nested), 6)
    }

    func testFolderSizeCacheEvictsDeepestThenOldestOnOverflow() {
        let sizes = FolderSizeCache(capacity: FolderSizeCache.minimumCapacity)
        let batch = FolderSizeCache.overflowBatchSize
        func path(_ index: Int) -> URL { source.appendingPathComponent(String(index), isDirectory: true) }
        for index in 0..<sizes.capacity {
            sizes.record(Int64(index), at: path(index), depth: index <= batch ? 4 : 1)
        }
        let first = source.appendingPathComponent("./0", isDirectory: true)
        let next = source.appendingPathComponent("next", isDirectory: true)
        XCTAssertEqual(sizes.size(at: first), 0)
        sizes.record(42, at: first, depth: 4)
        XCTAssertEqual(sizes.count, 16_384)
        sizes.record(7, at: next, depth: 0)
        XCTAssertEqual(sizes.size(at: first), 42)
        for index in 1...batch { XCTAssertNil(sizes.size(at: path(index))) }
        XCTAssertEqual(sizes.size(at: path(batch + 1)), Int64(batch + 1))
        XCTAssertEqual(sizes.size(at: next), 7)
        XCTAssertEqual(sizes.count, sizes.capacity + 1 - batch)
    }

    func testFolderSizeCacheAppliesNewLimitsToExistingEntries() {
        let sizes = FolderSizeCache()
        XCTAssertEqual(sizes.capacity, 262_144)
        let first = source.appendingPathComponent("0", isDirectory: true)
        sizes.record(42, at: first, depth: 0)
        XCTAssertFalse(sizes.setCapacity(Int.max))
        XCTAssertEqual(sizes.capacity, 1_048_576)
        XCTAssertEqual(sizes.size(at: first), 42)

        for index in 1...FolderSizeCache.minimumCapacity {
            sizes.record(Int64(index), at: source.appendingPathComponent(String(index), isDirectory: true), depth: 1)
        }
        XCTAssertTrue(sizes.setCapacity(0))
        XCTAssertEqual(sizes.capacity, 16_384)
        XCTAssertEqual(sizes.count, 16_384)
        XCTAssertEqual(sizes.size(at: first), 42)
        XCTAssertNil(sizes.size(at: source.appendingPathComponent("1")))
    }

    func testRecursiveCopyKeepsSymbolicLinksAndRejectsSelfCopy() throws {
        let original = try file("original")
        let link = source.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "original")
        let outside = destination.appendingPathComponent("copy")
        _ = try adapter.copy(source, to: outside, cancellation: Cancellation())
        XCTAssertEqual(try Data(contentsOf: outside.appendingPathComponent("original")), try Data(contentsOf: original))
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: outside.appendingPathComponent("link").path), "original")
        let broken = source.appendingPathComponent("broken")
        try FileManager.default.createSymbolicLink(atPath: broken.path, withDestinationPath: "missing")
        let copiedLink = destination.appendingPathComponent("broken")
        _ = try adapter.copy(broken, to: copiedLink, cancellation: Cancellation())
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: copiedLink.path), "missing")
        XCTAssertThrowsError(try adapter.copy(source, to: source.appendingPathComponent("nested"), cancellation: Cancellation()))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.path).sorted(), ["broken", "copy"])
    }

    func testCollisionKeepsDestinationAndBatchCanContinue() async throws {
        let collision = try file("same")
        let independent = try file("different")
        let existing = try file("same", in: destination, text: "keep")
        let operations = FileOperations(fileSystem: adapter)
        let report = await operations.perform(.action(.copy([collision, independent], into: destination)), cancellation: Cancellation())
        XCTAssertEqual(report.completed, 1)
        XCTAssertEqual(report.issues.map(\.url), [collision])
        XCTAssertTrue(report.canUndo)
        XCTAssertEqual(try String(contentsOf: existing, encoding: .utf8), "keep")
        XCTAssertEqual(try String(contentsOf: destination.appendingPathComponent("different"), encoding: .utf8), "test")
    }

    func testExactTransferPathsCanChangeAnItemsName() async throws {
        let original = try file("report")
        let copied = destination.appendingPathComponent("report copy")
        let moved = destination.appendingPathComponent("renamed report")
        let operations = FileOperations(fileSystem: adapter)

        let copyReport = await operations.perform(.action(.copyItem(original, to: copied)), cancellation: Cancellation())
        XCTAssertEqual(copyReport.completed, 1)
        XCTAssertEqual(try String(contentsOf: copied, encoding: .utf8), "test")
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.appendingPathComponent("report").path))

        let moveReport = await operations.perform(.action(.moveItem(original, to: moved)), cancellation: Cancellation())
        XCTAssertEqual(moveReport.completed, 1)
        XCTAssertEqual(try String(contentsOf: moved, encoding: .utf8), "test")
        XCTAssertFalse(FileManager.default.fileExists(atPath: original.path))

        let undo = await operations.perform(.undo, cancellation: Cancellation())
        XCTAssertEqual(undo.completed, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: moved.path))
        XCTAssertEqual(try String(contentsOf: original, encoding: .utf8), "test")
    }

    func testKeepBothForRemainingConflictsUsesAnUnusedName() async throws {
        let first = try file("first.txt")
        let second = try file("second.txt")
        _ = try file("first.txt", in: destination, text: "existing")
        _ = try file("second.txt", in: destination, text: "existing")
        _ = try file("first (2).txt", in: destination, text: "also existing")
        let operations = FileOperations(fileSystem: adapter)
        let report = await operations.perform(.action(.copy([first, second], into: destination)),
                                              cancellation: Cancellation(), resolveConflict: { conflict in
            XCTAssertEqual(conflict.source, first)
            XCTAssertTrue(conflict.hasRemainingItems)
            return ConflictDecision(.keepBoth, appliesToRemaining: true)
        })
        XCTAssertEqual(report.completed, 2)
        XCTAssertTrue(report.issues.isEmpty)
        XCTAssertEqual(try String(contentsOf: destination.appendingPathComponent("first (3).txt"), encoding: .utf8), "test")
        XCTAssertEqual(try String(contentsOf: destination.appendingPathComponent("second (2).txt"), encoding: .utf8), "test")
    }

    func testSkipAndStopPreserveTheDestinationAndEarlierUndo() async throws {
        let first = try file("first")
        let skipped = try file("skip")
        let stopped = try file("stop")
        let untouched = try file("untouched")
        let skippedTarget = try file("skip", in: destination, text: "existing")
        let stoppedTarget = try file("stop", in: destination, text: "existing")
        let operations = FileOperations(fileSystem: adapter)
        let report = await operations.perform(.action(.move([first, skipped, stopped, untouched], into: destination)),
                                              cancellation: Cancellation(), resolveConflict: { conflict in
            ConflictDecision(conflict.source == skipped ? .skip : .stop)
        })
        XCTAssertEqual(report.completed, 1)
        XCTAssertEqual(report.skipped, 1)
        XCTAssertTrue(report.cancelled)
        XCTAssertTrue(report.canUndo)
        XCTAssertTrue(FileManager.default.fileExists(atPath: untouched.path))
        XCTAssertEqual(try String(contentsOf: skippedTarget, encoding: .utf8), "existing")
        XCTAssertEqual(try String(contentsOf: stoppedTarget, encoding: .utf8), "existing")
        let undo = await operations.perform(.undo, cancellation: Cancellation())
        XCTAssertTrue(undo.issues.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.path))
    }

    func testReplaceMoveRestoresBothOriginalItemsOnUndo() async throws {
        let name = UUID().uuidString + ".txt"
        let original = try file(name, text: "new")
        let target = try file(name, in: destination, text: "old")
        let operations = FileOperations(fileSystem: adapter)
        let report = await operations.perform(.action(.moveItem(original, to: target)),
                                              cancellation: Cancellation(), resolveConflict: { conflict in
            XCTAssertTrue(conflict.canReplace)
            return ConflictDecision(.replace)
        })
        XCTAssertEqual(report.completed, 1, String(describing: report.issues))
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "new")
        XCTAssertFalse(FileManager.default.fileExists(atPath: original.path))

        let undo = await operations.perform(.undo, cancellation: Cancellation())
        XCTAssertTrue(undo.issues.isEmpty)
        XCTAssertEqual(try String(contentsOf: original, encoding: .utf8), "new")
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "old")
    }

    func testReplaceRejectsDestinationChangedWhileDeciding() async throws {
        let original = try file("new")
        let target = try file("existing", in: destination, text: "old")
        let moved = destination.appendingPathComponent("old-version")
        let operations = FileOperations(fileSystem: adapter)
        let report = await operations.perform(.action(.copyItem(original, to: target)),
                                              cancellation: Cancellation(), resolveConflict: { conflict in
            XCTAssertTrue(conflict.canReplace)
            do {
                try FileManager.default.moveItem(at: target, to: moved)
                try Data("other".utf8).write(to: target)
            } catch { XCTFail(error.localizedDescription) }
            return ConflictDecision(.replace)
        })
        XCTAssertEqual(report.completed, 0)
        XCTAssertEqual(report.issues.count, 1)
        XCTAssertFalse(report.canUndo)
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "other")
        XCTAssertEqual(try String(contentsOf: moved, encoding: .utf8), "old")
    }

    func testRecursiveFindMatchesBasenamesAndSkipsLinkTargets() throws {
        let nested = source.appendingPathComponent("nested", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: false)
        _ = try file("FIRST.SWIFT")
        _ = try file("second.swift", in: nested)
        _ = try file("third.swift.extra", in: nested)
        _ = try file("outside.swift", in: destination)
        try FileManager.default.createSymbolicLink(at: source.appendingPathComponent("link"), withDestinationURL: destination)
        try FileManager.default.createSymbolicLink(at: nested.appendingPathComponent("cycle"), withDestinationURL: source)

        let mask = FileNameMask("*.swift", wholeName: true)
        var matches: [String] = []
        let complete = try adapter.find(at: source, mask: mask, limit: 10, cancellation: Cancellation()) { _, path in
            matches.append(path)
        }
        XCTAssertEqual(Set(matches), ["FIRST.SWIFT", "nested/second.swift"])
        XCTAssertFalse(complete.limitReached)
        XCTAssertEqual(complete.skipped, 0)
        let limited = try adapter.find(at: source, mask: mask, limit: 1, cancellation: Cancellation()) { _, _ in }
        XCTAssertTrue(limited.limitReached)

        let token = Cancellation()
        XCTAssertThrowsError(try adapter.find(at: source, mask: mask, limit: 10, cancellation: token) { _, _ in
            token.cancel()
        }) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertFalse(FileNameMask("FIRST", wholeName: true).matches("FIRST.SWIFT"))
    }

    func testNewFolderRejectsConflictsAndUndoProtectsContents() async throws {
        let operations = FileOperations(fileSystem: adapter)
        let name = "XFiles-test-" + UUID().uuidString
        let folder = source.appendingPathComponent(name, isDirectory: true)
        let request = OperationRequest.action(.createDirectory(in: source, name: name))
        let created = await operations.perform(request, cancellation: Cancellation())
        XCTAssertEqual(created.completed, 1, String(describing: created.issues))
        XCTAssertTrue(created.canUndo)

        let conflict = await operations.perform(request, cancellation: Cancellation())
        XCTAssertEqual(conflict.completed, 0)
        XCTAssertEqual(conflict.issues.count, 1)
        let invalid = await operations.perform(.action(.createDirectory(in: source, name: "../outside")), cancellation: Cancellation())
        XCTAssertEqual(invalid.issues.count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("outside").path))

        let hidden = try file(".keep", in: folder)
        let blocked = await operations.perform(.undo, cancellation: Cancellation())
        XCTAssertEqual(blocked.completed, 0)
        XCTAssertTrue(blocked.canUndo)
        XCTAssertTrue(FileManager.default.fileExists(atPath: hidden.path))

        try FileManager.default.removeItem(at: hidden)
        let trash = try FileManager.default.url(for: .trashDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        defer { try? FileManager.default.removeItem(at: trash.appendingPathComponent(name)) }
        let undo = await operations.perform(.undo, cancellation: Cancellation())
        XCTAssertEqual(undo.completed, 1, String(describing: undo.issues))
        XCTAssertFalse(undo.canUndo)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: trash.appendingPathComponent(name).path))
    }

    func testCaseOnlyRenameAndUndo() async throws {
        let original = try file("MixedCase")
        let operations = FileOperations(fileSystem: adapter)
        let renamed = await operations.perform(.action(.rename(original, name: "mixedcase")), cancellation: Cancellation())
        XCTAssertEqual(renamed.completed, 1, String(describing: renamed.issues))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: source.path), ["mixedcase"])
        let undo = await operations.perform(.undo, cancellation: Cancellation())
        XCTAssertEqual(undo.completed, 1)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: source.path), ["MixedCase"])
    }

    func testMoveUndoRetriesAfterCollision() async throws {
        let original = try file("report")
        let operations = FileOperations(fileSystem: adapter)
        let moved = await operations.perform(.action(.move([original], into: destination)), cancellation: Cancellation())
        XCTAssertEqual(moved.completed, 1)
        let conflict = try file("report", text: "new")
        let blocked = await operations.perform(.undo, cancellation: Cancellation())
        XCTAssertEqual(blocked.issues.count, 1)
        XCTAssertTrue(blocked.canUndo)
        XCTAssertEqual(try String(contentsOf: conflict, encoding: .utf8), "new")
        try FileManager.default.removeItem(at: conflict)
        let undone = await operations.perform(.undo, cancellation: Cancellation())
        XCTAssertEqual(undone.completed, 1)
        XCTAssertFalse(undone.canUndo)
        XCTAssertEqual(try String(contentsOf: original, encoding: .utf8), "test")
    }

    func testCancellationStopsBatchAndPreservesUndoForCompletedItems() async throws {
        let first = try file("first")
        let second = try file("second")
        let operations = FileOperations(fileSystem: adapter)
        let token = Cancellation()
        let report = await operations.perform(.action(.move([first, second], into: destination)), cancellation: token) { index, _, _ in
            if index == 2 { token.cancel() }
        }
        XCTAssertTrue(report.cancelled)
        XCTAssertEqual(report.completed, 1)
        XCTAssertTrue(report.canUndo)
        XCTAssertTrue(FileManager.default.fileExists(atPath: second.path))
        let undo = await operations.perform(.undo, cancellation: Cancellation())
        XCTAssertEqual(undo.completed, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.path))
    }

    func testTrashAndUndo() async throws {
        let original = try file("XFiles-test-" + UUID().uuidString)
        let operations = FileOperations(fileSystem: adapter)
        let trashed = await operations.perform(.action(.trash([original])), cancellation: Cancellation())
        XCTAssertEqual(trashed.completed, 1, String(describing: trashed.issues))
        XCTAssertFalse(FileManager.default.fileExists(atPath: original.path))
        let undo = await operations.perform(.undo, cancellation: Cancellation())
        XCTAssertEqual(undo.completed, 1, String(describing: undo.issues))
        XCTAssertEqual(try String(contentsOf: original, encoding: .utf8), "test")
    }
}
