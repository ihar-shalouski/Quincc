import Darwin
import Foundation
import UniformTypeIdentifiers
import QuinncCore

public struct MacFileSystem: FileSystem {
    private static let keys: Set<URLResourceKey> = [
        .isDirectoryKey, .isSymbolicLinkKey, .isHiddenKey, .isPackageKey,
        .fileSizeKey, .contentModificationDateKey
    ]

    public init() {}

    public func list(_ directory: URL, cancellation: Cancellation) throws -> [FileEntry] {
        try cancellation.check()
        var enumerationError: Error?
        guard let items = FileManager.default.enumerator(
            at: directory, includingPropertiesForKeys: Array(Self.keys),
            options: [.skipsSubdirectoryDescendants],
            errorHandler: { _, error in enumerationError = error; return false }
        ) else {
            throw fileError(CocoaError(.fileReadUnknown), at: directory, fallback: "file.readFolder")
        }
        var result: [FileEntry] = []
        var types: [String: FileKind] = [:]
        for case let url as URL in items {
            try cancellation.check()
            let entry = autoreleasepool {
                let values = try? url.resourceValues(forKeys: Self.keys)
                let kind = classify(url, values: values, types: &types)
                return FileEntry(
                    url: url, kind: kind,
                    isHidden: values?.isHidden == true || url.lastPathComponent.hasPrefix("."),
                    size: kind == .folder || values?.isDirectory == true ? nil : values?.fileSize.map(Int64.init),
                    modified: values?.contentModificationDate,
                    opensInPanel: values?.isDirectory == true || (kind == .archive && url.pathExtension.lowercased() == "zip")
                )
            }
            result.append(entry)
        }
        try cancellation.check()
        if let enumerationError { throw fileError(enumerationError, at: directory, fallback: "file.readFolder") }
        return result
    }

    public func folderUsage(
        at directory: URL, cancellation: Cancellation, folderLimit: Int,
        completedFolder: @escaping (URL, Int64, Int) -> Void, progress: @escaping (FolderUsage) -> Void
    ) throws -> FolderUsage {
        try cancellation.check()
        let root = URL(fileURLWithPath: directory.path, isDirectory: false)
        let rootInfo = try status(of: root)
        guard rootInfo.st_mode & S_IFMT == S_IFDIR else { throw posix(ENOTDIR, at: root) }
        let canonicalRoot = directory.resolvingSymlinksInPath().path

        var usage = FolderUsage()
        var rootError: Error?
        var ancestors: Set<ScanIdentity> = [ScanIdentity(rootInfo)]
        var lastHardLink: [ScanIdentity: Int] = [:]
        // The depth-first enumerator leaves a folder when it returns to its depth or higher.
        var folders: [ScannedFolder] = []
        func finishFolder() {
            let folder = folders.removeLast()
            ancestors.remove(folder.identity)
            if folderLimit > 0, usage.skippedItems == folder.start.skippedItems,
               let additionalBytes = folder.additionalBytes {
                let (size, overflow) = (usage.bytes - folder.start.bytes).addingReportingOverflow(additionalBytes)
                if !overflow { completedFolder(folder.url, size, folder.depth) }
            }
        }
        guard let items = FileManager.default.enumerator(
            at: directory, includingPropertiesForKeys: nil, options: [],
            errorHandler: { url, error in
                if cancellation.isCancelled { return false }
                if url.path == canonicalRoot || url.path == root.path {
                    rootError = error
                    return false
                }
                let failedPath = url.path
                while let folder = folders.last {
                    let folderPath = folder.url.path
                    if failedPath == folderPath || failedPath.hasPrefix(folderPath + "/") { break }
                    finishFolder()
                }
                usage.recordSkippedItem()
                progress(usage)
                return true
            }
        ) else {
            throw fileError(CocoaError(.fileReadUnknown), at: directory, fallback: "file.readFolder")
        }

        while try autoreleasepool(invoking: {
            try cancellation.check()
            guard let url = items.nextObject() as? URL else { return false }
            try cancellation.check()
            while let folder = folders.last, folder.depth >= items.level {
                finishFolder()
            }
            let itemURL = URL(fileURLWithPath: url.path, isDirectory: false)
            if let info = try? status(of: itemURL) {
                let type = info.st_mode & S_IFMT
                switch type {
                case S_IFDIR:
                    let identity = ScanIdentity(info)
                    let mountedVolume = (try? url.resourceValues(forKeys: [.isVolumeKey]).isVolume) == true
                    if !mountedVolume, ancestors.insert(identity).inserted {
                        folders.append(ScannedFolder(url: url, depth: items.level, start: usage, identity: identity))
                    } else {
                        items.skipDescendants()
                    }
                    usage.recordItem()
                case S_IFREG:
                    if info.st_nlink > 1, info.st_size >= 0,
                       let previous = lastHardLink.updateValue(usage.itemsScanned, forKey: ScanIdentity(info)) {
                        // A subtree still counts the first link it contains, even if the root saw one earlier.
                        if folderLimit > 0 {
                            for index in folders.indices.reversed() {
                                guard previous < folders[index].start.itemsScanned else { break }
                                if let additionalBytes = folders[index].additionalBytes {
                                    let (total, overflow) = additionalBytes.addingReportingOverflow(info.st_size)
                                    folders[index].additionalBytes = overflow ? nil : total
                                }
                            }
                        }
                        usage.recordItem()
                    } else {
                        usage.recordFile(bytes: info.st_size)
                    }
                default:
                    if type == S_IFLNK || url.hasDirectoryPath { items.skipDescendants() }
                    usage.recordItem()
                }
            } else {
                items.skipDescendants()
                usage.recordSkippedItem()
            }
            progress(usage)
            return true
        }) {}
        try cancellation.check()
        if let rootError { throw fileError(rootError, at: directory, fallback: "file.readFolder") }
        while !folders.isEmpty {
            finishFolder()
        }
        if folderLimit > 0, usage.skippedItems == 0 { completedFolder(directory, usage.bytes, 0) }
        return usage
    }

