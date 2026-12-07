import CZipArchive
import Darwin
import Foundation
import QuinncCore

/// Routes virtual paths below a physical ZIP file. A ZIP at its own path remains
/// a normal file for copy, rename, move and Trash.
public struct ZipFileSystem: FileSystem {
    private let disk = MacFileSystem()

    public init() {}

    public func list(_ directory: URL, cancellation: Cancellation) throws -> [FileEntry] {
        try cancellation.check()
        guard let location = ZipLocation(directory, includeSelf: true) else {
            return try disk.list(directory, cancellation: cancellation)
        }

        var children: [String: ZipReader.Entry] = [:]
        var found = location.path.isEmpty
        try ZipReader(url: location.archive).visit(cancellation: cancellation) { entry, _, _ in
            guard entry.path.starts(with: location.path) else { return }
            if entry.path.count == location.path.count {
                guard entry.kind == .directory else { throw ZipProblem.notDirectory }
                found = true
                return
            }
            found = true
            let name = entry.path[location.path.count]
            if entry.path.count == location.path.count + 1 {
                if let previous = children[name], previous.kind == .directory, entry.kind != .directory {
                    throw ZipProblem.unsafePath
                }
                children[name] = entry
            } else if let previous = children[name] {
                guard previous.kind == .directory else { throw ZipProblem.unsafePath }
            } else {
                children[name] = ZipReader.Entry(path: [], kind: .directory, size: nil, modified: nil, encrypted: false)
            }
        }
        guard found else { throw ZipProblem.missingItem }

        return children.map { name, entry in
            let url = directory.appendingPathComponent(name, isDirectory: entry.kind == .directory)
            let kind: FileKind
            switch entry.kind {
            case .directory: kind = .folder
            case .link: kind = .symbolicLink
            case .file: kind = MacFileSystem.classifyExtension(url.pathExtension.lowercased())
            case .unsupported: kind = .other
            }
            return FileEntry(url: url, kind: kind, isHidden: name.hasPrefix("."), size: entry.size,
                             modified: entry.modified, isVirtual: true)
        }
    }

    public func folderUsage(
        at directory: URL, cancellation: Cancellation, folderLimit: Int,
        completedFolder: @escaping (URL, Int64, Int) -> Void, progress: @escaping (FolderUsage) -> Void
    ) throws -> FolderUsage {
        try cancellation.check()
        guard let location = ZipLocation(directory, includeSelf: true) else {
            return try disk.folderUsage(
                at: directory, cancellation: cancellation, folderLimit: folderLimit,
                completedFolder: completedFolder, progress: progress
            )
        }

        var usage = FolderUsage()
        var found = location.path.isEmpty
        // ZIP entries can arrive out of order. Keep accumulating known paths until the scan ends.
        var folders: [String: FolderUsage] = [:]
        var pathsByDepth: [Int: [String]] = [:]
        var deepest = 0
        try ZipReader(url: location.archive).visit(cancellation: cancellation) { entry, _, _ in
            guard entry.path.starts(with: location.path) else { return }
            found = true
            if entry.path == location.path {
                guard entry.kind == .directory else { throw ZipProblem.notDirectory }
                return
            }
            if entry.kind == .file {
                usage.recordFile(bytes: entry.size)
            } else {
                usage.recordItem()
            }
            if folderLimit > 1 {
                let relative = entry.path.dropFirst(location.path.count)
                let folderComponents = entry.kind == .directory ? relative : relative.dropLast()
                var path = ""
                for (offset, component) in folderComponents.enumerated() {
                    try cancellation.check()
                    if !path.isEmpty { path += "/" }
                    path += component
                    let depth = offset + 1
                    let existing = folders[path]
                    if existing == nil {
                        if folders.count == folderLimit - 1 {
                            // Never readmit an evicted path. Its earlier file sizes have been discarded.
                            guard depth < deepest else { break }
                            if let last = pathsByDepth[deepest]?.popLast() { folders.removeValue(forKey: last) }
                            if pathsByDepth[deepest]?.isEmpty == true {
                                pathsByDepth.removeValue(forKey: deepest)
                                deepest = pathsByDepth.keys.max() ?? 0
                            }
                        }
                        pathsByDepth[depth, default: []].append(path)
                        deepest = max(deepest, depth)
                    }
                    var folder = existing ?? FolderUsage()
                    if entry.kind == .file {
                        folder.recordFile(bytes: entry.size)
                    }
                    folders[path] = folder
                }
            }
            progress(usage)
        }
        try cancellation.check()
        guard found else { throw ZipProblem.missingItem }
        for depth in pathsByDepth.keys.sorted(by: >) {
            for path in pathsByDepth[depth, default: []] {
                try cancellation.check()
                if let folder = folders[path], folder.skippedItems == 0 {
                    completedFolder(directory.appendingPathComponent(path, isDirectory: true), folder.bytes, depth)
                }
            }
        }
        try cancellation.check()
        if folderLimit > 0, usage.skippedItems == 0 { completedFolder(directory, usage.bytes, 0) }
        return usage
    }

