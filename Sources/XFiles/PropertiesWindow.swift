import AppKit
import XFilesCore

@MainActor
final class PropertiesWindow: NSWindowController, NSWindowDelegate {
    private let fileSystem: any FileSystem
    private let folderSizes: FolderSizeCache
    private var displayedRevision: UInt64
    private let worker = DispatchQueue(label: "quinnc.folder-properties", qos: .userInitiated)
    private let root = NSView()
    private let path = NSTextField(labelWithString: "")
    private let total = NSTextField(labelWithString: "")
    private let status = NSTextField(labelWithString: "")
    private let detail = NSTextField(labelWithString: "")
    private let spinner = NSProgressIndicator()
    private lazy var progressRow = NSStackView(views: [spinner, status])
    private lazy var content = NSStackView(views: [path, total, progressRow, detail])
    private var margins: [NSLayoutConstraint] = []
    private var spinnerDimensions: [NSLayoutConstraint] = []
    private var request: Cancellation?
    var onFolderSizesChanged: (() -> Void)?

    init(fileSystem: any FileSystem, folderSizes: FolderSizeCache) {
        self.fileSystem = fileSystem
        self.folderSizes = folderSizes
        displayedRevision = folderSizes.revision
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 460, height: 156),
            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false
        )
        super.init(window: window)
        window.delegate = self
        window.isReleasedWhenClosed = false
        configure()
        window.center()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Programmatic properties window") }

    private func configure() {
        root.wantsLayer = true
        path.isSelectable = true
        path.lineBreakMode = .byTruncatingHead
        status.lineBreakMode = .byTruncatingTail
        detail.lineBreakMode = .byTruncatingTail
        for label in [path, status, detail] {
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }

        spinner.style = .spinning
        spinner.isDisplayedWhenStopped = false
        spinnerDimensions = [
            spinner.widthAnchor.constraint(equalToConstant: 16),
            spinner.heightAnchor.constraint(equalToConstant: 16)
        ]
        content.orientation = .vertical
        content.alignment = .leading
        content.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(content)
        margins = [
            content.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            root.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            content.topAnchor.constraint(equalTo: root.topAnchor)
        ]
        NSLayoutConstraint.activate(margins + spinnerDimensions + [
            content.bottomAnchor.constraint(lessThanOrEqualTo: root.bottomAnchor, constant: -10)
        ])
        window?.contentView = root
    }

    func applyPalette(_ palette: FilePalette) {
        root.layer?.backgroundColor = palette.chrome.cgColor
        total.textColor = palette.text
        for label in [path, status, detail] { label.textColor = palette.metadata }
    }

    func applySize(_ size: InterfaceSize) {
        for margin in margins { margin.constant = size.points(18) }
        for dimension in spinnerDimensions { dimension.constant = size.points(16) }
        spinner.controlSize = size.controlSize
        content.spacing = size.points(8)
        progressRow.spacing = size.points(6)
        path.font = .monospacedSystemFont(ofSize: size.points(11), weight: .regular)
        total.font = .monospacedDigitSystemFont(ofSize: size.points(28), weight: .semibold)
        for label in [status, detail] { label.font = .systemFont(ofSize: size.points(12)) }
        let minimum = NSSize(width: size.points(460), height: size.points(156))
        if let window {
            window.contentMinSize = minimum
            let current = root.bounds.size
            if current.width < minimum.width || current.height < minimum.height {
                window.setContentSize(NSSize(width: max(current.width, minimum.width),
                                             height: max(current.height, minimum.height)))
            }
        }
    }

    func showProperties(for url: URL) {
        request?.cancel()
        let token = Cancellation()
        request = token
        window?.title = Localization.text("properties.title", url.lastPathComponent)
        path.stringValue = url.path
        path.toolTip = url.path
        detail.isHidden = true
        update(FolderUsage(), finished: false)
        spinner.startAnimation(nil)
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)

        let fileSystem = self.fileSystem
        let folderSizes = self.folderSizes
        worker.async { [weak self] in
            var lastUpdate: UInt64 = 0
            let result = Result {
                try fileSystem.folderUsage(at: url, cancellation: token, folderLimit: folderSizes.capacity, completedFolder: { folder, size, depth in
                    folderSizes.record(size, at: folder, depth: depth)
                }) { usage in
                    let now = DispatchTime.now().uptimeNanoseconds
                    guard !token.isCancelled, now - lastUpdate >= 100_000_000 else { return }
                    lastUpdate = now
                    DispatchQueue.main.async { [weak self] in
                        guard let self else { return }
                        self.publishFolderSizes()
                        guard self.request === token else { return }
                        self.update(usage, finished: false)
                    }
                }
            }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.publishFolderSizes()
                guard self.request === token else { return }
                self.request = nil
                self.spinner.stopAnimation(nil)
                switch result {
                case let .success(usage):
                    self.update(usage, finished: true)
                case let .failure(error):
                    self.total.stringValue = "—"
                    self.status.stringValue = Localization.text("properties.unavailable")
                    self.detail.stringValue = error.localizedDescription
                    self.detail.toolTip = error.localizedDescription
                    self.detail.isHidden = false
                }
            }
        }
    }

    func windowWillClose(_ notification: Notification) {
        request?.cancel()
        request = nil
        spinner.stopAnimation(nil)
        publishFolderSizes()
    }

    private func publishFolderSizes() {
        let revision = folderSizes.revision
        guard displayedRevision != revision else { return }
        displayedRevision = revision
        onFolderSizesChanged?()
    }

    private func update(_ usage: FolderUsage, finished: Bool) {
        total.stringValue = usage.bytes.formatted(
            ByteCountFormatStyle(style: .file, spellsOutZero: false).locale(Localization.locale)
        )
        status.stringValue = Localization.text(finished ? "properties.complete" : "properties.calculating",
                                               usage.regularFiles, usage.itemsScanned)
        detail.isHidden = usage.skippedItems == 0
        if usage.skippedItems > 0 {
            detail.stringValue = Localization.text("properties.skipped", usage.skippedItems)
            detail.toolTip = detail.stringValue
        }
    }
}
