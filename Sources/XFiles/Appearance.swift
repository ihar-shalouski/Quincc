import AppKit
import XFilesCore

enum ColorScheme: String, CaseIterable {
    case system, light, dark, highContrast

    var title: String { Localization.text("settings.scheme." + rawValue) }

    func appearance(increasedContrast: Bool) -> NSAppearance? {
        switch self {
        case .system: return nil
        case .light:
            return NSAppearance(named: increasedContrast ? .accessibilityHighContrastAqua : .aqua)
        case .dark:
            return NSAppearance(named: increasedContrast ? .accessibilityHighContrastDarkAqua : .darkAqua)
        case .highContrast: return NSAppearance(named: .accessibilityHighContrastDarkAqua)
        }
    }
}

enum InterfaceSize: String, CaseIterable {
    case mini, standard, large, maximum

    var title: String { Localization.text("settings.size." + rawValue) }

    var factor: CGFloat {
        switch self {
        case .mini: return 0.85
        case .standard: return 1
        case .large: return 1.2
        case .maximum: return 1.45
        }
    }

    var controlSize: NSControl.ControlSize {
        switch self {
        case .mini: return .small
        case .standard: return .regular
        case .large, .maximum: return .large
        }
    }

    func points(_ base: CGFloat) -> CGFloat { (base * factor).rounded() }
}

struct AppPreferences: Equatable {
    var scheme: ColorScheme = .system
    var size: InterfaceSize = .standard
    var showsParentFolder = true
    var folderCacheLimit = FolderSizeCache.defaultCapacity / FolderSizeCache.entriesPerUnit

    var folderCacheCapacity: Int { folderCacheLimit * FolderSizeCache.entriesPerUnit }

    static let folderCacheLimits: [Int] = {
        let unit = FolderSizeCache.entriesPerUnit
        let minimum = FolderSizeCache.minimumCapacity / unit
        let maximum = FolderSizeCache.maximumCapacity / unit
        return Array(sequence(first: minimum) { $0 * 2 }.prefix { $0 <= maximum })
    }()

    static func nearestFolderCacheLimit(to limit: Int) -> Int {
        let options = folderCacheLimits
        let bounded = min(options[options.count - 1], max(options[0], limit))
        return options.min { abs($0 - bounded) < abs($1 - bounded) } ?? bounded
    }

    private static let schemeKey = "appearance.colorScheme"
    private static let sizeKey = "appearance.interfaceSize"
    private static let parentFolderKey = "navigation.showsParentFolder"
    private static let folderCacheLimitKey = "cache.folderSizeLimit"

    static func load(from defaults: UserDefaults = .standard) -> Self {
        Self(
            scheme: defaults.string(forKey: schemeKey).flatMap(ColorScheme.init(rawValue:)) ?? .system,
            size: defaults.string(forKey: sizeKey).flatMap(InterfaceSize.init(rawValue:)) ?? .standard,
            showsParentFolder: defaults.object(forKey: parentFolderKey) as? Bool ?? true,
            folderCacheLimit: (defaults.object(forKey: folderCacheLimitKey) as? Int).map(nearestFolderCacheLimit(to:))
                ?? FolderSizeCache.defaultCapacity / FolderSizeCache.entriesPerUnit
        )
    }

    func save(to defaults: UserDefaults = .standard) {
        defaults.set(scheme.rawValue, forKey: Self.schemeKey)
        defaults.set(size.rawValue, forKey: Self.sizeKey)
        defaults.set(showsParentFolder, forKey: Self.parentFolderKey)
        defaults.set(folderCacheLimit, forKey: Self.folderCacheLimitKey)
    }
}

struct FilePalette: Equatable {
    var filteredBackground: NSColor { row.blended(withFraction: 0.16, of: text) ?? alternate }
    var filteredText: NSColor { metadata.blended(withFraction: highContrast ? 0.12 : 0.32, of: filteredBackground) ?? metadata }

    var dark: Bool
    var highContrast: Bool

    var chrome: NSColor {
        color(dark ? (highContrast ? 0x101419 : 0x202A37) : (highContrast ? 0xEDF1F7 : 0xF1F4F8))
    }
    var pane: NSColor { color(dark ? 0x111923 : 0xFFFFFF) }
    var row: NSColor { color(dark ? (highContrast ? 0x000000 : 0x0D1219) : 0xFFFFFF) }
    var alternate: NSColor { color(dark ? (highContrast ? 0x0E1218 : 0x161E29) : 0xF0F4F9) }
    var marked: NSColor { color(dark ? (highContrast ? 0x182C41 : 0x253850) : 0xD9E8FA) }
    var text: NSColor { color(dark ? 0xF4F7FF : 0x142033) }
    var metadata: NSColor { color(dark ? 0xC2CDDC : 0x394B61) }
    var hidden: NSColor { color(dark ? 0xA7B4C5 : 0x4C5868) }
    var border: NSColor { color(dark ? (highContrast ? 0xBBC6D4 : 0x77889F) : 0x76869A) }
    var cursor: NSColor { color(dark ? (highContrast ? 0xFFE77A : 0x89C3FF) : 0x0055A6) }

    func foreground(for kind: FileKind) -> NSColor {
        switch kind {
        case .folder: return color(dark ? 0x91CAFF : 0x004482)
        case .symbolicLink: return color(dark ? 0x78DFCA : 0x00554D)
        case .document: return text
        case .image: return color(dark ? 0xD5AFFD : 0x542780)
        case .media: return color(dark ? 0xFFB1D2 : 0x7C2455)
        case .archive: return color(dark ? 0xFFC582 : 0x783B00)
        case .code: return color(dark ? 0xB1E7A0 : 0x245627)
        case .application: return color(dark ? 0xB8C4FF : 0x343982)
        case .other: return metadata
        }
    }

    private func color(_ rgb: UInt32) -> NSColor {
        NSColor(srgbRed: CGFloat((rgb >> 16) & 255) / 255,
                green: CGFloat((rgb >> 8) & 255) / 255,
                blue: CGFloat(rgb & 255) / 255, alpha: 1)
    }
}

final class AppearanceRootView: NSView {
    var appearanceDidChange: (() -> Void)?

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        appearanceDidChange?()
    }
}
