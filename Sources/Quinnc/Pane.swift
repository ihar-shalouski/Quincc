import AppKit
import QuinncCore

@MainActor
final class FilePane: NSView, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
    private enum Column: String, CaseIterable {
        case icon, name, size, date

        var title: String {
            switch self {
            case .icon: return ""
            case .name: return Localization.text("column.name")
            case .size: return Localization.text("column.size")
            case .date: return Localization.text("column.modified")
            }
        }

        var width: CGFloat {
            switch self {
            case .icon: return 30
            case .name: return 230
            case .size: return 88
            case .date: return 138
            }
        }
    }

    private let fileSystem: any FileSystem
    private let folderSizes: FolderSizeCache
    private let worker = DispatchQueue(label: "quinnc.directory", qos: .userInitiated)
    private let table = FileTableView()
    private let address = NSTextField()
    private let search = NSSearchField()
    private let up = NSButton()
    private let pathBar = NSStackView()
    private let stack = NSStackView()
    private var layoutMetrics: [(NSLayoutConstraint, CGFloat)] = []
    private var size: InterfaceSize = .standard
    private var palette = FilePalette(dark: false, highContrast: false)
    private let footer = NSTextField(labelWithString: "")
    private let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Localization.locale
        formatter.setLocalizedDateFormatFromTemplate("yyyyMMdd HHmm")
        return formatter
    }()
    private let sizeFormat = ByteCountFormatStyle(style: .file, spellsOutZero: false)
        .locale(Localization.locale)
    private var entries: [FileEntry] = []
    private var matchingRows: IndexSet?
    private var cursorRow: Int?
    private var lastNameClick: TimeInterval?
    private var listing: Cancellation?
    private var opening: Cancellation?
    private var pendingDirectory: (url: URL, fallback: URL?, reveal: URL?)?
    private var editing: (entry: FileEntry, field: NSTextField, label: NSTextField)?
    private var sortColumn: Column = .name
    private var ascending = true
    private var showHidden = true
    private var showsParentFolder = true

    private(set) var directory: URL
    var onActivate: (() -> Void)?
    var onChange: (() -> Void)?
    var onDirectoryLoaded: ((URL) -> Void)?
    var canRunFileCommands: (() -> Bool)?
    var onRename: ((URL, String) -> Void)?
    var onTrash: ((URL) -> Void)?
    var onProperties: ((URL) -> Void)?
    var active = false {
        didSet {
            updateAppearance()
            updateCursorAppearance(at: cursorRow)
        }
    }

    private var parentDirectory: URL?

    private static func parent(of directory: URL) -> URL? {
        guard directory.path != "/" else { return nil }
        let parent = directory.deletingLastPathComponent()
        return parent != directory && !parent.path.isEmpty ? parent : nil
    }

    private var parentRowURL: URL? { showsParentFolder ? parentDirectory : nil }
    private var entryOffset: Int { parentRowURL == nil ? 0 : 1 }
    private var rowCount: Int { entries.count + entryOffset }

    private func entry(at row: Int) -> FileEntry? {
        let index = row - entryOffset
        return entries.indices.contains(index) ? entries[index] : nil
    }

    private func location(at row: Int) -> URL? {
        if row == 0, let parentRowURL { return parentRowURL }
        return entry(at: row)?.url
    }

    var selected: [URL] {
        table.selectedRowIndexes.compactMap { isAvailable($0) ? entry(at: $0)?.url : nil }
    }

    var operationTargetCount: Int { operationTargets.count }

    var operationTargets: [URL] {
        let marked = selected
        if marked.isEmpty, let cursorRow, isAvailable(cursorRow), let entry = entry(at: cursorRow) {
            return [entry.url]
        }
        return marked
    }

    var previewTarget: URL? {
        guard let cursorRow, isAvailable(cursorRow), let entry = entry(at: cursorRow),
              !entry.opensInPanel || entry.kind == .archive else { return nil }
        return entry.url
    }

    var isLoading: Bool { listing != nil || opening != nil }
    var ownsTableFocus: Bool { window?.firstResponder === table }
    var ownsSearchFocus: Bool { search.currentEditor() != nil }

    init(fileSystem: any FileSystem, folderSizes: FolderSizeCache, directory: URL, label: String) {
        self.fileSystem = fileSystem
        self.folderSizes = folderSizes
        self.directory = directory
        parentDirectory = Self.parent(of: directory)
        super.init(frame: .zero)

        wantsLayer = true
        layer?.borderWidth = 1
        layer?.cornerRadius = 6

        up.image = NSImage(systemSymbolName: "arrow.up", accessibilityDescription: Localization.text("pane.up"))
        up.imagePosition = .imageOnly
        up.target = self
        up.action = #selector(goUp)
        up.toolTip = Localization.text("control.shortcut", Localization.text("pane.up"), "⌘↑")
        up.bezelStyle = .texturedRounded
        up.setContentHuggingPriority(.required, for: .horizontal)

        address.stringValue = directory.path
        address.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        address.target = self
        address.action = #selector(goToAddress)
        address.delegate = self
        address.setAccessibilityLabel(Localization.text("pane.path", label))
        address.cell?.allowsUndo = true
        address.lineBreakMode = .byTruncatingHead

        pathBar.addArrangedSubview(up)
        pathBar.addArrangedSubview(address)

        for column in Column.allCases {
            let item = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(column.rawValue))
            let header = FileHeaderCell(textCell: column.title)
            header.sortKey = column.rawValue
            item.headerCell = header
            item.width = column.width
            item.minWidth = column == .name ? 78 : column.width
            item.resizingMask = column == .name ? [.autoresizingMask, .userResizingMask] : []
            if column != .name { item.maxWidth = column.width }
            if column != .icon {
                item.sortDescriptorPrototype = NSSortDescriptor(key: column.rawValue, ascending: true)
            }
            table.addTableColumn(item)
        }
        table.sortDescriptors = [NSSortDescriptor(key: Column.name.rawValue, ascending: true)]
        table.setAccessibilityLabel(label)
        table.style = .plain
        table.rowHeight = 24
        table.intercellSpacing = NSSize(width: 3, height: 1)
        table.allowsMultipleSelection = true
        table.allowsTypeSelect = false
        table.allowsColumnReordering = false
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.dataSource = self
        table.delegate = self
        table.setDraggingSourceOperationMask(.copy, forLocal: false)
        table.setDraggingSourceOperationMask([], forLocal: true)
        table.onClick = { [weak self] event, wasFocused in
            self?.clickRow(event, wasFocused: wasFocused)
        }
        table.onContextMenu = { [weak self] event in self?.contextMenu(for: event) }
        table.onDrag = { [weak self] start, event in self?.beginDrag(from: start, with: event) }

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .bezelBorder

        footer.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        footer.textColor = .secondaryLabelColor
        footer.lineBreakMode = .byTruncatingTail
        footer.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        search.placeholderString = Localization.text("pane.search")
        search.setAccessibilityLabel(Localization.text("pane.search"))
        search.cell?.allowsUndo = true
        search.delegate = self
        search.target = self
        search.action = #selector(updateSearch)
        search.isHidden = true

        for view in [pathBar, search, scroll, footer] { stack.addArrangedSubview(view) }
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        layoutMetrics = [
            (stack.leadingAnchor.constraint(equalTo: leadingAnchor), 10),
            (trailingAnchor.constraint(equalTo: stack.trailingAnchor), 10),
            (stack.topAnchor.constraint(equalTo: topAnchor), 10),
            (bottomAnchor.constraint(equalTo: stack.bottomAnchor), 8)
        ]
        for (constraint, points) in layoutMetrics { constraint.constant = points }
        NSLayoutConstraint.activate(layoutMetrics.map(\.0))
        NSLayoutConstraint.activate([
            pathBar.widthAnchor.constraint(equalTo: stack.widthAnchor),
            search.widthAnchor.constraint(equalTo: stack.widthAnchor),
            scroll.widthAnchor.constraint(equalTo: stack.widthAnchor),
            footer.widthAnchor.constraint(lessThanOrEqualTo: stack.widthAnchor)
        ])
        updateAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Programmatic view") }

    private func updateAppearance() {
        layer?.borderColor = (active ? palette.cursor : palette.border).cgColor
        layer?.borderWidth = active || palette.highContrast ? 2 : 1
        layer?.backgroundColor = palette.pane.cgColor
    }

    func applyPalette(_ palette: FilePalette) {
        self.palette = palette
        updateAppearance()
        table.backgroundColor = palette.row
        footer.textColor = palette.metadata
        for column in table.tableColumns {
            (column.headerCell as? FileHeaderCell)?.foreground = palette.text
        }
        table.headerView?.needsDisplay = true
        refreshVisibleRows()
    }

    func applySize(_ size: InterfaceSize) {
        self.size = size
        for (constraint, points) in layoutMetrics { constraint.constant = size.points(points) }
        layer?.cornerRadius = size.points(6)
        stack.spacing = size.points(8)
        pathBar.spacing = size.points(8)
        up.controlSize = size.controlSize
        let icon = NSImage(systemSymbolName: "arrow.up", accessibilityDescription: Localization.text("pane.up"))
        up.image = icon?.withSymbolConfiguration(.init(pointSize: size.points(13), weight: .regular))
        address.controlSize = size.controlSize
        search.controlSize = size.controlSize
        address.font = .monospacedSystemFont(ofSize: size.points(12), weight: .regular)
        footer.font = .monospacedDigitSystemFont(ofSize: size.points(11), weight: .regular)
        table.rowHeight = size.points(24)
        table.intercellSpacing = NSSize(width: size.points(3), height: size.points(1))
        for item in table.tableColumns {
            guard let column = Column(rawValue: item.identifier.rawValue) else { continue }
            let minimum = size.points(column == .name ? 78 : column.width)
            if column != .name {
                // Open the range first so AppKit cannot clamp the new width
                // against the old fixed limits.
                item.maxWidth = .greatestFiniteMagnitude
                item.minWidth = minimum
                item.width = minimum
                item.maxWidth = minimum
            } else {
                item.minWidth = minimum
            }
            item.headerCell.font = .systemFont(ofSize: size.points(11), weight: .semibold)
        }
        if let header = table.headerView {
            header.frame.size.height = size.points(22)
            header.needsDisplay = true
        }
        editing?.field.font = .systemFont(ofSize: size.points(13))
        refreshVisibleRows()
    }

    func refreshFolderSizes() {
        guard let column = table.tableColumns.firstIndex(where: { $0.identifier.rawValue == Column.size.rawValue }) else { return }
        let rows = visibleRows
        guard !rows.isEmpty else { return }
        table.reloadData(forRowIndexes: rows, columnIndexes: IndexSet(integer: column))
    }

    private var visibleRows: IndexSet {
        let range = table.rows(in: table.visibleRect)
        guard range.location != NSNotFound, range.length > 0 else { return [] }
        let end = min(NSMaxRange(range), rowCount)
        guard range.location < end else { return [] }
        return IndexSet(integersIn: range.location..<end)
    }

    private func refreshVisibleRows() {
        let rows = visibleRows
        guard !rows.isEmpty else { return }
        table.reloadData(forRowIndexes: rows, columnIndexes: IndexSet(integersIn: 0..<table.numberOfColumns))
        for row in rows {
            if let view = table.rowView(atRow: row, makeIfNecessary: false) as? CursorRowView {
                view.palette = palette
                view.isFilteredOut = !isAvailable(row)
            }
        }
    }

    func restoreDirectory(_ path: String?) {
        guard let path, path.hasPrefix("/") else {
            load()
            return
        }
        let saved = URL(fileURLWithPath: path, isDirectory: true)
        load(saved, fallback: saved.path == directory.path ? nil : directory)
    }

    func reveal(_ item: URL) {
        _ = endSearch()
        load(item.deletingLastPathComponent(), reveal: item)
    }

    func load(_ url: URL? = nil, fallback: URL? = nil, reveal: URL? = nil) {
        lastNameClick = nil
        opening?.cancel()
        opening = nil
        if let url, !url.path.isEmpty { pendingDirectory = (url, fallback, reveal) }
        let target = pendingDirectory?.url ?? directory
        let fallback = pendingDirectory?.fallback
        let reveal = pendingDirectory?.reveal
        listing?.cancel()
        let token = Cancellation()
        listing = token
        footer.stringValue = Localization.text("pane.loading")
        footer.toolTip = target.path
        onChange?()
        let fileSystem = self.fileSystem
        let includeHidden = showHidden
        let column = sortColumn
        let ascending = self.ascending
        let folderSizes = self.folderSizes
        worker.async { [weak self] in
            func sortedEntries(at url: URL) throws -> [FileEntry] {
                let entries = try fileSystem.list(url, cancellation: token)
                let sizes = column == .size ? folderSizes.snapshot(for: entries.filter(\.isBrowsableDirectory).map(\.url)) : [:]
                return Self.sorted(entries, showingHidden: includeHidden, revealing: reveal,
                                   by: column, ascending: ascending, folderSizes: sizes)
            }

            let result = Result {
                do {
                    return (target, try sortedEntries(at: target))
                } catch {
                    try token.check()
                    guard let fallback else { throw error }
                    return (fallback, try sortedEntries(at: fallback))
                }
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.listing === token else { return }
                self.listing = nil
                self.pendingDirectory = nil
                switch result {
                case let .success((loaded, items)):
                    self.applyRows(items, in: loaded, showsParent: self.showsParentFolder)
                    if let reveal, let index = items.firstIndex(where: { $0.url.path == reveal.path }) {
                        self.setCursor(index + self.entryOffset, reveal: true)
                    }
                    self.onDirectoryLoaded?(loaded)
                case let .failure(error):
                    self.address.stringValue = self.directory.path
                    self.footer.stringValue = error.localizedDescription
                    self.footer.toolTip = "\(target.path)\n\(error.localizedDescription)"
                }
                self.onChange?()
            }
        }
    }

    private func applyRows(_ items: [FileEntry], in target: URL, showsParent: Bool) {
        cancelRename()
        table.cancelPendingClick()
        lastNameClick = nil
        let changedDirectory = target != directory
        let oldSelection = changedDirectory ? [] : Set(selected)
        let previousDirectory = directory
        let previousCursor = cursorRow.flatMap(location(at:))
        cursorRow = nil
        directory = target
        if changedDirectory { parentDirectory = Self.parent(of: target) }
        showsParentFolder = showsParent
        address.stringValue = target.path
        entries = items
        if changedDirectory {
            _ = endSearch(refresh: false)
        } else {
            updateMatchingRows()
        }

        let offset = entryOffset
        table.reloadData()
        table.selectRowIndexes(
            IndexSet(items.indices.compactMap { index in
                let row = index + offset
                return isAvailable(row) && oldSelection.contains(items[index].url) ? row : nil
            }),
            byExtendingSelection: false
        )
        let preferredCursor = changedDirectory ? previousDirectory : previousCursor
        let restoredCursor: Int?
        if !changedDirectory, let parentRowURL, preferredCursor?.path == parentRowURL.path {
            restoredCursor = 0
        } else {
            restoredCursor = items.firstIndex { $0.url.path == preferredCursor?.path }.map { $0 + offset }
        }
        let startsOnParent = parentRowURL != nil && isAvailable(0) && (changedDirectory || previousCursor == nil)
        let defaultRow = startsOnParent ? 0 : firstAvailableRow
        setCursor(restoredCursor.flatMap { isAvailable($0) ? $0 : nil } ?? defaultRow,
                  reveal: changedDirectory || active)
        if !isLoading { updateFooter() }
    }

    func setShowsParentFolder(_ value: Bool) {
        guard value != showsParentFolder else { return }
        applyRows(entries, in: directory, showsParent: value)
    }

    func cancelLoad() {
        guard isLoading else { return }
        listing?.cancel()
        opening?.cancel()
        listing = nil
        opening = nil
        pendingDirectory = nil
        address.stringValue = directory.path
        footer.stringValue = Localization.text("pane.cancelled")
        footer.toolTip = nil
        onChange?()
    }

    func setShowingHidden(_ value: Bool) {
        showHidden = value
        load()
    }

    func focus() {
        window?.makeFirstResponder(table)
        if cursorRow == nil, !isLoading { setCursor(firstAvailableRow, reveal: true) }
    }

    @objc func goUp() {
        activate()
        if let parentDirectory { load(parentDirectory) }
    }

    @objc private func goToAddress() {
        activate()
        let input = (address.stringValue as NSString).expandingTildeInPath
        guard !input.isEmpty else { address.stringValue = directory.path; return }
        let url = input.hasPrefix("/")
            ? URL(fileURLWithPath: input, isDirectory: true)
            : directory.appendingPathComponent(input, isDirectory: true)
        load(url)
        window?.makeFirstResponder(table)
    }

    @objc private func activate() { onActivate?() }

    private func clickRow(_ event: NSEvent, wasFocused: Bool) {
        let point = table.convert(event.locationInWindow, from: nil)
        let row = table.row(at: point)
        let previousClick = lastNameClick
        let wasCurrent = active && wasFocused && cursorRow == row
        lastNameClick = nil
        activate()
        guard isAvailable(row) else { return }
        setCursor(row)

        if event.clickCount == 2 {
            open(row: row)
            return
        }
        guard event.clickCount == 1, entry(at: row) != nil,
              event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
              hitsName(at: point, row: row) else { return }

        if wasCurrent, let previousClick, event.timestamp - previousClick >= NSEvent.doubleClickInterval {
            beginRename(row: row)
        } else {
            lastNameClick = event.timestamp
        }
    }

    private var allowsContextMenu: Bool {
        search.isHidden && table.numberOfSelectedRows == 0 && editing == nil && !isLoading && canRunFileCommands?() == true
    }

    private func beginDrag(from start: NSEvent, with event: NSEvent) {
        lastNameClick = nil
        let row = table.row(at: table.convert(start.locationInWindow, from: nil))
        guard editing == nil, !isLoading, canRunFileCommands?() == true,
              isAvailable(row), let entry = entry(at: row) else { return }

        let targets = table.selectedRowIndexes.contains(row)
            ? table.selectedRowIndexes.compactMap { isAvailable($0) ? self.entry(at: $0) : nil }
            : [entry]
        activate()
        setCursor(row)
        let side = size.points(28)
        let point = table.convert(event.locationInWindow, from: nil)
        let frame = NSRect(x: point.x - side / 2, y: point.y - side / 2, width: side, height: side)
        let items = targets.map { target in
            let item = NSDraggingItem(pasteboardWriter: FileDragPromise.writer(for: target, using: fileSystem))
            let image = NSImage(systemSymbolName: target.kind.symbol, accessibilityDescription: nil)
            item.setDraggingFrame(frame, contents: image)
            return item
        }
        let session = table.beginDraggingSession(with: items, event: event, source: table)
        session.draggingFormation = .stack
    }

    private func contextMenu(for event: NSEvent) -> NSMenu? {
        guard allowsContextMenu else { return nil }
        let row = table.row(at: table.convert(event.locationInWindow, from: nil))
        guard let entry = entry(at: row) else { return nil }

        lastNameClick = nil
        activate()
        setCursor(row)
        table.window?.makeFirstResponder(table)

        let menu = NSMenu()
        func addItem(_ title: String, action: Selector) {
            let item = menu.addItem(withTitle: Localization.text(title), action: action, keyEquivalent: "")
            item.target = self
            item.representedObject = entry.url
        }
        addItem("command.rename", action: #selector(renameFromContextMenu(_:)))
        addItem("command.trash", action: #selector(trashFromContextMenu(_:)))
        if entry.isBrowsableDirectory {
            menu.addItem(.separator())
            addItem("command.properties", action: #selector(showPropertiesFromContextMenu(_:)))
        }
        return menu
    }

    private func contextTarget(_ sender: NSMenuItem) -> URL? {
        guard allowsContextMenu, let url = sender.representedObject as? URL,
              entries.contains(where: { $0.url == url }) else { return nil }
        return url
    }

    @objc private func renameFromContextMenu(_ sender: NSMenuItem) {
        guard let url = contextTarget(sender), let index = entries.firstIndex(where: { $0.url == url }) else { return }
        beginRename(row: index + entryOffset)
    }

    @objc private func trashFromContextMenu(_ sender: NSMenuItem) {
        if let url = contextTarget(sender) { onTrash?(url) }
    }

    @objc private func showPropertiesFromContextMenu(_ sender: NSMenuItem) {
        if let url = contextTarget(sender) { onProperties?(url) }
    }

    private func hitsName(at point: NSPoint, row: Int) -> Bool {
        let column = table.column(at: point)
        guard table.tableColumns.indices.contains(column),
              table.tableColumns[column].identifier.rawValue == Column.name.rawValue,
              let cell = table.view(atColumn: column, row: row, makeIfNecessary: false) as? NSTableCellView,
              let label = cell.textField else { return false }
        var nameBounds = label.bounds
        nameBounds.size.width = min(nameBounds.width, label.intrinsicContentSize.width)
        return nameBounds.contains(label.convert(point, from: table))
    }

    func openCurrent(inSystem: Bool = false) {
        if let cursorRow { open(row: cursorRow, inSystem: inSystem) }
    }

    private var firstAvailableRow: Int? {
        if let matchingRows { return matchingRows.first }
        if !entries.isEmpty { return entryOffset }
        return parentRowURL == nil ? nil : 0
    }

    private func isAvailable(_ row: Int) -> Bool {
        (0..<rowCount).contains(row) && (matchingRows?.contains(row) ?? true)
    }

    func beginSearch(with text: String) {
        search.isHidden = false
        search.selectText(nil)
        if let editor = search.currentEditor() as? NSTextView {
            editor.insertText(text, replacementRange: NSRange(location: (editor.string as NSString).length, length: 0))
        }
    }

    @discardableResult
    func endSearch(refresh: Bool = true) -> Bool {
        guard !search.isHidden else { return false }
        if ownsSearchFocus { window?.makeFirstResponder(table) }
        search.isHidden = true
        search.stringValue = ""
        matchingRows = nil
        if refresh {
            if cursorRow == nil { setCursor(firstAvailableRow, reveal: true) }
            refreshVisibleRows()
            updateFooter()
            onChange?()
        }
        return true
    }

    private func updateMatchingRows() {
        let query = search.currentEditor()?.string ?? search.stringValue
        guard !search.isHidden, !query.isEmpty else { matchingRows = nil; return }
        let mask = FileNameMask(query)
        let offset = entryOffset
        matchingRows = IndexSet(entries.indices.compactMap { mask.matches(entries[$0].name) ? $0 + offset : nil })
    }

    @objc private func updateSearch() {
        updateMatchingRows()
        if let matchingRows {
            table.selectRowIndexes(table.selectedRowIndexes.intersection(matchingRows), byExtendingSelection: false)
        }
        if cursorRow.map(isAvailable) != true { setCursor(firstAvailableRow, reveal: true) }
        refreshVisibleRows()
        if !isLoading { updateFooter() }
        onChange?()
    }

    private func adjacentRow(to row: Int, direction: Int) -> Int? {
        if let matchingRows {
            return direction > 0 ? matchingRows.integerGreaterThan(row) : matchingRows.integerLessThan(row)
        }
        let next = row + direction
        return (0..<rowCount).contains(next) ? next : nil
    }

    func moveCursor(by offset: Int) {
        let next = cursorRow.flatMap { adjacentRow(to: $0, direction: offset) } ?? cursorRow ?? firstAvailableRow
        setCursor(next, reveal: true)
    }

    func toggleSelectionAndAdvance() -> Bool {
        guard let cursorRow, isAvailable(cursorRow) else { return false }
        if table.selectedRowIndexes.contains(cursorRow) {
            table.deselectRow(cursorRow)
        } else if entry(at: cursorRow) != nil {
            table.selectRowIndexes(IndexSet(integer: cursorRow), byExtendingSelection: true)
        }
        guard let next = adjacentRow(to: cursorRow, direction: 1) else { return false }
        setCursor(next, reveal: true)
        return true
    }

    @discardableResult
    func clearSelection() -> Bool {
        guard table.numberOfSelectedRows > 0 else { return false }
        table.deselectAll(nil)
        return true
    }

    private func setCursor(_ row: Int?, reveal: Bool = false) {
        let previous = cursorRow
        cursorRow = row
        updateCursorAppearance(at: previous)
        updateCursorAppearance(at: row)
        if reveal, let row { table.scrollRowToVisible(row) }
        if previous != row {
            lastNameClick = nil
            onChange?()
        }
    }

    private func updateCursorAppearance(at row: Int?) {
        guard let row, (0..<rowCount).contains(row),
              let view = table.rowView(atRow: row, makeIfNecessary: false) as? CursorRowView else { return }
        view.showsCursor = active && row == cursorRow
    }

    private func open(row: Int, inSystem: Bool = false) {
        guard isAvailable(row), !isLoading else { return }
        guard let entry = entry(at: row) else {
            goUp()
            return
        }
        if entry.opensInPanel && (!inSystem || entry.kind == .folder) {
            load(entry.url)
        } else {
            openInSystem(entry.url)
        }
    }

    private func openInSystem(_ url: URL) {
        let token = Cancellation()
        opening = token
        footer.stringValue = Localization.text("pane.opening")
        footer.toolTip = url.path
        onChange?()
        let fileSystem = self.fileSystem
        worker.async { [weak self] in
            let result = Result { try fileSystem.localURLForOpening(url, cancellation: token) }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.opening === token else { return }
                self.opening = nil
                switch result {
                case let .success(local):
                    self.updateFooter()
                    NSWorkspace.shared.open(local, configuration: NSWorkspace.OpenConfiguration())
                case let .failure(error):
                    self.footer.stringValue = error.localizedDescription
                    self.footer.toolTip = "\(url.path)\n\(error.localizedDescription)"
                }
                self.onChange?()
            }
        }
    }

    func renameSelection() {
        guard operationTargetCount == 1, let row = table.selectedRowIndexes.first ?? cursorRow else { return }
        beginRename(row: row)
    }

    private func beginRename(row: Int) {
        guard editing == nil, !isLoading, isAvailable(row), let entry = entry(at: row),
              canRunFileCommands?() == true else { return }
        table.scrollRowToVisible(row)
        guard let column = table.tableColumns.firstIndex(where: { $0.identifier.rawValue == Column.name.rawValue }),
              let cell = table.view(atColumn: column, row: row, makeIfNecessary: true) as? NSTableCellView,
              let label = cell.textField else { return }
        let field = NSTextField(string: entry.name)
        field.isEditable = true
        field.isSelectable = true
        field.cell?.allowsUndo = true
        field.isBordered = true
        field.drawsBackground = true
        field.font = .systemFont(ofSize: size.points(13))
        field.delegate = self
        field.target = self
        field.action = #selector(commitRename)
        field.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(field)
        NSLayoutConstraint.activate([
            field.leadingAnchor.constraint(equalTo: cell.leadingAnchor),
            field.trailingAnchor.constraint(equalTo: cell.trailingAnchor),
            field.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
        ])
        label.isHidden = true
        editing = (entry, field, label)
        field.selectText(nil)
        if let editor = field.currentEditor() {
            let stem = entry.isBrowsableDirectory ? editor.string : FileName.stem(of: editor.string)
            editor.selectedRange = NSRange(location: 0, length: (stem as NSString).length)
        } else {
            cancelRename()
        }
    }

    @objc private func commitRename() {
        guard let editing else { return }
        let name = editing.field.currentEditor()?.string ?? editing.field.stringValue
        cancelRename()
        // Let the field editor finish its Return handling before restoring
        // the table as first responder.
        DispatchQueue.main.async { [weak self] in self?.focus() }
        onRename?(editing.entry.url, name)
    }

    @discardableResult
    func cancelRename() -> Bool {
        guard let editing else { return false }
        self.editing = nil
        if editing.field.currentEditor() != nil { window?.makeFirstResponder(table) }
        editing.field.removeFromSuperview()
        editing.label.isHidden = false
        return true
    }

    func controlTextDidBeginEditing(_ notification: Notification) { activate() }

    func controlTextDidChange(_ notification: Notification) {
        if (notification.object as? NSTextField) === search { updateSearch() }
    }

    func tableView(_ tableView: NSTableView, selectionIndexesForProposedSelection indexes: IndexSet) -> IndexSet {
        var selectable = matchingRows.map { indexes.intersection($0) } ?? indexes
        if parentRowURL != nil { selectable.remove(0) }
        return selectable
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        guard let editing, (notification.object as? NSTextField) === editing.field else { return }
        let movement = notification.userInfo?["NSTextMovement"] as? Int
        if movement == NSTextMovement.return.rawValue { commitRename() }
        else { cancelRename() }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if control === editing?.field, selector == #selector(NSResponder.cancelOperation(_:)) {
            return cancelRename()
        }
        return false
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rowCount }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        let identifier = NSUserInterfaceItemIdentifier("fileRow")
        let view = (tableView.makeView(withIdentifier: identifier, owner: nil) as? CursorRowView) ?? CursorRowView()
        view.identifier = identifier
        view.palette = palette
        view.isAlternate = row.isMultiple(of: 2) == false
        view.isFilteredOut = !isAvailable(row)
        view.showsCursor = active && row == cursorRow
        return view
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        if let editing, operationTargets != [editing.entry.url] { cancelRename() }
        if !isLoading { updateFooter() }
        onChange?()
    }

    private func updateFooter() {
        footer.stringValue = Localization.text("pane.selection", entries.count, table.numberOfSelectedRows)
        footer.toolTip = nil
    }

    func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
        guard let sort = tableView.sortDescriptors.first, let key = sort.key,
              let column = Column(rawValue: key) else { return }
        sortColumn = column
        ascending = sort.ascending
        table.headerView?.needsDisplay = true
        load()
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let tableColumn, let column = Column(rawValue: tableColumn.identifier.rawValue) else { return nil }
        let entry = entry(at: row)
        let filtered = !isAvailable(row)
        let hidden = entry?.isHidden == true
        let tint = filtered ? palette.filteredText : (hidden ? palette.hidden : palette.foreground(for: entry?.kind ?? .folder))
        let identifier = tableColumn.identifier
        if column == .icon {
            let view = (tableView.makeView(withIdentifier: identifier, owner: nil) as? NSImageView) ?? NSImageView()
            view.identifier = identifier
            view.image = NSImage(systemSymbolName: entry?.kind.symbol ?? "arrow.up", accessibilityDescription: nil)
            view.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: size.points(13), weight: .regular)
            view.contentTintColor = tint
            return view
        }

        let cell = (tableView.makeView(withIdentifier: identifier, owner: nil) as? NSTableCellView) ?? makeTextCell(identifier)
        guard let label = cell.textField else { return cell }
        switch column {
        case .name: label.stringValue = entry?.name ?? ".."
        case .size:
            label.stringValue = entry.map { item in
                let bytes = item.isBrowsableDirectory ? folderSizes.size(at: item.url) : item.size
                return bytes?.formatted(sizeFormat) ?? "—"
            } ?? ""
        case .date: label.stringValue = entry.map { $0.modified.map(dateFormatter.string(from:)) ?? "—" } ?? ""
        case .icon: break
        }
        label.alignment = column == .size ? .right : .left
        label.font = column == .name ? .systemFont(ofSize: size.points(13))
            : .monospacedDigitSystemFont(ofSize: size.points(11), weight: .regular)
        label.textColor = filtered || column == .name || hidden ? tint : palette.metadata
        return cell
    }

    private func makeTextCell(_ identifier: NSUserInterfaceItemIdentifier) -> NSTableCellView {
        let cell = NSTableCellView()
        cell.identifier = identifier
        let label = NSTextField(labelWithString: "")
        label.lineBreakMode = .byTruncatingMiddle
        label.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(label)
        cell.textField = label
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 3),
            label.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -5),
            label.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
        ])
        return cell
    }

    nonisolated private static func sorted(
        _ entries: [FileEntry], showingHidden: Bool, revealing: URL?, by column: Column, ascending: Bool,
        folderSizes: [URL: Int64]
    ) -> [FileEntry] {
        func size(of entry: FileEntry) -> Int64 {
            guard entry.isBrowsableDirectory, !folderSizes.isEmpty else { return entry.size ?? -1 }
            return folderSizes[entry.url] ?? -1
        }
        return entries.filter { showingHidden || !$0.isHidden || $0.url.path == revealing?.path }.sorted { left, right in
            let leftFolder = left.kind == .folder
            let rightFolder = right.kind == .folder
            if leftFolder != rightFolder { return leftFolder }
            if column == .name {
                let leftDot = left.name.hasPrefix(".")
                let rightDot = right.name.hasPrefix(".")
                if leftDot != rightDot { return !leftDot }
            }
            let comparison: ComparisonResult
            switch column {
            case .size: comparison = size(of: left).compare(size(of: right))
            case .date: comparison = (left.modified ?? .distantPast).compare(right.modified ?? .distantPast)
            case .name, .icon: comparison = .orderedSame
            }
            let order = comparison == .orderedSame ? left.name.localizedStandardCompare(right.name) : comparison
            return ascending ? order == .orderedAscending : order == .orderedDescending
        }
    }
}

