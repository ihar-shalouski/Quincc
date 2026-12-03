import CZipArchive
import Darwin
import Foundation
import XFilesCore

final class ZipWriter {
    private let writer: OpaquePointer
    private let cancellation: Cancellation
    private var buffer = [UInt8](repeating: 0, count: 128 * 1024)
    private var closed = false

    init(at url: URL, cancellation: Cancellation) throws {
        self.cancellation = cancellation
        guard let writer = archive_write_new() else { throw ZipProblem.writeFailed }
        guard archive_write_set_format_zip(writer) == ZIP_ARCHIVE_OK,
              archive_write_set_format_option(writer, "zip", "hdrcharset", "UTF-8") == ZIP_ARCHIVE_OK,
              url.withUnsafeFileSystemRepresentation({ archive_write_open_filename(writer, $0) }) == ZIP_ARCHIVE_OK
        else {
            archive_write_free(writer)
            throw ZipProblem.writeFailed
        }
        self.writer = writer
    }

    deinit {
        archive_write_free(writer)
    }

    func finish() throws {
        try cancellation.check()
        guard archive_write_close(writer) == ZIP_ARCHIVE_OK else { throw ZipProblem.writeFailed }
        closed = true
    }

    func append(_ entry: ZipReader.Entry, header: OpaquePointer, from reader: OpaquePointer, as path: [String]) throws {
        try cancellation.check()
        guard !entry.encrypted else { throw ZipProblem.encrypted }
        guard entry.kind != .unsupported, let clone = archive_entry_clone(header) else { throw ZipProblem.unsupportedItem }
        defer { archive_entry_free(clone) }
        try writeHeader(clone, path: path, directory: entry.kind == .directory)
        if entry.kind == .file {
            while true {
                try cancellation.check()
                let count = buffer.withUnsafeMutableBytes { archive_read_data(reader, $0.baseAddress, $0.count) }
                guard count >= 0 else { throw ZipProblem.unreadable }
                if count == 0 { break }
                try writeBytes(count)
            }
        }
        try finishEntry()
    }

    func appendDirectory(at path: [String], modified: Date? = nil) throws {
        try cancellation.check()
        guard let entry = archive_entry_new() else { throw ZipProblem.writeFailed }
        defer { archive_entry_free(entry) }
        archive_entry_set_filetype(entry, UInt32(S_IFDIR))
        archive_entry_set_perm(entry, 0o755)
        if let modified { archive_entry_set_mtime(entry, Int(modified.timeIntervalSince1970), 0) }
        archive_entry_set_size(entry, 0)
        try writeHeader(entry, path: path, directory: true)
        try finishEntry()
    }

    func appendDiskTree(at source: URL, as path: [String]) throws {
        try cancellation.check()
        let isDirectory = try appendDiskEntry(source, as: path)
        guard isDirectory else { return }
        var enumerationError: Error?
        guard let items = FileManager.default.enumerator(
            at: source, includingPropertiesForKeys: nil, options: [],
            errorHandler: { _, error in enumerationError = error; return false }
        ) else { throw ZipProblem.unreadable }
        let depth = source.pathComponents.count
        for case let url as URL in items {
            try cancellation.check()
            let relative = url.pathComponents.dropFirst(depth)
            guard !relative.isEmpty else { throw ZipProblem.unsafePath }
            _ = try appendDiskEntry(url, as: path + relative)
        }
        if let enumerationError { throw enumerationError }
    }

    private func appendDiskEntry(_ url: URL, as path: [String]) throws -> Bool {
        var info = stat()
        let result = url.withUnsafeFileSystemRepresentation { lstat($0!, &info) }
        guard result == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSFilePathErrorKey: url.path])
        }
        let kind = info.st_mode & S_IFMT
        guard kind == S_IFDIR || kind == S_IFREG, let entry = archive_entry_new() else { throw ZipProblem.unsupportedItem }
        defer { archive_entry_free(entry) }

        archive_entry_set_filetype(entry, UInt32(kind))
        archive_entry_set_perm(entry, info.st_mode & 0o777)
        archive_entry_set_mtime(entry, info.st_mtimespec.tv_sec, info.st_mtimespec.tv_nsec)
        archive_entry_set_size(entry, kind == S_IFREG ? info.st_size : 0)
        try writeHeader(entry, path: path, directory: kind == S_IFDIR)

        if kind == S_IFREG {
            let descriptor = url.withUnsafeFileSystemRepresentation { open($0!, O_RDONLY | O_NOFOLLOW | O_NONBLOCK) }
            guard descriptor >= 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSFilePathErrorKey: url.path])
            }
            defer { Darwin.close(descriptor) }
            var opened = stat()
            guard fstat(descriptor, &opened) == 0, opened.st_dev == info.st_dev, opened.st_ino == info.st_ino,
                  opened.st_mode & S_IFMT == S_IFREG else { throw FileProblem.changed }
            var remaining = info.st_size
            while remaining > 0 {
                try cancellation.check()
                let block = Int(min(Int64(buffer.count), remaining))
                let count = buffer.withUnsafeMutableBytes { read(descriptor, $0.baseAddress, block) }
                guard count > 0 else { throw FileProblem.changed }
                try writeBytes(count)
                remaining -= Int64(count)
            }
            var after = stat()
            guard fstat(descriptor, &after) == 0, after.st_size == info.st_size,
                  after.st_mtimespec.tv_sec == info.st_mtimespec.tv_sec,
                  after.st_mtimespec.tv_nsec == info.st_mtimespec.tv_nsec else { throw FileProblem.changed }
        }

        try finishEntry()
        return kind == S_IFDIR
    }

    private func writeHeader(_ entry: OpaquePointer, path: [String], directory: Bool) throws {
        let text = path.joined(separator: "/")
        guard !path.isEmpty, try ZipReader.safePath(text) == path else { throw ZipProblem.unsafePath }
        let name = directory ? text + "/" : text
        name.withCString { archive_entry_set_pathname_utf8(entry, $0) }
        guard !closed, archive_write_header(writer, entry) == ZIP_ARCHIVE_OK else { throw ZipProblem.writeFailed }
    }

    private func writeBytes(_ count: Int) throws {
        var offset = 0
        while offset < count {
            let written = buffer.withUnsafeBytes {
                archive_write_data(writer, $0.baseAddress!.advanced(by: offset), count - offset)
            }
            guard written > 0 else { throw ZipProblem.writeFailed }
            offset += written
        }
    }

    private func finishEntry() throws {
        guard archive_write_finish_entry(writer) == ZIP_ARCHIVE_OK else { throw ZipProblem.writeFailed }
    }
}
