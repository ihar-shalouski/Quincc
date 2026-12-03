import AppKit
import XFilesCore
import XFilesMac

@MainActor
final class Commander: NSObject, NSApplicationDelegate, NSMenuItemValidation {
    private enum Command: Int, CaseIterable {
        case rename, preview, copy, move, createDirectory, trash, undo, cancel

        var title: String {
            switch self {
            case .preview: return Localization.text("command.preview")
            case .rename: return Localization.text("command.rename")
            case .copy: return Localization.text("command.copy")
            case .move: return Localization.text("command.move")
            case .createDirectory: return Localization.text("command.createDirectory")
            case .trash: return Localization.text("command.trash")
            case .undo: return Localization.text("command.undo")
            case .cancel: return Localization.text("command.stop")
            }
        }

        var shortcut: String {
            switch self {
            case .preview: return "F3"
            case .rename: return "F2"
            case .copy: return "F5"
            case .move: return "F6"
            case .createDirectory: return "F7"
            case .trash: return "F8 / ⌘⌫"
            case .undo: return "⌘Z"
            case .cancel: return "Esc"
            }
        }

        var symbol: String {
            switch self {
            case .rename: return "pencil"
            case .preview: return "eye"
            case .copy: return "doc.on.doc"
            case .move: return "arrow.right"
            case .createDirectory: return "folder.badge.plus"
            case .trash: return "trash"
            case .undo: return "arrow.uturn.backward"
            case .cancel: return "stop.fill"
            }
        }
    }