    public func readPreview(_ url: URL, cancellation: Cancellation) throws -> Data {
        try cancellation.check()
        guard let location = ZipLocation(url) else { return try disk.readPreview(url, cancellation: cancellation) }

        var bytes: Data?
        try ZipReader(url: location.archive).visit(cancellation: cancellation, stoppingAfter: location.path) { entry, reader, _ in
            guard entry.path == location.path else { return }
            guard entry.kind == .file else { throw PreviewProblem.notRegularFile }
            if entry.encrypted { throw ZipProblem.encrypted }
            bytes = try FilePreview.read(declaredSize: entry.size, cancellation: cancellation) { buffer in
                let count = archive_read_data(reader, buffer.baseAddress, buffer.count)
                guard count >= 0 else { throw ZipProblem.unreadable }
                return count
            }
        }
        guard let bytes else { throw ZipProblem.missingItem }
        return bytes
    }

    public func find(
        at directory: URL, mask: FileNameMask, limit: Int, cancellation: Cancellation, onMatch: (URL, String) -> Void
    ) throws -> FileSearchReport {
        try cancellation.check()
        guard let location = ZipLocation(directory, includeSelf: true) else {
            return try disk.find(at: directory, mask: mask, limit: limit, cancellation: cancellation, onMatch: onMatch)
        }
        enum SearchFinished: Error { case limit }
        guard limit > 0 else { return FileSearchReport(limitReached: true) }
        var found = location.path.isEmpty
        var matches: Set<String> = []
        do {
            try ZipReader(url: location.archive).visit(cancellation: cancellation) { entry, _, _ in
                guard entry.path.starts(with: location.path) else { return }
                found = true
                let relative = entry.path.dropFirst(location.path.count)
                if relative.isEmpty {
                    guard entry.kind == .directory else { throw ZipProblem.notDirectory }
                    return
                }
                var path = ""
                for (offset, component) in relative.enumerated() {
                    try cancellation.check()
                    if !path.isEmpty { path += "/" }
                    path += component
                    guard mask.matches(component), matches.insert(path).inserted else { continue }
                    let isDirectory = offset < relative.count - 1 || entry.kind == .directory
                    onMatch(directory.appendingPathComponent(path, isDirectory: isDirectory), path)
                    if matches.count == limit { throw SearchFinished.limit }
                }
            }
        } catch SearchFinished.limit {
            return FileSearchReport(limitReached: true)
        }
        guard found else { throw ZipProblem.missingItem }
        return FileSearchReport()
    }

    public func identity(of url: URL) throws -> FileIdentity {
        guard ZipLocation(url) == nil else { throw ZipProblem.writeFailed }
        return try disk.identity(of: url)
    }

    public func createDirectory(at url: URL) throws -> FileIdentity {
        guard ZipLocation(url) == nil else { throw ZipProblem.writeFailed }
        return try disk.createDirectory(at: url)
    }

    public func copy(_ source: URL, to destination: URL, cancellation: Cancellation) throws -> FileIdentity {
        try cancellation.check()
        guard ZipLocation(destination) == nil else { throw ZipProblem.writeFailed }
        guard let location = ZipLocation(source) else {
            return try disk.copy(source, to: destination, cancellation: cancellation)
        }
        let workspace = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let item = try extract(location, into: workspace, cancellation: cancellation)
        return try disk.copy(item, to: destination, cancellation: cancellation)
    }

    public func relocate(_ source: URL, to destination: URL) throws {
        guard ZipLocation(source) == nil, ZipLocation(destination) == nil else { throw ZipProblem.writeFailed }
        try disk.relocate(source, to: destination)
    }

    public func trash(_ source: URL) throws -> URL {
        guard ZipLocation(source) == nil else { throw ZipProblem.writeFailed }
        return try disk.trash(source)
    }

