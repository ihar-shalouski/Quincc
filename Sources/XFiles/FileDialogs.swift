import AppKit
import XFilesCore

@MainActor
enum FileDialogs {
    enum Transfer {
        case copy, move

        var title: String {
            switch self {
            case .copy: return Localization.text("command.copy")
            case .move: return Localization.text("command.move")
            }
        }

        var progress: String {
            switch self {
            case .copy: return Localization.text("progress.copy")
            case .move: return Localization.text("progress.move")
            }
        }

        func action(for sources: [URL], destination: URL) -> FileAction {
            if sources.count == 1, let source = sources.first {
                switch self {
                case .copy: return .copyItem(source, to: destination)
                case .move: return .moveItem(source, to: destination)
                }
            }
            switch self {
            case .copy: return .copy(sources, into: destination)
            case .move: return .move(sources, into: destination)
            }
        }
    }

    static func confirmTrash(
        _ sources: [URL], in window: NSWindow, size: InterfaceSize, onConfirm: @escaping () -> Void
    ) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = Localization.text("dialog.trash.title")
        if sources.count == 1, let source = sources.first {
            alert.informativeText = Localization.text("dialog.trash.item", source.lastPathComponent)
        } else {
            alert.informativeText = Localization.text("dialog.trash.items", sources.count)
        }
        alert.addButton(withTitle: Localization.text("command.trash"))
        addCancel(to: alert)
        styleButtons(in: alert, size: size)
        alert.beginSheetModal(for: window) { response in
            if response == .alertFirstButtonReturn { onConfirm() }
        }
    }

    static func confirmTransfer(
        _ transfer: Transfer, sources: [URL], directory: URL, in window: NSWindow, size: InterfaceSize,
        onConfirm: @escaping (FileAction) -> Void
    ) {
        let alert = NSAlert()
        alert.messageText = transfer.title
        let source = sources.count == 1 ? sources.first : nil
        if let source {
            alert.informativeText = Localization.text("dialog.transfer.item", source.lastPathComponent)
        } else {
            alert.informativeText = Localization.text("dialog.transfer.items", sources.count)
        }
        let confirm = alert.addButton(withTitle: transfer.title)
        addCancel(to: alert)
        styleButtons(in: alert, size: size)
        let editor = DestinationEditor(directory: directory, name: source?.lastPathComponent, confirm: confirm, size: size)
        alert.accessoryView = editor.field
        alert.window.initialFirstResponder = editor.field
        alert.beginSheetModal(for: window) { response in
            guard response == .alertFirstButtonReturn, let destination = editor.destination else { return }
            onConfirm(transfer.action(for: sources, destination: destination))
        }
    }

    static func confirmNewFolder(in window: NSWindow, size: InterfaceSize, onConfirm: @escaping (String) -> Void) {
        let alert = NSAlert()
        alert.messageText = Localization.text("command.createDirectory")
        let confirm = alert.addButton(withTitle: Localization.text("dialog.create"))
        addCancel(to: alert)
        styleButtons(in: alert, size: size)

        let editor = FolderNameEditor(confirm: confirm, size: size)
        alert.accessoryView = editor.field
        alert.window.initialFirstResponder = editor.field
        alert.beginSheetModal(for: window) { response in
            guard response == .alertFirstButtonReturn, let name = editor.name else { return }
            onConfirm(name)
        }
    }

    static func transferConflict(
        _ conflict: TransferConflict, in window: NSWindow, size: InterfaceSize,
        onDecision: @escaping (ConflictDecision) -> Void
    ) -> NSWindow {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = Localization.text("dialog.conflict.title", conflict.destination.lastPathComponent)
        alert.informativeText = Localization.text("dialog.conflict.paths", conflict.source.path, conflict.destination.path)
        alert.addButton(withTitle: Localization.text("dialog.conflict.skip"))
        alert.addButton(withTitle: Localization.text("dialog.conflict.keepBoth"))
        alert.addButton(withTitle: Localization.text("dialog.conflict.replace")).isEnabled = conflict.canReplace
        alert.addButton(withTitle: Localization.text("dialog.conflict.stop")).keyEquivalent = "\u{1b}"
        let remaining = NSButton(checkboxWithTitle: Localization.text("dialog.conflict.remaining"), target: nil, action: nil)
        remaining.controlSize = size.controlSize
        remaining.font = .systemFont(ofSize: size.points(13))
        remaining.sizeToFit()
        if conflict.hasRemainingItems { alert.accessoryView = remaining }
        styleButtons(in: alert, size: size)
        alert.beginSheetModal(for: window) { response in
            let choice: ConflictChoice
            switch response {
            case .alertFirstButtonReturn: choice = .skip
            case .alertSecondButtonReturn: choice = .keepBoth
            case .alertThirdButtonReturn where conflict.canReplace: choice = .replace
            default: choice = .stop
            }
            onDecision(ConflictDecision(choice, appliesToRemaining: remaining.state == .on))
        }
        return alert.window
    }

    static func textField(size: InterfaceSize, width: CGFloat) -> NSTextField {
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: size.points(width), height: size.points(26)))
        field.controlSize = size.controlSize
        field.font = .monospacedSystemFont(ofSize: size.points(12), weight: .regular)
        field.cell?.isScrollable = true
        field.cell?.allowsUndo = true
        return field
    }

    private static func styleButtons(in alert: NSAlert, size: InterfaceSize) {
        for button in alert.buttons {
            button.controlSize = size.controlSize
            button.font = .systemFont(ofSize: size.points(13))
        }
    }

    private static func addCancel(to alert: NSAlert) {
        alert.addButton(withTitle: Localization.text("dialog.cancel")).keyEquivalent = "\u{1b}"
    }
}