private final class FileHeaderCell: NSTableHeaderCell {
    var foreground = NSColor.labelColor
    var sortKey: String?

    override func drawInterior(withFrame cellFrame: NSRect, in controlView: NSView) {
        guard !stringValue.isEmpty else { return }
        let typeface = font ?? .systemFont(ofSize: 11, weight: .semibold)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        let title = NSAttributedString(string: stringValue, attributes: [
            .font: typeface,
            .foregroundColor: foreground,
            .paragraphStyle: paragraph
        ])
        let height = ceil(title.size().height)
        let leading = max(4, floor(typeface.pointSize * 0.35))
        let sort = (controlView as? NSTableHeaderView)?.tableView?.sortDescriptors.first
        let sorted = sort?.key == sortKey
        let arrowInset = max(18, typeface.pointSize + leading)
        let available = max(0, cellFrame.width - 2 * leading - (sorted ? arrowInset : 0))
        let textFrame = NSRect(x: cellFrame.minX + leading, y: floor(cellFrame.midY - height / 2),
                               width: available, height: height)
        title.draw(in: textFrame)
        if sorted, let sort {
            let x = cellFrame.maxX - arrowInset / 2
            let y = cellFrame.midY
            let radius = max(3, typeface.pointSize * 0.28)
            let direction: CGFloat = sort.ascending == controlView.isFlipped ? 1 : -1
            let arrow = NSBezierPath()
            arrow.move(to: NSPoint(x: x - radius, y: y + direction * radius / 2))
            arrow.line(to: NSPoint(x: x, y: y - direction * radius / 2))
            arrow.line(to: NSPoint(x: x + radius, y: y + direction * radius / 2))
            arrow.lineWidth = max(1, typeface.pointSize / 11)
            foreground.setStroke()
            arrow.stroke()
        }
    }
}

