import AppKit
import XFilesCore

@MainActor
final class SearchWindow: NSWindowController, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate {
    private struct Match: Sendable {
        let url: URL
        let path: String
    }

    private static let resultLimit = 10_000
    private let fileSystem: any FileSystem
    private let worker = DispatchQueue(label: "quinnc.find-files", qos: .userInitiated)
    private let root = NSView()
    private let location = NSTextField(labelWithString: "")
    private let mask = FileDialogs.textField(size: .standard, width: 300)
    private let find = NSButton(title: Localization.text("search.find"), target: nil, action: nil)
    private let stop = NSButton(title: Localization.text("search.stop"), target: nil, action: nil)
    private let reveal = NSButton(title: Localization.text("search.reveal"), target: nil, action: nil)
    private let status = NSTextField(labelWithString: "")
    private let table = NSTableView()
    private let scroll = NSScrollView()
    private let content = NSStackView()
    private let controls = NSStackView()
    private let footer = NSStackView()
    private var margins: [NSLayoutConstraint] = []
    private var palette: FilePalette?
    private var size = InterfaceSize.standard
    private var directory: URL?
    private var request: Cancellation?
    private var results: [Match] = []
    private var onReveal: ((URL) -> Void)?

    init(fileSystem: any FileSystem) {
        self.fileSystem = fileSystem
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 650, height: 410),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        super.init(window: window)
        window.title = Localization.text("search.title")
        window.isReleasedWhenClosed = false
        window.delegate = self
        configure()
        window.center()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Programmatic search window") }

    private func configure() {
        root.wantsLayer = true
        for label in [location, status] {
            label.lineBreakMode = label === location ? .byTruncatingHead : .byTruncatingTail
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        mask.placeholderString = Localization.text("search.mask")
        mask.setAccessibilityLabel(Localization.text("search.mask"))
        mask.setContentHuggingPriority(.defaultLow, for: .horizontal)
        mask.target = self
        mask.action = #selector(startSearch)
        find.target = self
        find.action = #selector(startSearch)
        find.keyEquivalent = "\r"
        stop.target = self
        stop.action = #selector(stopSearch)
        reveal.target = self
        reveal.action = #selector(revealMatch)
        status.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let path = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("path"))
        path.title = Localization.text("search.relativePath")
        path.resizingMask = .autoresizingMask
        table.addTableColumn(path)
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(revealMatch)
        table.usesAlternatingRowBackgroundColors = true
        table.setAccessibilityLabel(Localization.text("search.results"))

        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .bezelBorder
        scroll.setContentHuggingPriority(.defaultLow, for: .vertical)
        for view in [mask, find, stop] { controls.addArrangedSubview(view) }
        controls.alignment = .centerY
        for view in [status, reveal] { footer.addArrangedSubview(view) }
        footer.alignment = .centerY
        for view in [location, controls, scroll, footer] { content.addArrangedSubview(view) }
        content.orientation = .vertical
        content.alignment = .leading
        content.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(content)
        margins = [
            content.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            root.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            content.topAnchor.constraint(equalTo: root.topAnchor),
            root.bottomAnchor.constraint(equalTo: content.bottomAnchor)
        ]
        NSLayoutConstraint.activate(margins + [location, controls, scroll, footer].map {
            $0.widthAnchor.constraint(equalTo: content.widthAnchor)
        })
        window?.contentView = root
    }

    func applyPalette(_ palette: FilePalette) {
        self.palette = palette
        root.layer?.backgroundColor = palette.chrome.cgColor
        table.backgroundColor = palette.row
        location.textColor = palette.metadata
        status.textColor = palette.metadata
        table.reloadData()
    }

    func applySize(_ size: InterfaceSize) {
        self.size = size
        for margin in margins { margin.constant = size.points(14) }
        for stack in [content, controls, footer] { stack.spacing = size.points(8) }
        for button in [find, stop, reveal] {
            button.controlSize = size.controlSize
            button.font = .systemFont(ofSize: size.points(13))
        }
        mask.controlSize = size.controlSize
        mask.font = .monospacedSystemFont(ofSize: size.points(12), weight: .regular)
        for label in [location, status] { label.font = .systemFont(ofSize: size.points(12)) }
        table.rowHeight = size.points(24)
        window?.contentMinSize = NSSize(width: size.points(440), height: size.points(240))
        table.reloadData()
    }

