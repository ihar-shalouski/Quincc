import CZipArchive
import Darwin
import Foundation
import QuinncCore

enum ZipProblem: LocalizedError {
    case unreadable, unsafePath, unsupportedItem, encrypted, missingItem, notDirectory, writeFailed, recovery(URL), destinationExists

    var errorDescription: String? {
        switch self {
        case .unreadable: return Localization.text("zip.unreadable")
        case .unsafePath: return Localization.text("zip.unsafePath")
        case .unsupportedItem: return Localization.text("zip.unsupportedItem")
        case .encrypted: return Localization.text("zip.encrypted")
        case .missingItem: return Localization.text("zip.missingItem")
        case .notDirectory: return Localization.text("zip.notDirectory")
        case .writeFailed: return Localization.text("zip.writeFailed")
        case let .recovery(directory): return Localization.text("zip.recovery", directory.path)
        case .destinationExists: return Localization.text("file.exists")
        }
    }
}

struct ZipReader {
    enum Kind { case directory, file, link, unsupported }

    struct Entry {
        let path: [String]
        let kind: Kind
        let size: Int64?
        let modified: Date?
        let encrypted: Bool
    }

    let url: URL

    func visit(
        cancellation: Cancellation, stoppingAfter pathToStopAt: [String]? = nil,
        _ body: (Entry, OpaquePointer, OpaquePointer) throws -> Void
    ) throws {
        try cancellation.check()
        guard let archive = archive_read_new() else { throw ZipProblem.unreadable }
        defer { archive_read_free(archive) }
        guard archive_read_support_format_zip(archive) == ZIP_ARCHIVE_OK else { throw ZipProblem.unreadable }
        let openStatus = url.withUnsafeFileSystemRepresentation { path in
            archive_read_open_filename(archive, path, 64 * 1024)
        }
        guard openStatus == ZIP_ARCHIVE_OK else { throw ZipProblem.unreadable }

        while true {
            try cancellation.check()
            var header: OpaquePointer?
            let result = archive_read_next_header(archive, &header)
            if result == ZIP_ARCHIVE_EOF { break }
            guard result == ZIP_ARCHIVE_OK, let header else { throw ZipProblem.unreadable }
            let bytes = archive_entry_pathname_utf8(header) ?? archive_entry_pathname(header)
            guard let bytes, let name = String(validatingUTF8: bytes) else { throw ZipProblem.unreadable }
            let path = try Self.safePath(name)
            if path.isEmpty { continue }
            let kind: Kind
            switch archive_entry_filetype(header) {
            case S_IFDIR: kind = .directory
            case S_IFREG: kind = .file
            case S_IFLNK: kind = .link
            default: kind = .unsupported
            }
            let entry = Entry(
                path: path, kind: kind,
                size: kind == .file && archive_entry_size_is_set(header) != 0 ? archive_entry_size(header) : nil,
                modified: archive_entry_mtime_is_set(header) != 0
                    ? Date(timeIntervalSince1970: Double(archive_entry_mtime(header))) : nil,
                encrypted: archive_entry_is_encrypted(header) != 0
            )
            try body(entry, archive, header)
            if path == pathToStopAt { break }
        }
    }

    static func safePath(_ name: String) throws -> [String] {
        guard !name.isEmpty, !name.hasPrefix("/"), !name.contains("\\") else { throw ZipProblem.unsafePath }
        let items = name.split(separator: "/").drop(while: { $0 == "." })
        guard items.allSatisfy({ $0 != ".." && $0 != "." }) else { throw ZipProblem.unsafePath }
        return items.map(String.init)
    }
}
