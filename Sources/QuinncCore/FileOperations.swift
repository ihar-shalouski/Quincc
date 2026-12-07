import Foundation

public enum FileAction: Sendable {
    case copy([URL], into: URL)
    case copyItem(URL, to: URL)
    case move([URL], into: URL)
    case moveItem(URL, to: URL)
    case trash([URL])
    case rename(URL, name: String)
    case createDirectory(in: URL, name: String)
}

public enum FileMutation: Sendable {
    case copy(URL, to: URL)
    case move(URL, to: URL)
    case trash(URL)
    case createDirectory(URL)
}

public struct FileUndo: Sendable {
    public let source: URL
    private let operation: @Sendable (Cancellation) throws -> Void

    public init(source: URL, operation: @escaping @Sendable (Cancellation) throws -> Void) {
        self.source = source
        self.operation = operation
    }

    func execute(cancellation: Cancellation) throws {
        try operation(cancellation)
    }
}

public struct FileReplacement: Sendable {
    private let operation: @Sendable (Cancellation, (FileUndo) -> Void) throws -> Void

    public init(_ operation: @escaping @Sendable (Cancellation, (FileUndo) -> Void) throws -> Void) {
        self.operation = operation
    }

    func execute(cancellation: Cancellation, recordUndo: (FileUndo) -> Void) throws {
        try operation(cancellation, recordUndo)
    }
}

public enum ConflictChoice: Sendable {
    case skip, keepBoth, replace, stop
}

public struct TransferConflict: Sendable {
    public let source: URL
    public let destination: URL
    public let canReplace: Bool
    public let hasRemainingItems: Bool
}

public struct ConflictDecision: Sendable {
    public let choice: ConflictChoice
    public let appliesToRemaining: Bool

    public init(_ choice: ConflictChoice, appliesToRemaining: Bool = false) {
        self.choice = choice
        self.appliesToRemaining = appliesToRemaining
    }
}

public struct OperationIssue: Sendable {
    public let url: URL
    public let message: String
}

public struct OperationReport: Sendable {
    public fileprivate(set) var completed = 0
    public fileprivate(set) var cancelled = false
    public fileprivate(set) var issues: [OperationIssue] = []
    public fileprivate(set) var skipped = 0
    public fileprivate(set) var canUndo = false
}

public enum OperationRequest: Sendable {
    case action(FileAction), undo
}

/// Owns in-memory history and serializes mutations from both panels.
public final class FileOperations: Sendable {
    private enum UndoStep {
        case trash(URL, FileIdentity)
        case trashEmptyDirectory(URL, FileIdentity)
        case restore(from: URL, to: URL, FileIdentity)
        case custom(FileUndo)

        var source: URL {
            switch self {
            case let .trash(url, _), let .trashEmptyDirectory(url, _), let .restore(url, _, _): return url
            case let .custom(undo): return undo.source
            }
        }
    }

    private let fileSystem: any FileSystem
    private let queue = DispatchQueue(label: "quinnc.mutations", qos: .userInitiated)
    // Accessed only on queue.
    private let history = History()

    private final class History: @unchecked Sendable {
        var batches: [[UndoStep]] = []
    }

    public init(fileSystem: any FileSystem) { self.fileSystem = fileSystem }

    /// Delivers a copy to a destination provided by an external receiving application.
    /// Call from a background queue. The receiver owns the resulting file and its history.
    public static func exportCopy(_ source: URL, to destination: URL, using fileSystem: any FileSystem) throws {
        _ = try fileSystem.copy(source, to: destination, cancellation: Cancellation())
    }

    public func perform(
        _ request: OperationRequest,
        cancellation: Cancellation,
        progress: @escaping @Sendable (Int, Int, String) -> Void = { _, _, _ in }
    ) async -> OperationReport {
        await perform(request, cancellation: cancellation, resolveConflict: nil, progress: progress)
    }

    public func perform(
        _ request: OperationRequest,
        cancellation: Cancellation,
        resolveConflict: (@Sendable (TransferConflict) -> ConflictDecision)?,
        progress: @escaping @Sendable (Int, Int, String) -> Void = { _, _, _ in }
    ) async -> OperationReport {
        await withCheckedContinuation { continuation in
            queue.async {
                var report: OperationReport
                switch request {
                case let .action(action):
                    report = self.apply(action, cancellation: cancellation, resolveConflict: resolveConflict, progress: progress)
                case .undo:
                    report = self.undo(cancellation: cancellation, progress: progress)
                }
                report.canUndo = !self.history.batches.isEmpty
                continuation.resume(returning: report)
            }
        }
    }

