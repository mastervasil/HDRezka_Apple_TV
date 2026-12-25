import Foundation

/// The interface language from Settings: as the system, or Russian or English. tvOS picks the
/// localization once, at launch, from `AppleLanguages`, so a change takes a relaunch.
/// What the site shows (titles, descriptions, genres, comments) stays in Russian either way.
enum AppLanguage: String, CaseIterable, Identifiable {
    case system
    case russian = "ru"
    case english = "en"

    var id: String { rawValue }

    /// Languages by their own names, as tvOS lists them.
    var title: String {
        switch self {
        case .system: String(localized: "Как в системе")
        case .russian: "Русский"
        case .english: "English"
        }
    }

    private static let key = "appLanguage"

    static var current: AppLanguage {
        get { UserDefaults.standard.string(forKey: key).flatMap(Self.init) ?? .system }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: key)
            if newValue == .system {
                UserDefaults.standard.removeObject(forKey: "AppleLanguages")
            } else {
                UserDefaults.standard.set([newValue.rawValue], forKey: "AppleLanguages")
            }
        }
    }
}