    private let operations: FileOperations
    private let fileSystem: any FileSystem
    private let folderSizes: FolderSizeCache
    private var preview: PreviewWindow?
    private var properties: PropertiesWindow?
    private var fileSearch: SearchWindow?
    private let left: FilePane
    private let right: FilePane
    private static let panePathKeys = ["navigation.leftPath", "navigation.rightPath"]
    private var activeIndex = 0
    private var active: FilePane { activeIndex == 0 ? left : right }
    private var opposite: FilePane { activeIndex == 0 ? right : left }
    private let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 1080, height: 660),
        styleMask: [.titled, .closable, .miniaturizable, .resizable],
        backing: .buffered, defer: false
    )
    private let status = NSTextField(labelWithString: Localization.text("status.ready"))
    private let details = NSButton(title: Localization.text("status.details"), target: nil, action: nil)
    private let spinner = NSProgressIndicator()
    private let commandBar = NSStackView()
    private var buttons: [Command: CommandButton] = [:]
    private var current: Cancellation?
    private weak var conflictSheet: NSWindow?
    private var stopButtonTask: Task<Void, Never>?
    private static let stopButtonDelay: UInt64 = 200_000_000
    private var canUndo = false
    private var issues: [OperationIssue] = []
    private var keyMonitor: Any?
    private var appearanceObserver: NSObjectProtocol?
    private var spaceReachedEnd = false

    private var preferences: AppPreferences
    private var settings: SettingsWindow?
    private let root = AppearanceRootView()
    private var layoutMetrics: [(NSLayoutConstraint, CGFloat)] = []
    private var stackSpacings: [(NSStackView, CGFloat)] = []
    private var palette: FilePalette?

    init(fileSystem: any FileSystem) {
        self.fileSystem = fileSystem
        let preferences = AppPreferences.load()
        self.preferences = preferences
        operations = FileOperations(fileSystem: fileSystem)
        let home = FileManager.default.homeDirectoryForCurrentUser
        let folderSizes = FolderSizeCache(capacity: preferences.folderCacheCapacity)
        self.folderSizes = folderSizes
        left = FilePane(fileSystem: fileSystem, folderSizes: folderSizes, directory: home, label: Localization.text("pane.left"))
        right = FilePane(fileSystem: fileSystem, folderSizes: folderSizes, directory: home, label: Localization.text("pane.right"))
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        configureMenu()
        configureWindow()
        applyNavigationSettings()
        applyAppearance()
        applyInterfaceSize()
        appearanceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.applyAppearance() }
        }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
            if event.keyCode == 6, let text = event.window?.firstResponder as? NSTextView, text.isEditable {
                if modifiers == .command {
                    if !event.isARepeat { text.undoManager?.undo() }
                    return nil
                }
                if modifiers == [.command, .shift] {
                    if !event.isARepeat { text.undoManager?.redo() }
                    return nil
                }
            }
            if let search = self.fileSearch, event.window === search.window, event.keyCode == 53, modifiers.isEmpty {
                search.handleEscape()
                return nil
            }
            if let target = event.window, (target === self.preview?.window || target === self.properties?.window),
               event.keyCode == 53, modifiers.isEmpty {
                target.performClose(nil)
                return nil
            }
            guard event.window === self.window, self.window.attachedSheet == nil else { return event }
            return self.handle(event) ? nil : event
        }
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        selectPane(0)
        for (pane, key) in zip([left, right], Self.panePathKeys) {
            pane.restoreDirectory(UserDefaults.standard.string(forKey: key))
        }
        left.focus()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard current == nil else { return .terminateNow }
        current?.cancel()
        Task {
            await operations.discardHistory()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        current?.cancel()
        resetStopButton()
        if let appearanceObserver { NSWorkspace.shared.notificationCenter.removeObserver(appearanceObserver) }
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
    }

    private func configureWindow() {
        window.title = "Quinnc"

        for (index, pane) in [left, right].enumerated() {
            pane.onActivate = { [weak self] in self?.selectPane(index) }
            pane.onChange = { [weak self] in self?.updateCommands() }
            let pathKey = Self.panePathKeys[index]
            pane.onDirectoryLoaded = { url in
                let defaults = UserDefaults.standard
                if defaults.string(forKey: pathKey) != url.path {
                    defaults.set(url.path, forKey: pathKey)
                }
            }
            pane.canRunFileCommands = { [weak self] in
                guard let self else { return false }
                return self.current == nil && self.window.attachedSheet == nil
            }
            pane.onRename = { [weak self] source, name in self?.start(.action(.rename(source, name: name)), label: Localization.text("progress.rename")) }
            pane.onTrash = { [weak self] url in self?.confirmTrash([url]) }
            pane.onProperties = { [weak self] url in self?.showProperties(for: url) }
        }

        let panes = NSStackView(views: [left, right])
        panes.distribution = .fillEqually
        panes.alignment = .height
        panes.spacing = 10

        commandBar.orientation = .horizontal
        commandBar.distribution = .fillProportionally
        commandBar.alignment = .centerY
        for command in Command.allCases {
            let button = CommandButton(label: command.title, shortcut: command.shortcut, symbol: command.symbol)
            button.target = self
            button.action = #selector(clickCommand(_:))
            button.tag = command.rawValue
            if command == .cancel { button.isEnabled = false }
            buttons[command] = button
            commandBar.addArrangedSubview(button)
        }

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        details.bezelStyle = .texturedRounded
        details.target = self
        details.action = #selector(showDetails)
        details.isHidden = true
        status.font = .systemFont(ofSize: 12)
        status.textColor = .secondaryLabelColor
        status.lineBreakMode = .byTruncatingTail
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let statusBar = NSStackView(views: [spinner, status, details])
        statusBar.spacing = 6

        root.wantsLayer = true
        root.appearanceDidChange = { [weak self] in self?.applyPalette() }
        let separator = NSBox.separator()
        let content = NSStackView(views: [panes, statusBar, separator, commandBar])
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 10
        content.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(content)
        layoutMetrics = [
            (content.leadingAnchor.constraint(equalTo: root.leadingAnchor), 12),
            (root.trailingAnchor.constraint(equalTo: content.trailingAnchor), 12),
            (content.topAnchor.constraint(equalTo: root.topAnchor), 10),
            (root.bottomAnchor.constraint(equalTo: content.bottomAnchor), 9),
            (spinner.widthAnchor.constraint(equalToConstant: 16), 16),
            (spinner.heightAnchor.constraint(equalToConstant: 16), 16)
        ]
        for (constraint, points) in layoutMetrics { constraint.constant = points }
        NSLayoutConstraint.activate(layoutMetrics.map(\.0))
        NSLayoutConstraint.activate([
            panes.widthAnchor.constraint(equalTo: content.widthAnchor),
            separator.widthAnchor.constraint(equalTo: content.widthAnchor),
            commandBar.widthAnchor.constraint(equalTo: content.widthAnchor),
            statusBar.widthAnchor.constraint(lessThanOrEqualTo: content.widthAnchor)
        ])
        window.contentView = root
        stackSpacings = [(panes, 10), (commandBar, 8), (statusBar, 6), (content, 10)]
    }

    @objc private func showSettings() {
        let panel = settings ?? SettingsWindow(preferences: preferences) { [weak self] value in
            self?.setPreferences(value)
        }
        settings = panel
        panel.apply(preferences)
        if let palette { panel.applyPalette(palette) }
        panel.showWindow(nil)
        panel.window?.makeKeyAndOrderFront(nil)
    }

    private func setPreferences(_ value: AppPreferences) {
        guard value != preferences else { return }
        let previous = preferences
        preferences = value
        value.save()
        if previous.scheme != value.scheme { applyAppearance() }
        if previous.size != value.size { applyInterfaceSize() }
        if previous.showsParentFolder != value.showsParentFolder { applyNavigationSettings() }
        if previous.folderCacheLimit != value.folderCacheLimit, folderSizes.setCapacity(value.folderCacheCapacity) {
            left.refreshFolderSizes()
            right.refreshFolderSizes()
        }
        settings?.apply(value)
    }

    private func applyNavigationSettings() {
        left.setShowsParentFolder(preferences.showsParentFolder)
        right.setShowsParentFolder(preferences.showsParentFolder)
    }

    private func applyAppearance() {
        let systemContrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        NSApp.appearance = preferences.scheme.appearance(increasedContrast: systemContrast)
        applyPalette()
    }

    private func applyPalette() {
        let appearance = root.effectiveAppearance
        let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let high = preferences.scheme == .highContrast || NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        let next = FilePalette(dark: dark, highContrast: high)
        guard palette != next else { return }
        palette = next
        root.layer?.backgroundColor = next.chrome.cgColor
        status.textColor = next.metadata
        left.applyPalette(next)
        right.applyPalette(next)
        settings?.applyPalette(next)
        preview?.applyPalette(next)
        properties?.applyPalette(next)
        fileSearch?.applyPalette(next)
    }

    private func applyInterfaceSize() {
        let size = preferences.size
        for (constraint, points) in layoutMetrics { constraint.constant = size.points(points) }
        for (view, spacing) in stackSpacings { view.spacing = size.points(spacing) }
        for button in buttons.values { button.applySize(size) }
        details.controlSize = size.controlSize
        details.font = .systemFont(ofSize: size.points(13))
        spinner.controlSize = size == .mini || size == .standard ? .small : .regular
        status.font = .systemFont(ofSize: size.points(12))
        left.applySize(size)
        right.applySize(size)
        preview?.applySize(size)
        properties?.applySize(size)
        fileSearch?.applySize(size)

        let commandWidth = buttons.values.reduce(CGFloat(0)) { $0 + $1.intrinsicContentSize.width }
            + CGFloat(max(0, buttons.count - 1)) * commandBar.spacing + 2 * size.points(12)
        let requestedWidth = max(size.points(760), ceil(commandWidth))
        let width = min(requestedWidth, window.screen?.visibleFrame.width ?? requestedWidth)
        let minimum = NSSize(width: width, height: size.points(350))
        window.contentMinSize = minimum
        if let current = window.contentView?.bounds.size, current.width < minimum.width || current.height < minimum.height {
            window.setContentSize(NSSize(width: max(current.width, minimum.width),
                                         height: max(current.height, minimum.height)))
        }
    }

    private func configureMenu() {
        let menu = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: Localization.text("menu.about"), action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        let settingsItem = appMenu.addItem(withTitle: Localization.text("menu.settings"), action: #selector(showSettings), keyEquivalent: ",")
        settingsItem.target = self
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: Localization.text("menu.quit"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        menu.addItem(appItem)

        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: Localization.text("menu.edit"))
        let undo = editMenu.addItem(withTitle: Localization.text("command.undo"), action: #selector(undoCommand), keyEquivalent: "z")
        undo.target = self
        let redo = editMenu.addItem(withTitle: Localization.text("command.redo"), action: #selector(redoCommand), keyEquivalent: "z")
        redo.target = self
        redo.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: Localization.text("menu.cut"), action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: Localization.text("menu.copy"), action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: Localization.text("menu.paste"), action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: Localization.text("menu.selectAll"), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenu.addItem(.separator())
        let find = editMenu.addItem(withTitle: Localization.text("search.menu"), action: #selector(findFiles), keyEquivalent: "f")
        find.target = self
        find.keyEquivalentModifierMask = [.command]
        editItem.submenu = editMenu
        menu.addItem(editItem)

        let viewItem = NSMenuItem()
        let viewMenu = NSMenu(title: Localization.text("menu.view"))
        let refresh = viewMenu.addItem(withTitle: Localization.text("menu.refresh"), action: #selector(refreshPanels), keyEquivalent: "r")
        refresh.target = self
        let hidden = viewMenu.addItem(withTitle: Localization.text("menu.hidden"), action: #selector(toggleHidden(_:)), keyEquivalent: ".")
        hidden.target = self
        hidden.state = .on
        viewItem.submenu = viewMenu
        menu.addItem(viewItem)
        NSApp.mainMenu = menu
    }

    private var focusedText: NSTextView? { NSApp.keyWindow?.firstResponder as? NSTextView }

    @objc private func undoCommand() {
        if let text = focusedText {
            if text.isEditable { text.undoManager?.undo() }
        } else if NSApp.keyWindow === window, window.attachedSheet == nil {
            run(.undo)
        }
    }

    @objc private func redoCommand() {
        if let text = focusedText, text.isEditable { text.undoManager?.redo() }
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(undoCommand):
            if let text = focusedText { return text.isEditable && text.undoManager?.canUndo == true }
            return NSApp.keyWindow === window && window.attachedSheet == nil && isEnabled(.undo)
        case #selector(redoCommand):
            return focusedText?.isEditable == true && focusedText?.undoManager?.canRedo == true
        case #selector(findFiles):
            return NSApp.keyWindow === window && window.attachedSheet == nil && !active.isLoading
        default: return true
        }
    }

    @objc private func findFiles() {
        guard window.attachedSheet == nil, !active.isLoading else { return }
        let pane = active
        let panel = fileSearch ?? SearchWindow(fileSystem: fileSystem)
        fileSearch = panel
        if let palette { panel.applyPalette(palette) }
        panel.applySize(preferences.size)
        panel.show(from: pane.directory) { [weak self, weak pane] url in
            guard let self, let pane else { return }
            self.window.makeKeyAndOrderFront(nil)
            self.selectPane(pane === self.left ? 0 : 1)
            pane.reveal(url)
            pane.focus()
        }
    }

    @objc private func refreshPanels() {
        left.load()
        right.load()
    }

    @objc private func toggleHidden(_ sender: NSMenuItem) {
        sender.state = sender.state == .on ? .off : .on
        left.setShowingHidden(sender.state == .on)
        right.setShowingHidden(sender.state == .on)
    }

    private func selectPane(_ index: Int) {
        activeIndex = index
        left.active = index == 0
        right.active = index == 1
        updateCommands()
    }

    private func updateCommands() {
        for (command, button) in buttons where command != .cancel {
            button.isEnabled = isEnabled(command)
        }
        updateStopButton()
    }

    private func updateStopButton() {
        guard isEnabled(.cancel) else {
            resetStopButton()
            return
        }
        guard let button = buttons[.cancel], !button.isEnabled, stopButtonTask == nil else { return }
        stopButtonTask = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: Self.stopButtonDelay)
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            self.stopButtonTask = nil
            self.buttons[.cancel]?.isEnabled = self.isEnabled(.cancel)
        }
    }

    private func resetStopButton() {
        stopButtonTask?.cancel()
        stopButtonTask = nil
        buttons[.cancel]?.isEnabled = false
    }

    private func isEnabled(_ command: Command) -> Bool {
        if command == .cancel {
            if let current { return !current.isCancelled }
            return left.isLoading || right.isLoading
        }
        guard current == nil else { return false }
        if command == .undo { return canUndo }
        guard !active.isLoading else { return false }
        let count = active.operationTargetCount
        switch command {
        case .preview: return active.previewTarget != nil
        case .rename: return count == 1
        case .createDirectory: return true
        case .copy, .move: return count > 0 && !opposite.isLoading
        case .trash: return count > 0
        case .undo, .cancel: return false
        }
    }

    @objc private func clickCommand(_ sender: NSButton) {
        if let command = Command(rawValue: sender.tag) { run(command) }
    }

    private func run(_ command: Command) {
        guard window.attachedSheet == nil, isEnabled(command) else { return }
        switch command {
        case .preview: showPreview()
        case .rename: active.renameSelection()
        case .copy: confirmTransfer(.copy)
        case .move: confirmTransfer(.move)
        case .createDirectory:
            let directory = active.directory
            FileDialogs.confirmNewFolder(in: window, size: preferences.size) { [weak self] name in
                self?.start(.action(.createDirectory(in: directory, name: name)),
                            label: Localization.text("progress.createDirectory"))
            }
        case .trash: confirmTrash(active.operationTargets)
        case .undo: start(.undo, label: Localization.text("progress.undo"))
        case .cancel:
            if let current {
                current.cancel()
                status.stringValue = Localization.text("progress.stopping")
            } else {
                left.cancelLoad()
                right.cancelLoad()
            }
            updateCommands()
        }
    }

    private func showPreview() {
        guard let target = active.previewTarget else { return }
        let viewer = preview ?? PreviewWindow(fileSystem: fileSystem)
        preview = viewer
        if let palette { viewer.applyPalette(palette) }
        viewer.applySize(preferences.size)
        viewer.showPreview(of: target)
    }

    private func confirmTrash(_ sources: [URL]) {
        FileDialogs.confirmTrash(sources, in: window, size: preferences.size) { [weak self] in
            self?.start(.action(.trash(sources)), label: Localization.text("progress.trash"))
        }
    }

    private func showProperties(for url: URL) {
        let panel: PropertiesWindow
        if let properties {
            panel = properties
        } else {
            panel = PropertiesWindow(fileSystem: fileSystem, folderSizes: folderSizes)
            panel.onFolderSizesChanged = { [weak self] in
                self?.left.refreshFolderSizes()
                self?.right.refreshFolderSizes()
            }
            properties = panel
        }
        if let palette { panel.applyPalette(palette) }
        panel.applySize(preferences.size)
        panel.showProperties(for: url)
    }

    private func confirmTransfer(_ transfer: FileDialogs.Transfer) {
        let sources = active.operationTargets
        FileDialogs.confirmTransfer(transfer, sources: sources, directory: opposite.directory, in: window, size: preferences.size) {
            [weak self] action in
            self?.start(.action(action), label: transfer.progress, handlesConflicts: true)
        }
    }

    private func start(_ request: OperationRequest, label: String, handlesConflicts: Bool = false) {
        guard current == nil else { return }
        resetStopButton()
        let token = Cancellation()
        current = token
        status.stringValue = Localization.text("progress.start", label)
        status.toolTip = nil
        details.isHidden = true
        spinner.startAnimation(nil)
        updateCommands()
        let resolver: (@Sendable (TransferConflict) -> ConflictDecision)?
        if handlesConflicts {
            resolver = { [weak self] conflict in
                let reply = ConflictReply()
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.current === token, !token.isCancelled else {
                        reply.resolve(ConflictDecision(.stop))
                        return
                    }
                    self.conflictSheet = FileDialogs.transferConflict(conflict, in: self.window, size: self.preferences.size) {
                        [weak self] decision in
                        self?.conflictSheet = nil
                        reply.resolve(decision)
                    }
                }
                return reply.wait(cancellation: token)
            }
        } else {
            resolver = nil
        }
        Task { [self] in
            let report = await operations.perform(request, cancellation: token, resolveConflict: resolver) { [weak self] item, total, name in
                guard item == 1 || item == total || item.isMultiple(of: max(1, total / 100)) else { return }
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.current === token, !token.isCancelled else { return }
                    self.status.stringValue = Localization.text("progress.item", label, item, total, name)
                    self.status.toolTip = name
                }
            }
            if let conflictSheet { window.endSheet(conflictSheet, returnCode: .cancel) }
            current = nil
            resetStopButton()
            canUndo = report.canUndo
            issues = report.issues
            spinner.stopAnimation(nil)
            status.toolTip = issues.first?.message
            details.isHidden = issues.isEmpty
            let result = report.cancelled ? Localization.text("status.stopped") : Localization.text("status.ready")
            status.stringValue = issues.isEmpty
                ? Localization.text("status.completed", result, report.completed)
                : Localization.text("status.completedWithErrors", result, report.completed, issues.count)
            if report.skipped > 0 {
                status.stringValue += Localization.text("status.skipped", report.skipped)
            }
            refreshPanels()
            updateCommands()
        }
    }

    @objc private func showDetails() {
        let alert = NSAlert()
        alert.messageText = Localization.text("error.title")
        let text = issues.map { "\($0.url.path)\n\($0.message)" }.joined(separator: "\n\n")
        let size = preferences.size
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: size.points(470), height: size.points(145)))
        let view = NSTextView(frame: scroll.bounds)
        view.string = text
        view.isEditable = false
        view.font = .monospacedSystemFont(ofSize: size.points(12), weight: .regular)
        view.isVerticallyResizable = true
        view.autoresizingMask = [.width]
        view.textContainer?.widthTracksTextView = true
        scroll.hasVerticalScroller = true
        scroll.documentView = view
        alert.accessoryView = scroll
        alert.addButton(withTitle: Localization.text("dialog.close"))
        alert.beginSheetModal(for: window)
    }

    private func handle(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        let typing = window.firstResponder is NSTextView
        if event.keyCode == 53, modifiers.isEmpty {
            if left.cancelRename() || right.cancelRename() { return true }
            if (active.ownsTableFocus || active.ownsSearchFocus) && active.endSearch() { return true }
            if typing { return false }
            let cleared = active.clearSelection()
            if isEnabled(.cancel) { run(.cancel); return true }
            if cleared { return true }
        }
        if active.ownsSearchFocus {
            if modifiers.isEmpty && (event.keyCode == 125 || event.keyCode == 126) {
                active.moveCursor(by: event.keyCode == 125 ? 1 : -1)
                return true
            }
            if (modifiers.isEmpty || modifiers == .shift) && (event.keyCode == 36 || event.keyCode == 76) {
                if !event.isARepeat { active.openCurrent(inSystem: modifiers == .shift) }
                return true
            }
        }
        guard !typing else { return false }
        if modifiers == .command {
            switch event.keyCode {
            case 51: if !event.isARepeat { run(.trash) }; return true
            case 126: active.goUp(); return true
            default: return false
            }
        }
        if modifiers == .shift && (event.keyCode == 36 || event.keyCode == 76), active.ownsTableFocus {
            if !event.isARepeat { active.openCurrent(inSystem: true) }
            return true
        }
        if (modifiers.isEmpty || modifiers == .shift), active.ownsTableFocus,
           let text = event.characters, let first = text.first,
           first.isLetter || first.isNumber || first == "." {
            active.beginSearch(with: text)
            return true
        }
        guard modifiers.isEmpty || modifiers == .shift && event.keyCode == 48 else { return false }
        switch event.keyCode {
        case 48:
            selectPane(1 - activeIndex)
            active.focus()
        case 36, 76, 124:
            guard active.ownsTableFocus else { return false }
            if !event.isARepeat { active.openCurrent() }
        case 51, 123, 49, 125, 126:
            guard active.ownsTableFocus else { return false }
            switch event.keyCode {
            case 51, 123: active.goUp()
            case 49:
                if !event.isARepeat || !spaceReachedEnd {
                    spaceReachedEnd = !active.toggleSelectionAndAdvance()
                }
            case 125: active.moveCursor(by: 1)
            case 126: active.moveCursor(by: -1)
            default: break
            }
        case 99: if !event.isARepeat { run(.preview) }
        case 120: if !event.isARepeat { run(.rename) }
        case 96: if !event.isARepeat { run(.copy) }
        case 97: if !event.isARepeat { run(.move) }
        case 98: if !event.isARepeat { run(.createDirectory) }
        case 100: if !event.isARepeat { run(.trash) }
        default: return false
        }
        return true
    }
}