/// Bridges a single sheet to the serialized mutation worker.
final class ConflictReply: @unchecked Sendable {
    private let ready = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var decision = ConflictDecision(.stop)

    func resolve(_ decision: ConflictDecision) {
        lock.withLock { self.decision = decision }
        ready.signal()
    }

    func wait(cancellation: Cancellation) -> ConflictDecision {
        while !cancellation.isCancelled {
            if ready.wait(timeout: .now() + .milliseconds(100)) == .success {
                return lock.withLock { decision }
            }
        }
        return ConflictDecision(.stop)
    }
}

@MainActor
private final class FolderNameEditor: NSObject, NSTextFieldDelegate {
    let field: NSTextField
    private weak var confirm: NSButton?

    init(confirm: NSButton, size: InterfaceSize) {
        self.confirm = confirm
        field = FileDialogs.textField(size: size, width: 340)
        super.init()
        let prompt = Localization.text("dialog.folderName")
        field.placeholderString = prompt
        field.setAccessibilityLabel(prompt)
        field.delegate = self
        confirm.isEnabled = false
    }

    var name: String? {
        let value = field.currentEditor()?.string ?? field.stringValue
        return FileName.isValid(value) ? value : nil
    }

    func controlTextDidChange(_ notification: Notification) {
        confirm?.isEnabled = name != nil
    }
}

@MainActor
private final class DestinationEditor: NSObject, NSTextFieldDelegate {
    let field: NSTextField
    private let directory: URL
    private let isDirectory: Bool
    private weak var confirm: NSButton?

    init(directory: URL, name: String?, confirm: NSButton, size: InterfaceSize) {
        self.directory = directory
        isDirectory = name == nil
        self.confirm = confirm
        field = FileDialogs.textField(size: size, width: 460)
        super.init()

        field.stringValue = name.map { directory.appendingPathComponent($0).path } ?? directory.path
        field.setAccessibilityLabel(Localization.text(isDirectory ? "dialog.destination.folder" : "dialog.destination.path"))
        field.delegate = self
    }

    var destination: URL? { resolve(field.currentEditor()?.string ?? field.stringValue) }

    func controlTextDidChange(_ notification: Notification) {
        confirm?.isEnabled = destination != nil
    }

    private func resolve(_ input: String) -> URL? {
        guard !input.isEmpty, !input.utf8.contains(0) else { return nil }
        let path: String
        if input == "~" || input.hasPrefix("~/") {
            path = FileManager.default.homeDirectoryForCurrentUser.path + input.dropFirst()
        } else {
            path = input
        }
        if !isDirectory {
            let name = path.split(separator: "/", omittingEmptySubsequences: false).last
            guard let name, !name.isEmpty, name != ".", name != ".." else { return nil }
        }
        if path.hasPrefix("/") { return URL(fileURLWithPath: path, isDirectory: isDirectory) }
        return directory.appendingPathComponent(path, isDirectory: isDirectory)
    }
}
