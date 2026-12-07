import Foundation

public enum FileKind: Sendable {
    case folder, symbolicLink, document, image, media, archive, code, application, other
}

public struct FileEntry: Sendable {
    public let url: URL
    public let kind: FileKind
    public let isHidden: Bool
    public let opensInPanel: Bool
    public let isVirtual: Bool
    public let size: Int64?
    public let modified: Date?

    public var name: String { url.lastPathComponent }
    public var isBrowsableDirectory: Bool { opensInPanel && kind != .archive }

    public init(
        url: URL, kind: FileKind, isHidden: Bool, size: Int64?, modified: Date?,
        opensInPanel: Bool = false, isVirtual: Bool = false
    ) {
        self.url = url
        self.kind = kind
        self.isHidden = isHidden
        self.opensInPanel = opensInPanel || kind == .folder
        self.isVirtual = isVirtual
        self.size = size
        self.modified = modified
    }
}

public struct FileIdentity: Equatable, Sendable {
    public let volume: UInt64
    public let item: UInt64
    public let generation: UInt64

    public init(volume: UInt64, item: UInt64, generation: UInt64) {
        self.volume = volume
        self.item = item
        self.generation = generation
    }
}

public enum FileName {
    public static func stem(of name: String) -> String {
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex,
              name.index(after: dot) != name.endIndex else { return name }
        return String(name[..<dot])
    }

    public static func isValid(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.utf8.contains(0)
    }
}

public enum FileProblem: LocalizedError {
    case invalidName, changed, sameLocation, recursiveDestination, differentVolume, trashLocationUnknown, folderNotEmpty
    case replacementRecovery(URL)

    public var errorDescription: String? {
        switch self {
        case .invalidName: return Localization.text("file.invalidName")
        case .changed: return Localization.text("file.changed")
        case .sameLocation: return Localization.text("file.sameLocation")
        case .recursiveDestination: return Localization.text("file.recursiveDestination")
        case .differentVolume: return Localization.text("file.differentVolume")
        case .trashLocationUnknown: return Localization.text("file.trashLocationUnknown")
        case .folderNotEmpty: return Localization.text("file.folderNotEmpty")
        case let .replacementRecovery(url): return Localization.text("file.replacementRecovery", url.path)
        }
    }
}

public final class Cancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    public init() {}

    public var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    public func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    public func check() throws {
        if isCancelled { throw CancellationError() }
    }
}

/// Synchronous adapter. Call all methods from I/O workers.
public protocol FileSystem: Sendable {
    func list(_ directory: URL, cancellation: Cancellation) throws -> [FileEntry]
    /// Searches by basename without following symbolic links. Stops after the given number of matches.
    func find(
        at directory: URL, mask: FileNameMask, limit: Int, cancellation: Cancellation, onMatch: (URL, String) -> Void
    ) throws -> FileSearchReport
    /// Counts logical bytes in regular files without following symbolic links.
    /// Reports completed measurements with their depth from the requested root (depth zero).
    /// folderLimit bounds temporary storage for adapters that cannot emit results incrementally.
    func folderUsage(
        at directory: URL, cancellation: Cancellation, folderLimit: Int,
        completedFolder: @escaping (URL, Int64, Int) -> Void, progress: @escaping (FolderUsage) -> Void
    ) throws -> FolderUsage
    /// Reads at most FilePreview.maximumBytes plus one byte for overflow detection.
    func readPreview(_ url: URL, cancellation: Cancellation) throws -> Data
    /// Returns a local URL for opening an item with the system.
    func localURLForOpening(_ url: URL, cancellation: Cancellation) throws -> URL
    func identity(of url: URL) throws -> FileIdentity
    /// Creates one directory without replacing an existing item.
    func createDirectory(at url: URL) throws -> FileIdentity
    /// Publishes a complete copy without replacing an existing destination.
    func copy(_ source: URL, to destination: URL, cancellation: Cancellation) throws -> FileIdentity
    /// Relocates an item atomically without replacement, or throws .differentVolume.
    func relocate(_ source: URL, to destination: URL) throws
    /// Returns the system trash URL for the relocated item.
    func trash(_ source: URL) throws -> URL
    func isDestinationConflict(_ error: Error, at destination: URL) -> Bool
    /// Captures the current destination and checks that displacing it would preserve the source.
    func replacement(at destination: URL, preserving source: URL) throws -> FileReplacement?
    /// Handles mutations that require adapter-specific commit and undo steps.
    /// Return false to use the normal filesystem operations.
    func performSpecialMutation(
        _ mutation: FileMutation, cancellation: Cancellation, recordUndo: (FileUndo) -> Void
    ) throws -> Bool
}

public extension FileSystem {
    func isDestinationConflict(_ error: Error, at destination: URL) -> Bool {
        let error = error as NSError
        if let path = error.userInfo[NSFilePathErrorKey] as? String,
           URL(fileURLWithPath: path).standardizedFileURL.path != destination.standardizedFileURL.path { return false }
        return (error.domain == NSPOSIXErrorDomain && error.code == Int(POSIXErrorCode.EEXIST.rawValue))
            || (error.domain == NSCocoaErrorDomain && error.code == CocoaError.fileWriteFileExists.rawValue)
    }

    func replacement(at destination: URL, preserving source: URL) throws -> FileReplacement? { nil }

    func folderUsage(
        at directory: URL, cancellation: Cancellation, progress: @escaping (FolderUsage) -> Void
    ) throws -> FolderUsage {
        try folderUsage(at: directory, cancellation: cancellation, folderLimit: 0,
                        completedFolder: { _, _, _ in }, progress: progress)
    }

    func performSpecialMutation(
        _ mutation: FileMutation, cancellation: Cancellation, recordUndo: (FileUndo) -> Void
    ) throws -> Bool { false }

    func localURLForOpening(_ url: URL, cancellation: Cancellation) throws -> URL {
        try cancellation.check()
        return url
    }
}