private final class CommandButton: NSButton {
    private let label: String
    private let shortcut: String
    private let symbol: String
    private var size: InterfaceSize = .standard

    init(label: String, shortcut: String, symbol: String) {
        self.label = label
        self.shortcut = shortcut
        self.symbol = symbol
        super.init(frame: .zero)
        cell = CommandButtonCell(textCell: "")
        setButtonType(.momentaryPushIn)
        bezelStyle = .texturedRounded
        imagePosition = .imageLeading
        lineBreakMode = .byTruncatingTail
        let hint = Localization.text("control.shortcut", label, shortcut)
        toolTip = hint
        setAccessibilityLabel(hint)
        applySize(.standard)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Programmatic command button") }

    override var isEnabled: Bool {
        didSet { if isEnabled != oldValue { applyTitle() } }
    }

    func applySize(_ size: InterfaceSize) {
        self.size = size
        controlSize = size.controlSize
        font = .systemFont(ofSize: size.points(13), weight: .medium)
        image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: size.points(12), weight: .medium))
        applyTitle()
    }

    private func applyTitle() {
        let title = NSMutableAttributedString(string: shortcut, attributes: [
            .font: NSFont.monospacedSystemFont(ofSize: size.points(11), weight: .semibold),
            .foregroundColor: isEnabled ? NSColor.secondaryLabelColor : NSColor.disabledControlTextColor
        ])
        title.append(NSAttributedString(string: "   " + label, attributes: [
            .font: font ?? NSFont.systemFont(ofSize: size.points(13)),
            .foregroundColor: isEnabled ? NSColor.labelColor : NSColor.disabledControlTextColor
        ]))
        attributedTitle = title
        invalidateIntrinsicContentSize()
    }
}