    public func find(
        at directory: URL, mask: FileNameMask, limit: Int, cancellation: Cancellation, onMatch: (URL, String) -> Void
    ) throws -> FileSearchReport {
        try cancellation.check()
        let root = directory.resolvingSymlinksInPath()
        let rootInfo = try status(of: root)
        guard rootInfo.st_mode & S_IFMT == S_IFDIR else { throw posix(ENOTDIR, at: directory) }
        var scannedAncestors = [ScanIdentity(rootInfo)]
        var seen = Set(scannedAncestors)
        var rootError: Error?
        var skipped = 0
        var matches = 0
        guard let items = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: nil, options: [],
            errorHandler: { url, error in
                if cancellation.isCancelled { return false }
                if url.resolvingSymlinksInPath().path == root.path { rootError = error; return false }
                skipped += 1
                return true
            }
        ) else { throw fileError(CocoaError(.fileReadUnknown), at: directory, fallback: "file.readFolder") }
        while try autoreleasepool(invoking: {
            try cancellation.check()
            guard matches < limit, let url = items.nextObject() as? URL else { return false }
            try cancellation.check()
            let depth = items.level
            while scannedAncestors.count > depth { seen.remove(scannedAncestors.removeLast()) }
            if url.hasDirectoryPath {
                let info = try? status(of: URL(fileURLWithPath: url.path, isDirectory: false))
                if let info, info.st_mode & S_IFMT == S_IFDIR,
                   (try? url.resourceValues(forKeys: [.isVolumeKey]).isVolume) != true,
                   seen.insert(ScanIdentity(info)).inserted {
                    scannedAncestors.append(ScanIdentity(info))
                } else {
                    if info == nil { skipped += 1 }
                    items.skipDescendants()
                }
            }
            if mask.matches(url.lastPathComponent) {
                let relative = url.path.split(separator: "/").suffix(depth).joined(separator: "/")
                onMatch(url, relative)
                matches += 1
            }
            return true
        }) {}
        try cancellation.check()
        if let rootError { throw fileError(rootError, at: directory, fallback: "file.readFolder") }
        return FileSearchReport(skipped: skipped, limitReached: matches >= limit)
    }

    private struct ScanIdentity: Hashable {
        let device: dev_t
        let inode: ino_t

        init(_ info: stat) {
            device = info.st_dev
            inode = info.st_ino
        }
    }

    private struct ScannedFolder {
        let url: URL
        let depth: Int
        let start: FolderUsage
        let identity: ScanIdentity
        var additionalBytes: Int64? = 0
    }

    public func readPreview(_ url: URL, cancellation: Cancellation) throws -> Data {
        try cancellation.check()
        let target = url.resolvingSymlinksInPath()
        let item = try status(of: target)
        guard item.st_mode & S_IFMT == S_IFREG else { throw PreviewProblem.notRegularFile }
        if item.st_size > FilePreview.maximumBytes { throw PreviewProblem.tooLarge }

        let descriptor = target.withUnsafeFileSystemRepresentation {
            Darwin.open($0!, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        }
        guard descriptor >= 0 else { throw posix(errno, at: target) }
        defer { Darwin.close(descriptor) }

        var opened = stat()
        guard fstat(descriptor, &opened) == 0 else { throw posix(errno, at: target) }
        guard opened.st_mode & S_IFMT == S_IFREG else { throw PreviewProblem.notRegularFile }
        guard item.st_dev == opened.st_dev, item.st_ino == opened.st_ino else { throw FileProblem.changed }

        return try FilePreview.read(declaredSize: opened.st_size, cancellation: cancellation) { buffer in
            while true {
                try cancellation.check()
                let count = Darwin.read(descriptor, buffer.baseAddress, buffer.count)
                if count >= 0 { return count }
                let failure = errno
                if failure != EINTR { throw posix(failure, at: target) }
            }
        }
    }

    public func identity(of url: URL) throws -> FileIdentity {
        Self.identity(try status(of: url))
    }

    private static func identity(_ info: stat) -> FileIdentity {
        FileIdentity(
            volume: UInt64(UInt32(bitPattern: info.st_dev)), item: info.st_ino,
            generation: UInt64(bitPattern: Int64(info.st_birthtimespec.tv_sec)) &*
                1_000_000_000 &+ UInt64(info.st_birthtimespec.tv_nsec)
        )
    }

    public func createDirectory(at url: URL) throws -> FileIdentity {
        let result = url.withUnsafeFileSystemRepresentation { mkdir($0!, 0o777) }
        guard result == 0 else { throw posix(errno, at: url) }
        return try identity(of: url)
    }

    public func copy(_ source: URL, to destination: URL, cancellation: Cancellation) throws -> FileIdentity {
        try cancellation.check()
        let parent = destination.deletingLastPathComponent()
        let info = try status(of: source)
        if info.st_mode & S_IFMT == S_IFDIR {
            // Compare filesystem identities, including through symlinks and case-insensitive paths.
            let original = try identity(of: source)
            var ancestor = parent.resolvingSymlinksInPath()
            while true {
                if try identity(of: ancestor) == original { throw FileProblem.recursiveDestination }
                let next = ancestor.deletingLastPathComponent()
                if ancestor.path == "/" || next.path == ancestor.path || next.path.isEmpty { break }
                ancestor = next
            }
        }
        var existing = stat()
        let occupied = destination.withUnsafeFileSystemRepresentation { lstat($0!, &existing) }
        if occupied == 0 { throw posix(EEXIST, at: destination) }
        let lookupError = errno
        if lookupError != ENOENT { throw posix(lookupError, at: destination) }

        let staging = parent.appendingPathComponent(".quinnc-" + UUID().uuidString, isDirectory: true)
        do {
            try FileManager.default.createDirectory(
                at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
            )
        } catch {
            throw fileError(error, at: parent, fallback: "file.createStaging")
        }
        let payload = staging.appendingPathComponent("item")
        do {
            try copyPayload(source, to: payload, cancellation: cancellation)
            let copied = try identity(of: payload)
            try cancellation.check()
            try relocate(payload, to: destination)
            // After publication the staging directory is empty.
            _ = staging.withUnsafeFileSystemRepresentation { rmdir($0!) }
            return copied
        } catch {
            let original = error
            do {
                try FileManager.default.removeItem(at: staging)
            } catch {
                throw NSError(domain: "Quinnc", code: 1, userInfo: [
                    NSLocalizedDescriptionKey: Localization.text("file.stagingLeft", original.localizedDescription, staging.path),
                    NSUnderlyingErrorKey: error
                ])
            }
            throw original
        }
    }

    public func relocate(_ source: URL, to destination: URL) throws {
        if source.lastPathComponent.utf8.elementsEqual(destination.lastPathComponent.utf8),
           try identity(of: source.deletingLastPathComponent().resolvingSymlinksInPath()) ==
               identity(of: destination.deletingLastPathComponent().resolvingSymlinksInPath()) {
            throw FileProblem.sameLocation
        }
        let result = source.withUnsafeFileSystemRepresentation { from in
            destination.withUnsafeFileSystemRepresentation { to in
                renamex_np(from!, to!, UInt32(RENAME_EXCL))
            }
        }
        if result != 0 {
            let failure = errno
            if failure == EXDEV { throw FileProblem.differentVolume }
            throw posix(failure, at: destination)
        }
    }

    public func trash(_ source: URL) throws -> URL {
        var result: NSURL?
        do {
            try FileManager.default.trashItem(at: source, resultingItemURL: &result)
        } catch {
            throw fileError(error, at: source, fallback: "file.trashFailed")
        }
        guard let result else { throw FileProblem.trashLocationUnknown }
        return result as URL
    }

    public func replacement(at destination: URL, preserving source: URL) throws -> FileReplacement? {
        let target = URL(fileURLWithPath: destination.path, isDirectory: false)
        let origin = URL(fileURLWithPath: source.path, isDirectory: false)
        let version = try replacementVersion(at: target)
        let expected = version.identity
        let sourceIdentity = try identity(of: origin)
        guard expected != sourceIdentity,
              try !hasAncestor(expected, of: origin),
              try !hasAncestor(sourceIdentity, of: target) else { return nil }
        return FileReplacement { cancellation, recordUndo in
            try cancellation.check()
            guard try replacementVersion(at: target) == version, try identity(of: origin) == sourceIdentity,
                  try !hasAncestor(expected, of: origin),
                  try !hasAncestor(sourceIdentity, of: target) else { throw FileProblem.changed }

            let workspace = target.deletingLastPathComponent().appendingPathComponent(
                ".quinnc-replace-" + UUID().uuidString, isDirectory: true
            )
            try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            defer { _ = workspace.withUnsafeFileSystemRepresentation { rmdir($0!) } }
            let staged = workspace.appendingPathComponent(target.lastPathComponent, isDirectory: false)
            try relocate(target, to: staged)
            let displaced: FileIdentity
            do {
                displaced = try identity(of: staged)
            } catch {
                // The path is in a private directory. Restore it without replacing a newly arrived item.
                do { try relocate(staged, to: target) }
                catch { throw FileProblem.replacementRecovery(staged) }
                throw error
            }

            func inverse(from backup: URL) -> FileUndo {
                FileUndo(source: backup) { token in
                    try token.check()
                    guard try identity(of: backup) == displaced else { throw FileProblem.changed }
                    try relocate(backup, to: target)
                    _ = workspace.withUnsafeFileSystemRepresentation { rmdir($0!) }
                }
            }

            do {
                guard displaced == expected else { throw FileProblem.changed }
                try cancellation.check()
                let trashed = try trash(staged)
                recordUndo(inverse(from: trashed))
            } catch {
                recordUndo(inverse(from: staged))
                throw error
            }
        }
    }

    private struct ReplacementVersion: Equatable {
        let identity: FileIdentity
        let size: off_t
        let modifiedSeconds: time_t
        let modifiedNanoseconds: Int
        let changeSeconds: time_t
        let changeNanoseconds: Int
    }

    private func replacementVersion(at url: URL) throws -> ReplacementVersion {
        let info = try status(of: url)
        return ReplacementVersion(identity: Self.identity(info), size: info.st_size,
                                  modifiedSeconds: info.st_mtimespec.tv_sec, modifiedNanoseconds: info.st_mtimespec.tv_nsec,
                                  changeSeconds: info.st_ctimespec.tv_sec, changeNanoseconds: info.st_ctimespec.tv_nsec)
    }

    private func hasAncestor(_ identity: FileIdentity, of item: URL) throws -> Bool {
        var parent = item.deletingLastPathComponent().resolvingSymlinksInPath()
        while !parent.path.isEmpty {
            if try self.identity(of: parent) == identity { return true }
            if parent.path == "/" { break }
            parent = parent.deletingLastPathComponent()
        }
        return false
    }

    private func status(of url: URL) throws -> stat {
        var info = stat()
        if url.withUnsafeFileSystemRepresentation({ lstat($0!, &info) }) != 0 {
            throw posix(errno, at: url)
        }
        return info
    }

    private func fileError(_ error: Error, at url: URL, fallback: String) -> NSError {
        let underlying = error as NSError
        if underlying.domain == NSPOSIXErrorDomain {
            return posix(Int32(clamping: underlying.code), at: url)
        }
        let message: String
        if underlying.domain == NSCocoaErrorDomain {
            switch CocoaError.Code(rawValue: underlying.code) {
            case .fileReadNoPermission, .fileWriteNoPermission: message = Localization.text("file.permissionDenied")
            case .fileNoSuchFile, .fileReadNoSuchFile: message = Localization.text("file.notFound")
            case .fileWriteFileExists: message = Localization.text("file.exists")
            case .fileWriteVolumeReadOnly: message = Localization.text("file.readOnly")
            case .fileWriteOutOfSpace: message = Localization.text("file.noSpace")
            default: message = Localization.text(fallback, underlying.domain, underlying.code)
            }
        } else {
            message = Localization.text(fallback, underlying.domain, underlying.code)
        }
        return NSError(domain: underlying.domain, code: underlying.code, userInfo: [
            NSFilePathErrorKey: url.path,
            NSLocalizedDescriptionKey: Localization.text("file.withName", url.lastPathComponent, message),
            NSUnderlyingErrorKey: underlying
        ])
    }

    private func posix(_ code: Int32, at url: URL) -> NSError {
        let message: String
        switch code {
        case EACCES, EPERM: message = Localization.text("file.permissionDenied")
        case ENOENT: message = Localization.text("file.notFound")
        case EEXIST: message = Localization.text("file.exists")
        case EROFS: message = Localization.text("file.readOnly")
        case ENOSPC: message = Localization.text("file.noSpace")
        default: message = String(cString: strerror(code))
        }
        return NSError(domain: NSPOSIXErrorDomain, code: Int(code), userInfo: [
            NSFilePathErrorKey: url.path,
            NSLocalizedDescriptionKey: Localization.text("file.withName", url.lastPathComponent, message)
        ])
    }

    private func copyPayload(_ source: URL, to destination: URL, cancellation: Cancellation) throws {
        guard let state = copyfile_state_alloc() else { throw posix(ENOMEM, at: source) }
        defer { copyfile_state_free(state) }

        let callback: copyfile_callback_t = { _, stage, _, _, _, context in
            let cancellation = Unmanaged<Cancellation>.fromOpaque(context!).takeUnretainedValue()
            return cancellation.isCancelled || stage == COPYFILE_ERR ? COPYFILE_QUIT : COPYFILE_CONTINUE
        }
        let context = Unmanaged.passUnretained(cancellation).toOpaque()
        if copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CB), unsafeBitCast(callback, to: UnsafeRawPointer.self)) != 0 ||
            copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CTX), context) != 0 {
            throw posix(errno, at: source)
        }
        let flags = copyfile_flags_t(COPYFILE_ALL | COPYFILE_RECURSIVE | COPYFILE_NOFOLLOW | COPYFILE_EXCL | COPYFILE_CLONE)
        let result = source.withUnsafeFileSystemRepresentation { from in
            destination.withUnsafeFileSystemRepresentation { to in copyfile(from!, to!, state, flags) }
        }
        let failure = errno
        try cancellation.check()
        if result != 0 { throw posix(failure, at: source) }
    }

    private func classify(
        _ url: URL, values: URLResourceValues?, types: inout [String: FileKind]
    ) -> FileKind {
        if values?.isSymbolicLink == true { return .symbolicLink }
        let ext = url.pathExtension.lowercased()
        if ext == "app", values?.isDirectory == true { return .application }
        if values?.isDirectory == true, values?.isPackage != true, ext != "xcodeproj", ext != "xcworkspace" { return .folder }
        guard !ext.isEmpty else { return .other }
        if let cached = types[ext] { return cached }
        let kind = Self.classifyExtension(ext)
        types[ext] = kind
        return kind
    }

    static func classifyExtension(_ ext: String) -> FileKind {
        if ext == "zip" { return .archive }
        guard let type = UTType(filenameExtension: ext) else { return .other }
        if type.conforms(to: .image) { return .image }
        if type.conforms(to: .audiovisualContent) { return .media }
        if type.conforms(to: .archive) { return .archive }
        if type.conforms(to: .sourceCode) { return .code }
        if type.conforms(to: .text) || type.conforms(to: .pdf) || type.conforms(to: .spreadsheet)
            || type.conforms(to: .presentation) { return .document }
        return .other
    }
}
