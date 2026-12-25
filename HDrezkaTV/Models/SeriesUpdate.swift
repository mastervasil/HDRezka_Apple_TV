import Foundation

struct SeriesUpdate: Identifiable, Sendable, Hashable {
    let item: MediaItem
    let season: String?
    let episode: String?
    let translation: String?

    /// The same title can receive several updates, including different audio tracks.
    var id: String { [item.path, season ?? "", episode ?? "", translation ?? ""].joined(separator: "|") }

    var summary: String {
        var parts: [String] = []
        if let season {
            parts.append(String(localized: "Сезон \(season)"))
        }
        if let episode {
            parts.append(String(localized: "Серия \(episode)"))
        }
        if let translation { parts.append(translation) }
        return parts.joined(separator: " · ")
    }
}

struct SeriesUpdateDay: Identifiable, Sendable {
    let dateLabel: String
    var updates: [SeriesUpdate]
    var id: String { dateLabel }

    var isToday: Bool {
        let lower = dateLabel.lowercased()
        return lower.hasPrefix("сегодня") || lower.hasPrefix("today")
    }

    var title: String {
        let relative: String?
        let lower = dateLabel.lowercased()
        if isToday {
            relative = String(localized: "Сегодня")
        } else if lower.hasPrefix("вчера") || lower.hasPrefix("yesterday") {
            relative = String(localized: "Вчера")
        } else {
            relative = nil
        }
        // Keep the site's civil date, independent of the TV's time zone and today's clock.
        if let range = lower.range(of: #"\d{1,2}\s+[а-яё]+\s+\d{4}"#, options: .regularExpression) {
            let source = DateFormatter()
            source.locale = Locale(identifier: "ru_RU")
            source.calendar = Calendar(identifier: .gregorian)
            source.timeZone = TimeZone(secondsFromGMT: 0)
            source.dateFormat = "d MMMM yyyy"
            if let date = source.date(from: String(lower[range])) {
                let display = DateFormatter()
                display.locale = .autoupdatingCurrent
                display.calendar = Calendar(identifier: .gregorian)
                display.timeZone = TimeZone(secondsFromGMT: 0)
                display.dateStyle = .long
                display.timeStyle = .none
                let formatted = withoutYearSuffix(display.string(from: date))
                return relative.map { "\($0) · \(formatted)" } ?? formatted
            }
        }
        return relative ?? withoutYearSuffix(dateLabel)
    }

    private func withoutYearSuffix(_ label: String) -> String {
        label.replacingOccurrences(of: #"(?<=\d)\s*г\.$"#, with: "", options: .regularExpression)
    }
}
