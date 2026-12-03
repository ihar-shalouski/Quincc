import AppKit
import QuinncCore

@MainActor
final class SettingsWindow: NSWindowController {
    private let root = NSView()
    private let sections = NSStackView()
    private let appearanceSection = NSStackView()
    private let navigationSection = NSStackView()
    private let cacheSection = NSStackView()
    private let cacheHeading = NSTextField(labelWithString: Localization.text("settings.cache"))
    private let cacheLimitLabel = NSTextField(labelWithString: Localization.text("settings.folderCacheLimit"))
    private let cacheLimitSlider = NSSlider()
    private let cacheLimitValue = NSTextField(labelWithString: "")
    private lazy var cacheGrid = NSGridView(views: [[cacheLimitLabel, cacheLimitSlider, cacheLimitValue]])
    private let navigationHeading = NSTextField(labelWithString: Localization.text("settings.navigation"))
    private let parentFolderCheckbox = NSButton(
        checkboxWithTitle: Localization.text("settings.showsParentFolder"), target: nil, action: nil
    )
    private let heading = NSTextField(labelWithString: Localization.text("settings.appearance"))
    private let schemeLabel = NSTextField(labelWithString: Localization.text("settings.colorScheme"))
    private let sizeLabel = NSTextField(labelWithString: Localization.text("settings.interfaceSize"))
    private let schemePicker = NSPopUpButton()
    private let sizePicker = NSPopUpButton()
    private lazy var grid = NSGridView(views: [[schemeLabel, schemePicker], [sizeLabel, sizePicker]])
    private var margins: [NSLayoutConstraint] = []
    private var pickerWidths: [NSLayoutConstraint] = []
    private lazy var cacheSliderWidth = cacheLimitSlider.widthAnchor.constraint(greaterThanOrEqualToConstant: 150)
    private lazy var cacheValueWidth = cacheLimitValue.widthAnchor.constraint(greaterThanOrEqualToConstant: 57)
    private let onChange: (AppPreferences) -> Void

