import Foundation
import XCTest
import QuinncCore
@testable import QuinncMac

final class ZipFileSystemTests: XCTestCase {
    private let adapter = ZipFileSystem()
    private var root: URL!
    private var original: URL!
    private var zip: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        original = root.appendingPathComponent("contents", isDirectory: true)
        zip = root.appendingPathComponent("Sample.ZIP")
        let folder = original.appendingPathComponent("nested", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("sample".utf8).write(to: folder.appendingPathComponent("report.txt"))
        try Data("hidden".utf8).write(to: original.appendingPathComponent(".hidden"))
        // Exclude the explicit directory entry to exercise implicit ZIP folders.
        try createZip(zip, entries: ["nested/report.txt", ".hidden"])
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: root)
    }

    private func createZip(_ archive: URL, entries: [String], preserveLinks: Bool = false) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        process.currentDirectoryURL = original
        process.arguments = [preserveLinks ? "-qy" : "-q", archive.path] + entries
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
    }

    private func contents(_ directory: URL) throws -> Set<String> {
        Set(try adapter.list(directory, cancellation: Cancellation()).map(\.name))
    }

    func testZipIsBrowsableAndListingIsShallow() throws {
        let cancel = Cancellation()
        let files = try adapter.list(root, cancellation: cancel)
        let archive = try XCTUnwrap(files.first { $0.name == zip.lastPathComponent })
        XCTAssertTrue(archive.opensInPanel)
        XCTAssertFalse(archive.isVirtual)
        XCTAssertEqual(archive.kind, .archive)

        let members = try adapter.list(zip, cancellation: cancel)
        XCTAssertEqual(Set(members.map(\.name)), ["nested", ".hidden"])
        XCTAssertTrue(members.allSatisfy(\.isVirtual))
        XCTAssertTrue(try XCTUnwrap(members.first { $0.name == ".hidden" }).isHidden)
        let folder = try XCTUnwrap(members.first { $0.name == "nested" })
        XCTAssertTrue(folder.opensInPanel)
        let entries = try adapter.list(folder.url, cancellation: cancel)
        XCTAssertEqual(entries.map(\.name), ["report.txt"])
        XCTAssertEqual(entries.first?.size, 6)
    }

    func testExportCopyDeliversArchiveEntryWithoutReplacingReceiverFile() throws {
        let source = zip.appendingPathComponent("nested/report.txt")
        let target = root.appendingPathComponent("report.txt")
        let archiveBefore = try Data(contentsOf: zip)

        try FileOperations.exportCopy(source, to: target, using: adapter)
        let exported = try Data(contentsOf: target)
        XCTAssertEqual(exported, try adapter.readPreview(source, cancellation: Cancellation()))
        let receiverData = Data("receiver data".utf8)
        try receiverData.write(to: target)

        XCTAssertThrowsError(try FileOperations.exportCopy(source, to: target, using: adapter))
        XCTAssertEqual(try Data(contentsOf: target), receiverData)
        XCTAssertEqual(try Data(contentsOf: zip), archiveBefore)
    }

    func testCopyExtractsFolderAndCanRenameResultWithoutChangingArchive() throws {
        let before = try Data(contentsOf: zip)
        let folder = zip.appendingPathComponent("nested", isDirectory: true)
        let destination = root.appendingPathComponent("extracted", isDirectory: true)
        let id = try adapter.copy(folder, to: destination, cancellation: Cancellation())
        XCTAssertEqual(id, try adapter.identity(of: destination))
        XCTAssertEqual(try String(contentsOf: destination.appendingPathComponent("report.txt"), encoding: .utf8), "sample")
        XCTAssertThrowsError(try adapter.copy(folder, to: destination, cancellation: Cancellation()))
        XCTAssertEqual(try Data(contentsOf: zip), before)
    }

    func testOpeningExtractsOnlyTheRequestedFileAndCancellationIsHonored() throws {
        let member = zip.appendingPathComponent("nested/report.txt")
        let opened = try adapter.localURLForOpening(member, cancellation: Cancellation())
        defer { try? FileManager.default.removeItem(at: opened.deletingLastPathComponent()) }
        XCTAssertEqual(try String(contentsOf: opened, encoding: .utf8), "sample")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: opened.deletingLastPathComponent().path), ["report.txt"])
        let cancellation = Cancellation()
        cancellation.cancel()
        XCTAssertThrowsError(try adapter.list(zip, cancellation: cancellation)) { XCTAssertTrue($0 is CancellationError) }
    }

    func testCopyInRenameThenMoveAndUndoRestoreExactPreviousVersions() async throws {
        let before = try Data(contentsOf: zip)
        let operations = FileOperations(fileSystem: adapter)
        let input = original.appendingPathComponent(".hidden")
        let copy = zip.appendingPathComponent("added.txt")
        let added = await operations.perform(.action(.copyItem(input, to: copy)), cancellation: Cancellation())
        XCTAssertEqual(added.completed, 1, String(describing: added.issues))
        let versionOne = try Data(contentsOf: zip)

        let renamed = await operations.perform(.action(.rename(copy, name: "résumé.txt")), cancellation: Cancellation())
        XCTAssertEqual(renamed.completed, 1, String(describing: renamed.issues))
        XCTAssertTrue(try contents(zip).contains("résumé.txt"))
        let versionTwo = try Data(contentsOf: zip)

        let nested = zip.appendingPathComponent("nested", isDirectory: true)
        let moved = await operations.perform(
            .action(.moveItem(nested.appendingPathComponent("report.txt"), to: zip.appendingPathComponent("moved.txt"))),
            cancellation: Cancellation()
        )
        XCTAssertEqual(moved.completed, 1, String(describing: moved.issues))
        XCTAssertEqual(try contents(nested), [])
        XCTAssertTrue(try contents(zip).contains("moved.txt"))

        for version in [versionTwo, versionOne, before] {
            let undo = await operations.perform(.undo, cancellation: Cancellation())
            XCTAssertEqual(undo.completed, 1, String(describing: undo.issues))
            XCTAssertEqual(try Data(contentsOf: zip), version)
        }
    }

    func testMoveBetweenArchivesLeavesValidEmptyZipAndUndo() async throws {
        let second = root.appendingPathComponent("second.zip")
        try createZip(second, entries: [".hidden"])
        let originalZip = try Data(contentsOf: zip)
        let originalSecond = try Data(contentsOf: second)
        let source = second.appendingPathComponent(".hidden")
        let target = zip.appendingPathComponent("from-second.txt")
        let operations = FileOperations(fileSystem: adapter)

        let moved = await operations.perform(.action(.moveItem(source, to: target)), cancellation: Cancellation())
        XCTAssertEqual(moved.completed, 1, String(describing: moved.issues))
        XCTAssertEqual(try contents(second), [])
        XCTAssertTrue(try contents(zip).contains("from-second.txt"))

        let undo = await operations.perform(.undo, cancellation: Cancellation())
        XCTAssertEqual(undo.completed, 2, String(describing: undo.issues))
        XCTAssertEqual(try Data(contentsOf: zip), originalZip)
        XCTAssertEqual(try Data(contentsOf: second), originalSecond)
    }

    func testTrashZipMemberThenRestoreArchive() async throws {
        let operations = FileOperations(fileSystem: adapter)
        let name = "Quinnc-test-" + UUID().uuidString
        let input = original.appendingPathComponent(".hidden")
        let member = zip.appendingPathComponent(name)
        let added = await operations.perform(.action(.copyItem(input, to: member)), cancellation: Cancellation())
        XCTAssertEqual(added.completed, 1, String(describing: added.issues))
        let before = try Data(contentsOf: zip)

        let trash = try FileManager.default.url(for: .trashDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let extracted = trash.appendingPathComponent(name)
        defer { try? FileManager.default.removeItem(at: extracted) }
        let trashed = await operations.perform(.action(.trash([member])), cancellation: Cancellation())
        XCTAssertEqual(trashed.completed, 1, String(describing: trashed.issues))
        XCTAssertFalse(try contents(zip).contains(name))
        XCTAssertEqual(try String(contentsOf: extracted, encoding: .utf8), "hidden")

        let undo = await operations.perform(.undo, cancellation: Cancellation())
        XCTAssertEqual(undo.completed, 1, String(describing: undo.issues))
        XCTAssertEqual(try Data(contentsOf: zip), before)
        await operations.discardHistory()
    }

    func testMovingBetweenDiskAndZipCanBeUndone() async throws {
        let operations = FileOperations(fileSystem: adapter)
        let before = try Data(contentsOf: zip)
        let diskFile = root.appendingPathComponent("input.txt")
        try Data("from disk".utf8).write(to: diskFile)
        let inside = zip.appendingPathComponent("incoming.txt")
        let movedIn = await operations.perform(.action(.moveItem(diskFile, to: inside)), cancellation: Cancellation())
        XCTAssertEqual(movedIn.completed, 1, String(describing: movedIn.issues))
        XCTAssertFalse(FileManager.default.fileExists(atPath: diskFile.path))
        XCTAssertTrue(try contents(zip).contains(inside.lastPathComponent))

        let name = "Quinnc-test-" + UUID().uuidString
        let output = root.appendingPathComponent(name)
        let trash = try FileManager.default.url(for: .trashDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        defer { try? FileManager.default.removeItem(at: trash.appendingPathComponent(name)) }
        let movedOut = await operations.perform(.action(.moveItem(inside, to: output)), cancellation: Cancellation())
        XCTAssertEqual(movedOut.completed, 1, String(describing: movedOut.issues))
        XCTAssertFalse(try contents(zip).contains(inside.lastPathComponent))
        XCTAssertEqual(try String(contentsOf: output, encoding: .utf8), "from disk")

        let undoOut = await operations.perform(.undo, cancellation: Cancellation())
        XCTAssertEqual(undoOut.completed, 2, String(describing: undoOut.issues))
        XCTAssertTrue(try contents(zip).contains(inside.lastPathComponent))
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        let undoIn = await operations.perform(.undo, cancellation: Cancellation())
        XCTAssertEqual(undoIn.completed, 2, String(describing: undoIn.issues))
        XCTAssertEqual(try Data(contentsOf: zip), before)
        XCTAssertEqual(try String(contentsOf: diskFile, encoding: .utf8), "from disk")
    }

    func testUndoRefusesToReplaceAnExternallyReplacedArchive() async throws {
        let operations = FileOperations(fileSystem: adapter)
        let input = original.appendingPathComponent(".hidden")
        let added = await operations.perform(
            .action(.copyItem(input, to: zip.appendingPathComponent("incoming"))), cancellation: Cancellation()
        )
        XCTAssertEqual(added.completed, 1, String(describing: added.issues))
        let external = root.appendingPathComponent("external.zip")
        try createZip(external, entries: [".hidden"])
        let updated = try Data(contentsOf: external)
        try updated.write(to: zip, options: .atomic)

        let undo = await operations.perform(.undo, cancellation: Cancellation())
        XCTAssertEqual(undo.completed, 0)
        XCTAssertTrue(undo.canUndo)
        XCTAssertEqual(try Data(contentsOf: zip), updated)
        await operations.discardHistory()
    }

    func testConflictAndCancellationLeaveArchiveAndUndoHistoryUnchanged() async throws {
        let operations = FileOperations(fileSystem: adapter)
        let before = try Data(contentsOf: zip)
        let source = original.appendingPathComponent(".hidden")
        let conflict = zip.appendingPathComponent(".hidden")
        let occupied = await operations.perform(.action(.copyItem(source, to: conflict)), cancellation: Cancellation())
        XCTAssertEqual(occupied.completed, 0)
        XCTAssertEqual(occupied.issues.count, 1)
        XCTAssertFalse(occupied.canUndo)
        let token = Cancellation()
        let new = zip.appendingPathComponent("other")
        let cancelled = await operations.perform(.action(.copyItem(source, to: new)), cancellation: token) { _, _, _ in
            token.cancel()
        }
        XCTAssertTrue(cancelled.cancelled)
        XCTAssertFalse(cancelled.canUndo)
        XCTAssertEqual(try Data(contentsOf: zip), before)
    }

    func testPreviewReadsZipMemberAndRejectsOversizedUncompressedContent() throws {
        let archive = root.appendingPathComponent("preview.zip")
        let oversized = original.appendingPathComponent("compressed.txt")
        try Data(repeating: 65, count: FilePreview.maximumBytes + 1).write(to: oversized)
        try createZip(archive, entries: ["nested/report.txt", "compressed.txt"])
        let file = archive.appendingPathComponent("nested/report.txt")
        XCTAssertEqual(try adapter.readPreview(file, cancellation: Cancellation()), Data("sample".utf8))
        let member = archive.appendingPathComponent("compressed.txt")
        XCTAssertThrowsError(try adapter.readPreview(member, cancellation: Cancellation())) {
            XCTAssertEqual($0 as? PreviewProblem, .tooLarge)
        }
    }

    func testNewFolderInZipIsBrowsableAndUndoRestoresArchive() async throws {
        let operations = FileOperations(fileSystem: adapter)
        let before = try Data(contentsOf: zip)
        let parent = zip.appendingPathComponent("nested", isDirectory: true)
        let folder = parent.appendingPathComponent("New Folder", isDirectory: true)
        let request = OperationRequest.action(.createDirectory(in: parent, name: folder.lastPathComponent))
        let created = await operations.perform(request, cancellation: Cancellation())
        XCTAssertEqual(created.completed, 1, String(describing: created.issues))
        XCTAssertTrue(try contents(parent).contains(folder.lastPathComponent))
        XCTAssertEqual(try contents(folder), [])

        let conflict = await operations.perform(request, cancellation: Cancellation())
        XCTAssertEqual(conflict.completed, 0)
        XCTAssertTrue(conflict.canUndo)

        let undo = await operations.perform(.undo, cancellation: Cancellation())
        XCTAssertEqual(undo.completed, 1, String(describing: undo.issues))
        XCTAssertEqual(try Data(contentsOf: zip), before)
    }

    func testFolderUsageInZipCountsUncompressedBytesForTheRequestedFolder() throws {
        let folder = zip.appendingPathComponent("nested", isDirectory: true)
        var lastUpdate: FolderUsage?
        let usage = try adapter.folderUsage(at: folder, cancellation: Cancellation()) { lastUpdate = $0 }
        XCTAssertEqual(usage.bytes, 6)
        XCTAssertEqual(usage.itemsScanned, 1)
        XCTAssertEqual(usage.skippedItems, 0)
        XCTAssertEqual(lastUpdate?.bytes, 6)

        let missing = zip.appendingPathComponent("missing", isDirectory: true)
        XCTAssertThrowsError(try adapter.folderUsage(at: missing, cancellation: Cancellation()) { _ in
            XCTFail("A missing entry must not publish progress")
        })
    }

    func testZipFolderUsageReportsImplicitAndEmptyFolders() throws {
        let nested = original.appendingPathComponent("nested/deeper", isDirectory: true)
        let empty = original.appendingPathComponent("empty", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: false)
        try Data("abc".utf8).write(to: nested.appendingPathComponent("inner.txt"))
        try FileManager.default.createSymbolicLink(atPath: nested.appendingPathComponent("cycle").path,
                                                   withDestinationPath: "../..")
        let archive = root.appendingPathComponent("Folders.zip")
        try createZip(archive, entries: ["nested/deeper/inner.txt", "nested/deeper/cycle", ".hidden", "empty/",
                                         "nested/report.txt"], preserveLinks: true)

        let sizes = FolderSizeCache()
        var depths: [String: Int] = [:]
        let usage = try adapter.folderUsage(at: archive, cancellation: Cancellation(), folderLimit: sizes.capacity, completedFolder: { url, size, depth in
            sizes.record(size, at: url, depth: depth)
            depths[url.lastPathComponent] = depth
        }) { _ in }
        XCTAssertEqual(usage.regularFiles, 3)
        XCTAssertEqual(sizes.size(at: archive), 15)
        XCTAssertEqual(sizes.size(at: archive.appendingPathComponent("nested")), 9)
        XCTAssertEqual(sizes.size(at: archive.appendingPathComponent("nested/deeper")), 3)
        XCTAssertEqual(sizes.size(at: archive.appendingPathComponent("empty")), 0)
        XCTAssertEqual(depths, ["Folders.zip": 0, "nested": 1, "deeper": 2, "empty": 1])

        var limited: [String: Int64] = [:]
        _ = try adapter.folderUsage(at: archive, cancellation: Cancellation(), folderLimit: 3, completedFolder: { url, size, _ in
            limited[url.path] = size
        }) { _ in }
        XCTAssertEqual(limited, [archive.path: 15, archive.appendingPathComponent("nested").path: 9,
                                 archive.appendingPathComponent("empty").path: 0])
    }

    func testZipPathValidation() throws {
        XCTAssertEqual(try ZipReader.safePath("./nested/report.txt"), ["nested", "report.txt"])
        XCTAssertThrowsError(try ZipReader.safePath("/absolute"))
        XCTAssertThrowsError(try ZipReader.safePath("nested/../outside"))
        XCTAssertThrowsError(try ZipReader.safePath("nested\\file"))
    }

    func testReplaceWithinZipAndUndoRestoresOriginalArchive() async throws {
        let operations = FileOperations(fileSystem: adapter)
        let before = try Data(contentsOf: zip)
        let source = zip.appendingPathComponent(".hidden")
        let target = zip.appendingPathComponent("nested/report.txt")
        let report = await operations.perform(.action(.moveItem(source, to: target)),
                                              cancellation: Cancellation(), resolveConflict: { conflict in
            XCTAssertTrue(conflict.canReplace)
            return ConflictDecision(.replace)
        })
        XCTAssertEqual(report.completed, 1, String(describing: report.issues))
        XCTAssertEqual(try adapter.readPreview(target, cancellation: Cancellation()), Data("hidden".utf8))
        XCTAssertThrowsError(try adapter.readPreview(source, cancellation: Cancellation()))
        let undo = await operations.perform(.undo, cancellation: Cancellation())
        XCTAssertTrue(undo.issues.isEmpty)
        XCTAssertEqual(try Data(contentsOf: zip), before)
    }

    func testRecursiveFindInsideZipIncludesImplicitDirectories() throws {
        var paths: [String] = []
        _ = try adapter.find(at: zip, mask: FileNameMask("n*", wholeName: true),
                             limit: 10, cancellation: Cancellation()) { _, path in paths.append(path) }
        XCTAssertEqual(paths, ["nested"])

        let folder = zip.appendingPathComponent("nested", isDirectory: true)
        paths = []
        _ = try adapter.find(at: folder, mask: FileNameMask("*.txt", wholeName: true),
                             limit: 10, cancellation: Cancellation()) { _, path in paths.append(path) }
        XCTAssertEqual(paths, ["report.txt"])
    }

    func testFailedReplacementRestoresDisplacedArchiveEntry() async throws {
        let operations = FileOperations(fileSystem: adapter)
        let before = try Data(contentsOf: zip)
        let source = original.appendingPathComponent("source.txt")
        try Data("new".utf8).write(to: source)
        let target = zip.appendingPathComponent("nested/report.txt")
        let report = await operations.perform(.action(.copyItem(source, to: target)),
                                              cancellation: Cancellation(), resolveConflict: { conflict in
            XCTAssertTrue(conflict.canReplace)
            do { try FileManager.default.removeItem(at: source) }
            catch { XCTFail(error.localizedDescription) }
            return ConflictDecision(.replace)
        })
        XCTAssertEqual(report.completed, 0)
        XCTAssertEqual(report.issues.count, 1)
        XCTAssertFalse(report.canUndo)
        XCTAssertEqual(try Data(contentsOf: zip), before)
    }
}