    func show(from directory: URL, onReveal: @escaping (URL) -> Void) {
        request?.cancel()
        request = nil
        self.directory = directory
        self.onReveal = onReveal
        location.stringValue = directory.path
        location.toolTip = directory.path
        status.stringValue = Localization.text("search.instructions")
        status.toolTip = nil
        results.removeAll()
        table.reloadData()
        stop.isEnabled = false
        reveal.isEnabled = false
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        mask.selectText(nil)
    }

    @objc private func startSearch() {
        guard let directory else { return }
        let query = mask.currentEditor()?.string ?? mask.stringValue
        guard !query.isEmpty else {
            mask.selectText(nil)
            return
        }
        request?.cancel()
        let token = Cancellation()
        request = token
        results.removeAll()
        table.reloadData()
        reveal.isEnabled = false
        stop.isEnabled = true
        status.toolTip = nil
        status.stringValue = Localization.text("search.running", 0)

        let fileSystem = self.fileSystem
        let limit = Self.resultLimit
        worker.async { [weak self] in
            var batch: [Match] = []
            var lastUpdate = DispatchTime.now()
            func publish() {
                guard !batch.isEmpty else { return }
                let output = batch
                batch.removeAll(keepingCapacity: true)
                lastUpdate = .now()
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.request === token else { return }
                    let start = self.results.count
                    self.results.append(contentsOf: output)
                    self.table.insertRows(at: IndexSet(integersIn: start..<self.results.count), withAnimation: [])
                    self.status.stringValue = Localization.text("search.running", self.results.count)
                }
            }

            let result = Result {
                try fileSystem.find(at: directory, mask: FileNameMask(query, wholeName: true), limit: limit,
                                    cancellation: token) { url, path in
                    batch.append(Match(url: url, path: path))
                    if batch.count >= 128 || DispatchTime.now().uptimeNanoseconds - lastUpdate.uptimeNanoseconds >= 100_000_000 {
                        publish()
                    }
                }
            }
            publish()
            DispatchQueue.main.async { [weak self] in
                guard let self, self.request === token else { return }
                self.finish(result)
            }
        }
    }

    private func finish(_ result: Result<FileSearchReport, Error>) {
        request = nil
        stop.isEnabled = false
        switch result {
        case let .success(report):
            status.stringValue = Localization.text(report.limitReached ? "search.limited" : "search.complete", results.count)
            if report.skipped > 0 { status.stringValue += Localization.text("search.skipped", report.skipped) }
        case .failure(is CancellationError):
            status.stringValue = Localization.text("search.stopped", results.count)
        case let .failure(error):
            status.stringValue = error.localizedDescription
            status.toolTip = status.stringValue
        }
    }

    @objc private func stopSearch() {
        request?.cancel()
        stop.isEnabled = false
    }

    func handleEscape() {
        if request == nil { close() } else { stopSearch() }
    }

    func windowWillClose(_ notification: Notification) {
        request?.cancel()
        request = nil
        onReveal = nil
        results.removeAll()
        table.reloadData()
    }

    @objc private func revealMatch(_ sender: Any?) {
        let row = sender as? NSTableView === table ? table.clickedRow : table.selectedRow
        guard results.indices.contains(row) else { return }
        let action = onReveal
        let url = results[row].url
        close()
        action?(url)
    }

    func numberOfRows(in tableView: NSTableView) -> Int { results.count }

    func tableViewSelectionDidChange(_ notification: Notification) {
        reveal.isEnabled = results.indices.contains(table.selectedRow)
    }

    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        guard results.indices.contains(row), let identifier = column?.identifier else { return nil }
        let label = (table.makeView(withIdentifier: identifier, owner: nil) as? NSTextField) ?? NSTextField(labelWithString: "")
        label.identifier = identifier
        label.stringValue = results[row].path
        label.toolTip = label.stringValue
        label.font = .monospacedSystemFont(ofSize: size.points(12), weight: .regular)
        label.textColor = palette?.text ?? .labelColor
        label.lineBreakMode = .byTruncatingHead
        return label
    }
}