private final class CommandButtonCell: NSButtonCell {
    override func drawInterior(withFrame cellFrame: NSRect, in controlView: NSView) {
        let title = attributedTitle
        let titleSize = title.size()
        let iconSize = image?.size ?? .zero
        let gap = image == nil ? 0 : max(4, (font?.pointSize ?? 13) * 0.4)
        let titleWidth = max(0, min(ceil(titleSize.width), cellFrame.width - iconSize.width - gap - 8))
        let width = iconSize.width + gap + titleWidth
        let start = floor(cellFrame.midX - width / 2)
        if let image {
            let iconFrame = NSRect(x: start, y: floor(cellFrame.midY - iconSize.height / 2),
                                   width: iconSize.width, height: iconSize.height)
            drawImage(image, withFrame: iconFrame, in: controlView)
        }
        let titleHeight = ceil(titleSize.height)
        let titleFrame = NSRect(x: start + iconSize.width + gap, y: floor(cellFrame.midY - titleHeight / 2),
                                width: titleWidth, height: titleHeight)
        title.draw(with: titleFrame, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
    }
}

private extension NSBox {
    static func separator() -> NSBox {
        let box = NSBox()
        box.boxType = .separator
        return box
    }
}

@main
enum QuinncApp {
    @MainActor
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let commander = Commander(fileSystem: ZipFileSystem())
        app.delegate = commander
        withExtendedLifetime(commander) { app.run() }
    }
}