private final class FileTableView: NSTableView {
    private static let dragThreshold: CGFloat = 4
    var onClick: ((NSEvent, Bool) -> Void)?
    var onContextMenu: ((NSEvent) -> NSMenu?)?
    var onDrag: ((NSEvent, NSEvent) -> Void)?
    private var pendingClick: (event: NSEvent, wasFocused: Bool)?

    override func menu(for event: NSEvent) -> NSMenu? {
        onContextMenu?(event)
    }

    override func rightMouseDown(with event: NSEvent) {
        if let menu = menu(for: event) { NSMenu.popUpContextMenu(menu, with: event, for: self) }
    }

    override func mouseDown(with event: NSEvent) {
        pendingClick = nil
        if event.modifierFlags.contains(.control) {
            rightMouseDown(with: event)
            return
        }
        let wasFocused = window?.firstResponder === self
        window?.makeFirstResponder(self)
        pendingClick = (event, wasFocused)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let click = pendingClick else { return }
        let dx = event.locationInWindow.x - click.event.locationInWindow.x
        let dy = event.locationInWindow.y - click.event.locationInWindow.y
        guard dx * dx + dy * dy >= Self.dragThreshold * Self.dragThreshold else { return }
        pendingClick = nil
        onDrag?(click.event, event)
    }

