import Foundation

public enum Localization {
    private static let bundle: Bundle = {
        // SwiftPM locates resources next to development builds. The app bundle
        // installs the same resource bundle in Contents/Resources.
        if let url = Bundle.main.url(forResource: "Quinnc_QuinncCore", withExtension: "bundle"),
           let packaged = Bundle(url: url) {
            return packaged
        }
        return .module
    }()

    public static let locale = Locale(identifier: bundle.preferredLocalizations.first ?? "en")

    public static func text(_ key: String, _ arguments: CVarArg...) -> String {
        let format = bundle.localizedString(forKey: key, value: nil, table: nil)
        guard !arguments.isEmpty else { return format }
        return String(format: format, locale: locale, arguments: arguments)
    }
}