    init(preferences: AppPreferences, onChange: @escaping (AppPreferences) -> Void) {
        self.onChange = onChange
        let window = NSWindow(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: false)
        super.init(window: window)
        window.title = Localization.text("settings.title")
        window.isReleasedWhenClosed = false

        arrange()
        apply(preferences)
        window.center()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Programmatic settings window") }

    private func arrange() {
        root.wantsLayer = true
        sections.orientation = .vertical
        sections.alignment = .leading
        sections.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(sections)
        margins = [
            sections.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            root.trailingAnchor.constraint(equalTo: sections.trailingAnchor),
            sections.topAnchor.constraint(equalTo: root.topAnchor),
            root.bottomAnchor.constraint(equalTo: sections.bottomAnchor)
        ]
        NSLayoutConstraint.activate(margins)

        schemePicker.addItems(withTitles: ColorScheme.allCases.map(\.title))
        sizePicker.addItems(withTitles: InterfaceSize.allCases.map(\.title))
        for (picker, label) in [(schemePicker, schemeLabel), (sizePicker, sizeLabel)] {
            picker.target = self
            picker.action = #selector(change(_:))
            picker.bezelStyle = .texturedRounded
            picker.setAccessibilityLabel(label.stringValue)
            pickerWidths.append(picker.widthAnchor.constraint(greaterThanOrEqualToConstant: 162))
        }
        NSLayoutConstraint.activate(pickerWidths)

        grid.xPlacement = .fill
        grid.column(at: 0).xPlacement = .leading
        grid.column(at: 1).xPlacement = .fill
        grid.rowAlignment = .firstBaseline
        appearanceSection.orientation = .vertical
        appearanceSection.alignment = .leading
        appearanceSection.addArrangedSubview(heading)
        appearanceSection.addArrangedSubview(grid)
        addSection(appearanceSection)
        grid.widthAnchor.constraint(equalTo: appearanceSection.widthAnchor).isActive = true

        navigationSection.orientation = .vertical
        navigationSection.alignment = .leading
        navigationSection.addArrangedSubview(navigationHeading)
        parentFolderCheckbox.target = self
        parentFolderCheckbox.action = #selector(change(_:))
        navigationSection.addArrangedSubview(parentFolderCheckbox)
        addSection(navigationSection)

        cacheSection.orientation = .vertical
        cacheSection.alignment = .leading
        cacheSection.addArrangedSubview(cacheHeading)
        cacheGrid.column(at: 0).xPlacement = .leading
        cacheGrid.column(at: 1).xPlacement = .fill
        cacheGrid.column(at: 2).xPlacement = .trailing
        cacheGrid.yPlacement = .center
        let count = AppPreferences.folderCacheLimits.count
        cacheLimitSlider.minValue = 0
        cacheLimitSlider.maxValue = Double(count - 1)
        cacheLimitSlider.numberOfTickMarks = count
        cacheLimitSlider.allowsTickMarkValuesOnly = true
        // Apply the limit when tracking ends so passing a low value cannot clear the cache.
        cacheLimitSlider.isContinuous = false
        cacheLimitSlider.target = self
        cacheLimitSlider.action = #selector(change(_:))
        cacheLimitSlider.toolTip = Localization.text("settings.folderCacheLimit.range")
        cacheLimitSlider.setAccessibilityLabel(cacheLimitLabel.stringValue)
        cacheLimitSlider.setAccessibilityHelp(cacheLimitSlider.toolTip)
        cacheLimitValue.alignment = .right
        cacheSection.addArrangedSubview(cacheGrid)
        addSection(cacheSection)
        NSLayoutConstraint.activate([cacheSliderWidth, cacheValueWidth])
        window?.contentView = root
    }

    private func addSection(_ section: NSView) {
        sections.addArrangedSubview(section)
        section.widthAnchor.constraint(equalTo: sections.widthAnchor).isActive = true
    }

    func applyPalette(_ palette: FilePalette) {
        root.layer?.backgroundColor = palette.chrome.cgColor
        for label in [heading, navigationHeading, cacheHeading, schemeLabel, sizeLabel, cacheLimitLabel, cacheLimitValue] {
            label.textColor = palette.text
        }
    }

    func apply(_ preferences: AppPreferences) {
        let size = preferences.size
        schemePicker.selectItem(at: ColorScheme.allCases.firstIndex(of: preferences.scheme) ?? 0)
        sizePicker.selectItem(at: InterfaceSize.allCases.firstIndex(of: size) ?? 1)
        for label in [schemeLabel, sizeLabel, cacheLimitLabel] { label.font = .systemFont(ofSize: size.points(13)) }
        for picker in [schemePicker, sizePicker] {
            picker.controlSize = size.controlSize
            picker.font = .systemFont(ofSize: size.points(13))
        }
        parentFolderCheckbox.state = preferences.showsParentFolder ? .on : .off
        parentFolderCheckbox.controlSize = size.controlSize
        parentFolderCheckbox.font = .systemFont(ofSize: size.points(13))
        let limit = preferences.folderCacheLimit
        cacheLimitSlider.integerValue = AppPreferences.folderCacheLimits.firstIndex(of: limit) ?? 0
        cacheLimitSlider.controlSize = size.controlSize
        let entries = preferences.folderCacheCapacity.formatted(.number.locale(Localization.locale))
        cacheLimitSlider.setAccessibilityValueDescription(Localization.text("settings.folderCacheLimit.entries", entries))
        cacheLimitValue.stringValue = Localization.text("settings.folderCacheLimit.value", String(limit))
        cacheLimitValue.font = .monospacedDigitSystemFont(ofSize: size.points(13), weight: .regular)
        for label in [heading, navigationHeading, cacheHeading] {
            label.font = .systemFont(ofSize: size.points(17), weight: .semibold)
        }
        grid.rowSpacing = size.points(12)
        grid.columnSpacing = size.points(24)
        cacheGrid.columnSpacing = size.points(12)
        appearanceSection.spacing = size.points(16)
        navigationSection.spacing = size.points(12)
        cacheSection.spacing = size.points(12)
        sections.spacing = size.points(20)
        let margin = size.points(22)
        for constraint in margins { constraint.constant = margin }
        for width in pickerWidths { width.constant = size.points(162) }
        cacheSliderWidth.constant = size.points(150)
        cacheValueWidth.constant = size.points(57)

        let fitting = sections.fittingSize
        let contentSize = NSSize(width: max(size.points(380), fitting.width + 2 * margin),
                                 height: max(size.points(145), fitting.height + 2 * margin))
        window?.setContentSize(contentSize)
    }

    @objc private func change(_ sender: Any?) {
        let schemes = ColorScheme.allCases
        let sizes = InterfaceSize.allCases
        let cacheLimits = AppPreferences.folderCacheLimits
        let limitIndex = cacheLimitSlider.integerValue
        guard schemes.indices.contains(schemePicker.indexOfSelectedItem),
              sizes.indices.contains(sizePicker.indexOfSelectedItem),
              cacheLimits.indices.contains(limitIndex) else { return }
        onChange(AppPreferences(scheme: schemes[schemePicker.indexOfSelectedItem],
                                size: sizes[sizePicker.indexOfSelectedItem],
                                showsParentFolder: parentFolderCheckbox.state == .on,
                                folderCacheLimit: cacheLimits[limitIndex]))
    }
}
