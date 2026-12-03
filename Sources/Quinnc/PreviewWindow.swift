import AppKit
import QuinncCore

@MainActor
final class PreviewWindow: NSWindowController, NSWindowDelegate {
    private let fileSystem: any FileSystem
    private let worker = DispatchQueue(label: "quinnc.preview", qos: .userInitiated)
    private let root = NSView()
    private let scroll = NSTextView.scrollableTextView()
    private let status = NSTextField(labelWithString: "")
    private var request: Cancellation?
    private var margins: [NSLayoutConstraint] = []
    private var hadContent = false

    private var text: NSTextView { scroll.documentView as! NSTextView }

    init(fileSystem: any FileSystem) {
        self.fileSystem = fileSystem
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 740, height: 500),
            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false
        )
        super.init(window: window)
        window.delegate = self
        window.isReleasedWhenClosed = false
        window.contentMinSize = NSSize(width: 360, height: 200)

        root.wantsLayer = true
        text.isEditable = false
        text.isSelectable = true
        text.isRichText = false
        text.allowsUndo = false
        text.isAutomaticLinkDetectionEnabled = false
        text.layoutManager?.allowsNonContiguousLayout = true
        text.setAccessibilityLabel(Localization.text("preview.contents"))
        scroll.borderType = .bezelBorder
        scroll.autohidesScrollers = true
        status.lineBreakMode = .byTruncatingTail
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let layout = NSStackView(views: [status, scroll])
        layout.orientation = .vertical
        layout.alignment = .leading
        layout.spacing = 8
        layout.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(layout)

        margins = [
            layout.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            root.trailingAnchor.constraint(equalTo: layout.trailingAnchor),
            layout.topAnchor.constraint(equalTo: root.topAnchor),
            root.bottomAnchor.constraint(equalTo: layout.bottomAnchor)
        ]
        NSLayoutConstraint.activate(margins + [
            scroll.widthAnchor.constraint(equalTo: layout.widthAnchor),
            status.widthAnchor.constraint(lessThanOrEqualTo: layout.widthAnchor)
        ])
        window.contentView = root
        window.center()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Programmatic preview window") }

    func applyPalette(_ palette: FilePalette) {
        root.layer?.backgroundColor = palette.chrome.cgColor
        status.textColor = palette.metadata
        text.textColor = palette.text
        text.backgroundColor = palette.row
        scroll.backgroundColor = palette.row
    }

    func applySize(_ size: InterfaceSize) {
        for margin in margins { margin.constant = size.points(12) }
        text.textContainerInset = NSSize(width: size.points(8), height: size.points(8))
        text.font = .monospacedSystemFont(ofSize: size.points(13), weight: .regular)
        status.font = .systemFont(ofSize: size.points(12))
    }

    func showPreview(of url: URL) {
        request?.cancel()
        let token = Cancellation()
        request = token
        status.stringValue = Localization.text("preview.loading")
        showBody("", wraps: true)
        window?.title = Localization.text("preview.title", url.lastPathComponent)
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        window?.makeFirstResponder(text)

        let fileSystem = self.fileSystem
        worker.async { [weak self] in
            let result = Result {
                let bytes = try fileSystem.readPreview(url, cancellation: token)
                try token.check()
                return try FilePreview(data: bytes)
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.request === token else { return }
                self.request = nil
                switch result {
                case let .success(preview):
                    let mode = Localization.text(preview.mode == .text ? "preview.text" : "preview.hex")
                    self.status.stringValue = Localization.text("preview.status", mode, preview.byteCount)
                    self.showBody(preview.display, wraps: preview.mode == .text)
                case let .failure(error):
                    self.status.stringValue = Localization.text("preview.unavailable")
                    self.showBody(error.localizedDescription, wraps: true)
                }
            }
        }
    }

    func windowWillClose(_ notification: Notification) {
        request?.cancel()
        request = nil
        showBody("", wraps: true)
    }

    private func showBody(_ body: String, wraps: Bool) {
        scroll.hasHorizontalScroller = !wraps
        text.isHorizontallyResizable = !wraps
        text.textContainer?.widthTracksTextView = wraps
        if !wraps {
            text.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude,
                                                       height: CGFloat.greatestFiniteMagnitude)
        } else {
            text.setFrameSize(NSSize(width: scroll.contentSize.width, height: text.frame.height))
        }
        text.string = body
        if hadContent || !body.isEmpty {
            text.scrollRangeToVisible(NSRange(location: 0, length: 0))
        }
        hadContent = !body.isEmpty
    }
}