    public func localURLForOpening(_ url: URL, cancellation: Cancellation) throws -> URL {
        try cancellation.check()
        guard let location = ZipLocation(url) else { return url }
        let workspace = try makeWorkspace()
        do {
            let item = try extract(location, into: workspace, cancellation: cancellation)
            try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: item.path)
            return item
        } catch {
            try? FileManager.default.removeItem(at: workspace)
            throw error
        }
    }

    public func performSpecialMutation(
        _ mutation: FileMutation, cancellation: Cancellation, recordUndo: (FileUndo) -> Void
    ) throws -> Bool {
        switch mutation {
        case let .copy(source, to: destination):
            guard let target = ZipLocation(destination) else { return false }
            let origin = ZipLocation(source)
            let revision = try insert(
                source, origin: origin, into: target, removingSource: false, cancellation: cancellation
            )
            recordUndo(revision.asUndo)
        case let .move(source, to: destination):
            let origin = ZipLocation(source)
            let target = ZipLocation(destination)
            if let origin, let target, origin.isSameArchive(as: target) {
                let revision = try insert(
                    source, origin: origin, into: target, removingSource: true, cancellation: cancellation
                )
                recordUndo(revision.asUndo)
                return true
            }
            let sourceStamp = try origin.map { try ZipRevision.Stamp($0.archive) }
            if let target {
                let originalDiskIdentity = try origin == nil ? disk.identity(of: source) : nil
                let revision = try insert(
                    source, origin: origin, into: target, removingSource: false, cancellation: cancellation
                )
                recordUndo(revision.asUndo)
                try cancellation.check()
                if let originalDiskIdentity {
                    guard try disk.identity(of: source) == originalDiskIdentity else { throw FileProblem.changed }
                    let trashed = try disk.trash(source)
                    recordUndo(FileUndo(source: trashed) { [disk] token in
                        try token.check()
                        guard try disk.identity(of: trashed) == originalDiskIdentity else { throw FileProblem.changed }
                        try disk.relocate(trashed, to: source)
                    })
                    return true
                }
            } else if origin != nil {
                let copied = try copy(source, to: destination, cancellation: cancellation)
                recordUndo(FileUndo(source: destination) { [disk] token in
                    try token.check()
                    guard try disk.identity(of: destination) == copied else { throw FileProblem.changed }
                    _ = try disk.trash(destination)
                })
            }
            guard let origin else { return false }
            let revision = try remove(origin, expecting: sourceStamp, cancellation: cancellation)
            recordUndo(revision.asUndo)
        case let .createDirectory(directory):
            guard let target = ZipLocation(directory) else { return false }
            let revision = try ZipRevision.replace(target.archive, cancellation: cancellation) { writer in
                let reader = ZipReader(url: target.archive)
                let catalog = try ZipCatalog(reader: reader, cancellation: cancellation)
                try catalog.validateDestination(target.path)
                try transferRecords(reader, skipping: nil, to: writer, cancellation: cancellation)
                try writer.appendDirectory(at: target.path, modified: Date())
            }
            recordUndo(revision.asUndo)
        case let .trash(source):
            guard let origin = ZipLocation(source) else { return false }
            let startingStamp = try ZipRevision.Stamp(origin.archive)
            let workspace = try makeWorkspace()
            defer { try? FileManager.default.removeItem(at: workspace) }
            let extracted = try extract(origin, into: workspace, cancellation: cancellation)
            var trashed: URL?
            do {
                let revision = try remove(origin, expecting: startingStamp, cancellation: cancellation) {
                    trashed = try disk.trash(extracted)
                }
                recordUndo(revision.asUndo)
            } catch {
                if let trashed { try? disk.relocate(trashed, to: extracted) }
                throw error
            }
        }
        return true
    }

    public func isDestinationConflict(_ error: Error, at destination: URL) -> Bool {
        if case .destinationExists? = error as? ZipProblem { return true }
        return disk.isDestinationConflict(error, at: destination)
    }

    public func replacement(at destination: URL, preserving source: URL) throws -> FileReplacement? {
        let origin = ZipLocation(source)
        guard let target = ZipLocation(destination) else {
            return try disk.replacement(at: destination, preserving: origin?.archive ?? source)
        }
        if let origin, origin.isSameArchive(as: target),
           origin.path.starts(with: target.path) || target.path.starts(with: origin.path) { return nil }
        let version = try ZipRevision.Stamp(target.archive)
        return FileReplacement { cancellation, recordUndo in
            let revision = try remove(target, expecting: version, cancellation: cancellation)
            recordUndo(revision.asUndo)
        }
    }

    private func insert(
        _ source: URL, origin: ZipLocation?, into target: ZipLocation, removingSource: Bool, cancellation: Cancellation
    ) throws -> ZipRevision {
        let sameArchive = origin?.isSameArchive(as: target) == true
        if let origin, sameArchive {
            if origin.path == target.path { throw FileProblem.sameLocation }
            if target.path.starts(with: origin.path) { throw FileProblem.recursiveDestination }
        }
        if origin == nil { try validateDiskSource(source, target: target, cancellation: cancellation) }
        return try ZipRevision.replace(target.archive, cancellation: cancellation) { writer in
            let targetReader = ZipReader(url: target.archive)
            let targetCatalog = try ZipCatalog(reader: targetReader, cancellation: cancellation)
            try targetCatalog.validateDestination(target.path)

            if let origin {
                let sourceReader = sameArchive ? targetReader : ZipReader(url: origin.archive)
                let sourceCatalog = sameArchive ? targetCatalog : try ZipCatalog(reader: sourceReader, cancellation: cancellation)
                let folder = try sourceCatalog.kind(at: origin.path) == .directory
                if removingSource { try targetCatalog.preserveParents(of: origin.path, in: writer) }
                try transferRecords(
                    targetReader, skipping: removingSource ? origin.path : nil, to: writer, cancellation: cancellation
                )
                // Keep an explicit entry for an implicitly represented folder.
                if folder, !sourceCatalog.hasExplicitEntry(at: origin.path) {
                    try writer.appendDirectory(at: target.path)
                }
                var found = false
                try sourceReader.visit(cancellation: cancellation) { entry, reader, header in
                    guard entry.path.starts(with: origin.path) else { return }
                    found = true
                    try writer.append(entry, header: header, from: reader,
                                      as: target.path + entry.path.dropFirst(origin.path.count))
                }
                guard found else { throw ZipProblem.missingItem }
            } else {
                try transferRecords(targetReader, skipping: nil, to: writer, cancellation: cancellation)
                try writer.appendDiskTree(at: source, as: target.path)
            }
        }
    }

    private func remove(
        _ location: ZipLocation, expecting stamp: ZipRevision.Stamp?, cancellation: Cancellation,
        beforeCommit: () throws -> Void = {}
    ) throws -> ZipRevision {
        try ZipRevision.replace(location.archive, cancellation: cancellation, expecting: stamp, build: { writer in
            let reader = ZipReader(url: location.archive)
            let index = try ZipCatalog(reader: reader, cancellation: cancellation)
            _ = try index.kind(at: location.path)
            try index.preserveParents(of: location.path, in: writer)
            try transferRecords(reader, skipping: location.path, to: writer, cancellation: cancellation)
        }, beforeCommit: beforeCommit)
    }

    private func transferRecords(
        _ input: ZipReader, skipping prefix: [String]?, to writer: ZipWriter, cancellation: Cancellation
    ) throws {
        try input.visit(cancellation: cancellation) { entry, reader, header in
            if let prefix, entry.path.starts(with: prefix) { return }
            try writer.append(entry, header: header, from: reader, as: entry.path)
        }
    }

    private func validateDiskSource(_ source: URL, target: ZipLocation, cancellation: Cancellation) throws {
        let original = try disk.identity(of: source)
        var ancestor = target.archive.resolvingSymlinksInPath()
        while true {
            try cancellation.check()
            if try disk.identity(of: ancestor) == original { throw FileProblem.recursiveDestination }
            if ancestor.path == "/" { break }
            let parent = ancestor.deletingLastPathComponent()
            if parent.path.isEmpty || parent.path == ancestor.path { break }
            ancestor = parent
        }
    }

    private func makeWorkspace() throws -> URL {
        let workspace = FileManager.default.temporaryDirectory.appendingPathComponent(
            "Quinnc-ZIP-" + UUID().uuidString, isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: workspace, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
        )
        return workspace
    }

    private func extract(_ location: ZipLocation, into workspace: URL, cancellation: Cancellation) throws -> URL {
        guard let name = location.path.last else { throw ZipProblem.missingItem }
        let destination = workspace.appendingPathComponent(name)
        var found = false
        var directoryDates: [(URL, Date)] = []
        var buffer = [UInt8](repeating: 0, count: 128 * 1024)
        try ZipReader(url: location.archive).visit(cancellation: cancellation) { entry, reader, _ in
            guard entry.path.starts(with: location.path) else { return }
            found = true
            if entry.encrypted { throw ZipProblem.encrypted }
            let path = entry.path.dropFirst(location.path.count).reduce(destination) { url, part in
                url.appendingPathComponent(part)
            }
            switch entry.kind {
            case .directory:
                try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
                if let date = entry.modified { directoryDates.append((path, date)) }
            case .file:
                try FileManager.default.createDirectory(
                    at: path.deletingLastPathComponent(), withIntermediateDirectories: true
                )
                try writeEntry(reader, to: path, buffer: &buffer, cancellation: cancellation)
                if let date = entry.modified {
                    try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: path.path)
                }
            case .link, .unsupported:
                throw ZipProblem.unsupportedItem
            }
        }
        guard found else { throw ZipProblem.missingItem }
        for (path, date) in directoryDates.sorted(by: { $0.0.path.count > $1.0.path.count }) {
            try cancellation.check()
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: path.path)
        }
        try cancellation.check()
        return destination
    }

    private func writeEntry(
        _ reader: OpaquePointer, to file: URL, buffer: inout [UInt8], cancellation: Cancellation
    ) throws {
        let descriptor = file.withUnsafeFileSystemRepresentation { path in
            open(path!, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        }
        if descriptor < 0 {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSFilePathErrorKey: file.path])
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        while true {
            try cancellation.check()
            let count = buffer.withUnsafeMutableBytes { archive_read_data(reader, $0.baseAddress, $0.count) }
            guard count >= 0 else { throw ZipProblem.unreadable }
            if count == 0 { break }
            try handle.write(contentsOf: Data(buffer.prefix(count)))
        }
        try handle.close()
    }
}