    public func discardHistory() async {
        await withCheckedContinuation { continuation in
            queue.async {
                self.history.batches.removeAll()
                continuation.resume()
            }
        }
    }

    private func apply(
        _ action: FileAction, cancellation: Cancellation, resolveConflict: ((TransferConflict) -> ConflictDecision)?,
        progress: (Int, Int, String) -> Void
    ) -> OperationReport {
        enum Destination {
            case directory(URL), exact(URL)

            func path(for source: URL) -> URL {
                switch self {
                case let .directory(url): return url.appendingPathComponent(source.lastPathComponent)
                case let .exact(url): return url
                }
            }
        }
        enum Work { case copy(Destination), move(Destination), trash, rename(String), createDirectory(String) }
        let sources: [URL]
        let work: Work
        switch action {
        case let .copy(urls, into): (sources, work) = (urls, .copy(.directory(into)))
        case let .copyItem(url, to): (sources, work) = ([url], .copy(.exact(to)))
        case let .move(urls, into): (sources, work) = (urls, .move(.directory(into)))
        case let .moveItem(url, to): (sources, work) = ([url], .move(.exact(to)))
        case let .trash(urls): (sources, work) = (urls, .trash)
        case let .rename(url, name): (sources, work) = ([url], .rename(name))
        case let .createDirectory(directory, name): (sources, work) = ([directory], .createDirectory(name))
        }

        var report = OperationReport()
        var inverses: [UndoStep] = []
        var rememberedChoice: ConflictChoice?
        let isTransfer: Bool
        switch work {
        case .copy, .move: isTransfer = true
        default: isTransfer = false
        }
        for (index, source) in sources.enumerated() {
            var steps: [UndoStep] = []
            defer { inverses.append(contentsOf: steps) }
            do {
                try cancellation.check()
                let mutation: FileMutation
                switch work {
                case let .copy(target): mutation = .copy(source, to: target.path(for: source))
                case let .move(target): mutation = .move(source, to: target.path(for: source))
                case .trash: mutation = .trash(source)
                case let .rename(name):
                    guard FileName.isValid(name) else { throw FileProblem.invalidName }
                    if name.utf8.elementsEqual(source.lastPathComponent.utf8) { continue }
                    let destination = source.deletingLastPathComponent().appendingPathComponent(name)
                    mutation = .move(source, to: destination)
                case let .createDirectory(name):
                    guard FileName.isValid(name) else { throw FileProblem.invalidName }
                    mutation = .createDirectory(source.appendingPathComponent(name, isDirectory: true))
                }
                let progressName: String
                if case let .createDirectory(name) = work { progressName = name }
                else { progressName = source.lastPathComponent }
                progress(index + 1, sources.count, progressName)
                do {
                    try execute(mutation, cancellation: cancellation, inverses: &steps)
                } catch {
                    guard isTransfer, let transfer = Transfer(mutation), let resolveConflict, steps.isEmpty,
                          fileSystem.isDestinationConflict(error, at: transfer.destination) else { throw error }
                    try cancellation.check()
                    let replacement = try? fileSystem.replacement(at: transfer.destination, preserving: source)
                    let choice: ConflictChoice
                    if let rememberedChoice, rememberedChoice != .replace || replacement != nil {
                        choice = rememberedChoice
                    } else {
                        let decision = resolveConflict(TransferConflict(
                            source: source, destination: transfer.destination, canReplace: replacement != nil,
                            hasRemainingItems: index + 1 < sources.count
                        ))
                        choice = decision.choice
                        if decision.appliesToRemaining { rememberedChoice = choice }
                    }
                    try cancellation.check()
                    switch choice {
                    case .stop: throw CancellationError()
                    case .skip:
                        report.skipped += 1
                        continue
                    case .keepBoth:
                        try keepBoth(transfer, cancellation: cancellation, inverses: &steps)
                    case .replace:
                        guard let replacement else { throw error }
                        do {
                            try replacement.execute(cancellation: cancellation) { steps.append(.custom($0)) }
                            try execute(mutation, cancellation: cancellation, inverses: &steps)
                        } catch {
                            if let issue = rollback(&steps) { report.issues.append(issue) }
                            throw error
                        }
                    }
                }
                report.completed += 1
            } catch is CancellationError {
                report.cancelled = true
                break
            } catch {
                report.issues.append(OperationIssue(url: source, message: error.localizedDescription))
            }
        }
        if !inverses.isEmpty { history.batches.append(inverses) }
        return report
    }

    private struct Transfer {
        let source: URL
        let destination: URL
        let isMove: Bool

