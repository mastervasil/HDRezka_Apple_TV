import Foundation

enum QualityPreference {
    static let options = ["Лучшее", "1080p Ultra", "1080p", "720p", "480p", "360p"]
    private static let key = "preferredQuality"

    static var current: String {
        get { UserDefaults.standard.string(forKey: key) ?? options[0] }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }

    /// Picks the preferred quality if present, otherwise the best one not above it.
    /// Without Premium, premium qualities are only used when chosen explicitly: they are teasers.
    static func pick(from qualities: [StreamQuality], allowPremium: Bool) -> StreamQuality? {
        let sorted = qualities.sorted { $0.rank > $1.rank }
        let preferred = current
        if let exact = sorted.first(where: { $0.label.caseInsensitiveCompare(preferred) == .orderedSame }) { return exact }
        let free = allowPremium ? sorted : sorted.filter { !$0.isPremium }
        let pool = free.isEmpty ? sorted : free
        if preferred == options[0] { return pool.first }
        let target = StreamQuality(label: preferred, url: Mirror.fallback, fallbackURL: nil).rank
        return pool.first { $0.rank <= target } ?? pool.last
    }
}

enum SubtitlePreference {
    private static let key = "preferredSubtitle"

    /// Label of the last chosen subtitle track, or nil when subtitles are off.
    static var current: String? {
        get { UserDefaults.standard.string(forKey: key) }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }
}
