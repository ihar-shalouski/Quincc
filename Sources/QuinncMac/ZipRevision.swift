import Darwin
import Foundation
import QuinncCore

/// Retains the exact displaced archive inode so consecutive undos can restore
/// each predecessor without re-encoding any entries.
final class ZipRevision: @unchecked Sendable {
    struct Stamp: Equatable {
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let modifiedSeconds: time_t
        let modifiedNanoseconds: Int
        let createdSeconds: time_t
        let createdNanoseconds: Int

        init(_ url: URL) throws {
            var info = stat()
            let result = url.withUnsafeFileSystemRepresentation { lstat($0!, &info) }
            guard result == 0, info.st_mode & S_IFMT == S_IFREG else { throw FileProblem.changed }
            device = info.st_dev
            inode = info.st_ino
            size = info.st_size
            modifiedSeconds = info.st_mtimespec.tv_sec
            modifiedNanoseconds = info.st_mtimespec.tv_nsec
            createdSeconds = info.st_birthtimespec.tv_sec
            createdNanoseconds = info.st_birthtimespec.tv_nsec
        }
    }

    let archive: URL
    private let directory: URL
    private let backup: URL
    private let installed: Stamp
    private let previous: Stamp
    private var retainRecoveryFiles = false

    private init(archive: URL, directory: URL, backup: URL, installed: Stamp, previous: Stamp) {
        self.archive = archive
        self.directory = directory
        self.backup = backup
        self.installed = installed
        self.previous = previous
    }

    deinit {
        if !retainRecoveryFiles { try? FileManager.default.removeItem(at: directory) }
    }

    static func replace(
        _ archive: URL, cancellation: Cancellation, expecting expected: Stamp? = nil,
        build: (ZipWriter) throws -> Void,
        beforeCommit: () throws -> Void = {}
    ) throws -> ZipRevision {
        try cancellation.check()
        let previous = try Stamp(archive)
        if let expected, previous != expected { throw FileProblem.changed }
        let directory = try FileManager.default.url(
            for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: archive, create: true
        )
        var transferred = false
        defer { if !transferred { try? FileManager.default.removeItem(at: directory) } }
        let candidate = directory.appendingPathComponent("archive.zip")
        do {
            let writer = try ZipWriter(at: candidate, cancellation: cancellation)
            try build(writer)
            try writer.finish()
        }

        guard try Stamp(archive) == previous else { throw FileProblem.changed }
        let metadataResult = archive.withUnsafeFileSystemRepresentation { source in
            candidate.withUnsafeFileSystemRepresentation { target in
                copyfile(source!, target!, nil, copyfile_flags_t(COPYFILE_METADATA))
            }
        }
        guard metadataResult == 0 else { throw ZipProblem.writeFailed }
        try FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: candidate.path)
        let installed = try Stamp(candidate)
        let revision = ZipRevision(archive: archive, directory: directory, backup: candidate,
                                   installed: installed, previous: previous)
        transferred = true
        try cancellation.check()
        try beforeCommit()
        try revision.exchange(expected: previous)
        return revision
    }

    func undo(cancellation: Cancellation) throws {
        try cancellation.check()
        guard try Stamp(backup) == previous else { throw FileProblem.changed }
        try exchange(expected: installed)
    }

    private func exchange(expected: Stamp) throws {
        guard try Stamp(archive) == expected else { throw FileProblem.changed }
        try swap()
        if (try? Stamp(backup)) != expected {
            // Keep the displaced object if an external change raced the swap
            // and rollback itself is unavailable.
            do {
                try swap()
            } catch {
                retainRecoveryFiles = true
                throw ZipProblem.recovery(directory)
            }
            throw FileProblem.changed
        }
    }

    private func swap() throws {
        let result = archive.withUnsafeFileSystemRepresentation { current in
            backup.withUnsafeFileSystemRepresentation { alternate in
                renamex_np(current!, alternate!, UInt32(RENAME_SWAP))
            }
        }
        guard result == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSFilePathErrorKey: archive.path])
        }
    }
}