private struct ZipLocation {
    let archive: URL
    let path: [String]

    func isSameArchive(as other: ZipLocation) -> Bool {
        archive.resolvingSymlinksInPath().path == other.archive.resolvingSymlinksInPath().path
    }

    init?(_ url: URL, includeSelf: Bool = false) {
        let components = url.standardizedFileURL.pathComponents
        let candidateCount = includeSelf ? components.count : max(0, components.count - 1)
        for index in (0..<candidateCount).reversed() where components[index].lowercased().hasSuffix(".zip") {
            let candidate = URL(fileURLWithPath: NSString.path(withComponents: Array(components.prefix(index + 1))),
                                isDirectory: false)
            var info = stat()
            let result = candidate.withUnsafeFileSystemRepresentation { lstat($0!, &info) }
            if result == 0, info.st_mode & S_IFMT == S_IFREG {
                archive = candidate
                path = Array(components.dropFirst(index + 1))
                return
            }
        }
        return nil
    }
}

private struct ZipCatalog {
    private var kinds: [[String]: ZipReader.Kind] = [ []: .directory ]
    private var explicit: Set<[String]> = []

    init(reader: ZipReader, cancellation: Cancellation) throws {
        try reader.visit(cancellation: cancellation) { entry, _, _ in
            guard explicit.insert(entry.path).inserted else { throw ZipProblem.unsafePath }
            if let existing = kinds[entry.path], existing != entry.kind { throw ZipProblem.unsafePath }
            kinds[entry.path] = entry.kind
            var parent = Array(entry.path.dropLast())
            while !parent.isEmpty {
                try cancellation.check()
                if let kind = kinds[parent] {
                    guard kind == .directory else { throw ZipProblem.unsafePath }
                    break
                }
                kinds[parent] = .directory
                parent.removeLast()
            }
        }
    }

    func kind(at path: [String]) throws -> ZipReader.Kind {
        guard let kind = kinds[path] else { throw ZipProblem.missingItem }
        return kind
    }

    func hasExplicitEntry(at path: [String]) -> Bool { explicit.contains(path) }

    func preserveParents(of path: [String], in writer: ZipWriter) throws {
        for depth in 1..<path.count {
            let parent = Array(path.prefix(depth))
            if !hasExplicitEntry(at: parent) { try writer.appendDirectory(at: parent) }
        }
    }

    func validateDestination(_ path: [String]) throws {
        guard !path.isEmpty else { throw ZipProblem.unsafePath }
        if kinds[path] != nil { throw ZipProblem.destinationExists }
        guard try kind(at: Array(path.dropLast())) == .directory else { throw ZipProblem.notDirectory }
    }
}

private extension ZipRevision {
    var asUndo: FileUndo {
        FileUndo(source: archive) { [self] cancellation in try undo(cancellation: cancellation) }
    }
}
