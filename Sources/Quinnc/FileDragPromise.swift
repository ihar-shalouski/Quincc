import AppKit
import QuinncCore
import UniformTypeIdentifiers

final class FileDragPromise: NSObject, NSFilePromiseProviderDelegate {
    private static let queue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "quinnc.drag-export"
        queue.qualityOfService = .userInitiated
        queue.maxConcurrentOperationCount = 1
        return queue
    }()

    private let source: URL
    private let fileSystem: any FileSystem

    static func writer(for entry: FileEntry, using fileSystem: any FileSystem) -> NSPasteboardWriting {
        guard entry.isVirtual else { return entry.url as NSURL }
        let delegate = FileDragPromise(source: entry.url, fileSystem: fileSystem)
        let contentType: UTType
        if entry.isBrowsableDirectory {
            contentType = .folder
        } else {
            contentType = UTType(filenameExtension: entry.url.pathExtension) ?? .data
        }
        let provider = NSFilePromiseProvider(fileType: contentType.identifier, delegate: delegate)
        // Keep the weak delegate alive for requests made after the drag session ends.
        provider.userInfo = delegate
        return provider
    }

    private init(source: URL, fileSystem: any FileSystem) {
        self.source = source
        self.fileSystem = fileSystem
    }

    func filePromiseProvider(_ provider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        source.lastPathComponent
    }

    func operationQueue(for provider: NSFilePromiseProvider) -> OperationQueue { Self.queue }

    func filePromiseProvider(_ provider: NSFilePromiseProvider, writePromiseTo url: URL,
                             completionHandler: @escaping (Error?) -> Void) {
        var coordinationError: NSError?
        var copyError: Error?
        NSFileCoordinator().coordinate(writingItemAt: url, options: [], error: &coordinationError) { destination in
            do {
                try FileOperations.exportCopy(source, to: destination, using: fileSystem)
            } catch {
                copyError = error
            }
        }
        completionHandler(coordinationError ?? copyError)
    }
}