        init?(_ mutation: FileMutation) {
            switch mutation {
            case let .copy(source, to: destination):
                self.source = source
                self.destination = destination
                isMove = false
            case let .move(source, to: destination):
                self.source = source
                self.destination = destination
                isMove = true
            default: return nil
            }
        }

        func mutation(to url: URL) -> FileMutation {
            isMove ? .move(source, to: url) : .copy(source, to: url)
        }
    }

    private func keepBoth(_ transfer: Transfer, cancellation: Cancellation, inverses: inout [UndoStep]) throws {
        let parent = transfer.destination.deletingLastPathComponent()
        let name = transfer.destination.lastPathComponent
        let stem = transfer.source.hasDirectoryPath ? name : FileName.stem(of: name)
        let extensionPart = name.dropFirst(stem.count)
        var suffix = 2
        while true {
            try cancellation.check()
            let candidate = parent.appendingPathComponent("\(stem) (\(suffix))\(extensionPart)")
            do {
                try execute(transfer.mutation(to: candidate), cancellation: cancellation, inverses: &inverses)
                return
            } catch where inverses.isEmpty && fileSystem.isDestinationConflict(error, at: candidate) {
                suffix += 1
            }
        }
    }

    private func execute(_ mutation: FileMutation, cancellation: Cancellation, inverses: inout [UndoStep]) throws {
        try cancellation.check()
        if try fileSystem.performSpecialMutation(mutation, cancellation: cancellation, recordUndo: {
            inverses.append(.custom($0))
        }) {
            return
        }

        switch mutation {
        case let .copy(source, to: destination):
            let copied = try fileSystem.copy(source, to: destination, cancellation: cancellation)
            inverses.append(.trash(destination, copied))
        case let .move(source, to: destination):
            let original = try fileSystem.identity(of: source)
            try cancellation.check()
            do {
                try fileSystem.relocate(source, to: destination)
                inverses.append(.restore(from: destination, to: source, original))
            } catch FileProblem.differentVolume {
                let copied = try fileSystem.copy(source, to: destination, cancellation: cancellation)
                inverses.append(.trash(destination, copied))
                try cancellation.check()
                guard try fileSystem.identity(of: source) == original else { throw FileProblem.changed }
                let trashed = try fileSystem.trash(source)
                inverses.append(.restore(from: trashed, to: source, original))
            }
        case let .trash(source):
            let original = try fileSystem.identity(of: source)
            try cancellation.check()
            let trashed = try fileSystem.trash(source)
            inverses.append(.restore(from: trashed, to: source, original))
        case let .createDirectory(destination):
            try cancellation.check()
            let created = try fileSystem.createDirectory(at: destination)
            inverses.append(.trashEmptyDirectory(destination, created))
        }
    }

    private func rollback(_ steps: inout [UndoStep]) -> OperationIssue? {
        let recovery = Cancellation()
        while let step = steps.last {
            do {
                try reverse(step, cancellation: recovery)
                steps.removeLast()
            } catch {
                return OperationIssue(url: step.source, message: error.localizedDescription)
            }
        }
        return nil
    }

    private func undo(cancellation: Cancellation, progress: (Int, Int, String) -> Void) -> OperationReport {
        var report = OperationReport()
        guard var steps = history.batches.popLast() else { return report }
        let total = steps.count
        while let step = steps.last {
            do {
                try cancellation.check()
                progress(report.completed + 1, total, step.source.lastPathComponent)
                try reverse(step, cancellation: cancellation)
                steps.removeLast()
                report.completed += 1
            } catch is CancellationError {
                report.cancelled = true
                break
            } catch {
                report.issues.append(OperationIssue(url: step.source, message: error.localizedDescription))
                break
            }
        }
        if !steps.isEmpty { history.batches.append(steps) }
        return report
    }

    private func reverse(_ step: UndoStep, cancellation: Cancellation) throws {
        switch step {
        case let .trash(url, expected):
            guard try fileSystem.identity(of: url) == expected else { throw FileProblem.changed }
            try cancellation.check()
            _ = try fileSystem.trash(url)
        case let .trashEmptyDirectory(url, expected):
            guard try fileSystem.identity(of: url) == expected else { throw FileProblem.changed }
            guard try fileSystem.list(url, cancellation: cancellation).isEmpty else {
                throw FileProblem.folderNotEmpty
            }
            try cancellation.check()
            _ = try fileSystem.trash(url)
        case let .restore(from, to, expected):
            guard try fileSystem.identity(of: from) == expected else { throw FileProblem.changed }
            try cancellation.check()
            try fileSystem.relocate(from, to: to)
        case let .custom(undo):
            try undo.execute(cancellation: cancellation)
        }
    }
}