    override func mouseUp(with event: NSEvent) {
        guard let click = pendingClick else { return }
        pendingClick = nil
        onClick?(click.event, click.wasFocused)
    }

    func cancelPendingClick() { pendingClick = nil }
}

private final class CursorRowView: NSTableRowView {
    var isFilteredOut = false { didSet { if oldValue != isFilteredOut { needsDisplay = true } } }
    var showsCursor = false { didSet { if oldValue != showsCursor { needsDisplay = true } } }
    var isAlternate = false { didSet { if oldValue != isAlternate { needsDisplay = true } } }
    var palette = FilePalette(dark: false, highContrast: false) {
        didSet { if oldValue != palette { needsDisplay = true } }
    }

    override func drawBackground(in dirtyRect: NSRect) {
        (isFilteredOut ? palette.filteredBackground : (isAlternate ? palette.alternate : palette.row)).setFill()
        dirtyRect.fill()
    }

    override func drawSelection(in dirtyRect: NSRect) {
        palette.marked.setFill()
        dirtyRect.fill()
        palette.cursor.setFill()
        NSRect(x: bounds.minX, y: bounds.minY, width: 3, height: bounds.height).fill()
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard showsCursor else { return }
        palette.cursor.setStroke()
        let lineWidth: CGFloat = palette.highContrast ? 2 : 1
        let outline = NSBezierPath(rect: bounds.insetBy(dx: lineWidth / 2, dy: lineWidth / 2))
        outline.lineWidth = lineWidth
        outline.stroke()
    }
}

private extension Int64 {
    func compare(_ other: Int64) -> ComparisonResult {
        if self == other { return .orderedSame }
        return self < other ? .orderedAscending : .orderedDescending
    }
}

private extension FileKind {
    var symbol: String {
        switch self {
        case .folder: return "folder"
        case .symbolicLink: return "link"
        case .document: return "doc.text"
        case .image: return "photo"
        case .media: return "play.rectangle"
        case .archive: return "archivebox"
        case .code: return "chevron.left.forwardslash.chevron.right"
        case .application: return "app"
        case .other: return "doc"
        }
    }
}
