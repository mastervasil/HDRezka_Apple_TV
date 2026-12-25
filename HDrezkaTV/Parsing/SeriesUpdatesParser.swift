import Foundation
import SwiftSoup

extension RezkaParser {
    /// The home page sidebar feed of new series episodes, including days collapsed by the site's UI.
    /// Adapted from sl18/rezka-tv (MIT).
    static func seriesUpdates(in doc: Document, base: URL) throws -> [SeriesUpdateDay] {
        let blocks = try doc.select(".b-seriesupdate__block").array()
        let containers = try doc.select(".b-seriesupdate")
        guard !blocks.isEmpty || !containers.isEmpty() else {
            throw RezkaError.parsing("series updates")
        }
        var days: [SeriesUpdateDay] = []
        for block in blocks {
            let heading = try block.select(".b-seriesupdate__block_date").first()?.text() ?? ""
            let date = heading.replacingOccurrences(
                of: #"\s*(?:свернуть|развернуть|collapse|expand)\s*$"#,
                with: "",
                options: [.regularExpression, .caseInsensitive]
            ).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !date.isEmpty else { continue }
            var updates: [SeriesUpdate] = []
            for row in try block.select(".b-seriesupdate__block_list > li.b-seriesupdate__block_list_item").array() {
                guard let update = try seriesUpdate(in: row, base: base) else { continue }
                updates.append(update)
            }
            guard !updates.isEmpty else { continue }
            // Merge repeated headings and discard only exact duplicate rows, not other dubs.
            if let index = days.firstIndex(where: { $0.dateLabel == date }) {
                var known = Set(days[index].updates.map(\.id))
                days[index].updates += updates.filter { known.insert($0.id).inserted }
            } else {
                var known = Set<String>()
                days.append(SeriesUpdateDay(dateLabel: date, updates: updates.filter { known.insert($0.id).inserted }))
            }
        }
        return days
    }

    private static func seriesUpdate(in row: Element, base: URL) throws -> SeriesUpdate? {
        guard let link = try row.select("a.b-seriesupdate__block_list_link").first(),
              let path = sitePath(try link.attr("href"), base: base),
              idFromPath(path) != nil else { return nil }
        let rawSeason = try row.select("span.season").first()?.text() ?? ""
        let cell = try row.select(".cell-2").first()
        let rawTranslation = try cell?.select("i, .b-content__inline_item-prem-label").text() ?? ""
        var episode = try cell?.text() ?? ""
        if !rawTranslation.isEmpty { episode = episode.replacingOccurrences(of: rawTranslation, with: "") }
        var title = try link.text()
        if !rawSeason.isEmpty { title = title.replacingOccurrences(of: rawSeason, with: "") }
        title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return nil }
        let translation = rawTranslation.trimmingCharacters(
            in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "()"))
        )
        return SeriesUpdate(
            item: MediaItem(path: path, title: title, subtitle: "", posterURL: nil, kind: .series, badge: nil),
            season: updateNumber(rawSeason),
            episode: updateNumber(episode),
            translation: translation.nonEmpty
        )
    }

    private static func updateNumber(_ text: String) -> String? {
        guard let range = text.range(of: #"\d+(?:\s*[-–]\s*\d+)?"#, options: .regularExpression) else { return nil }
        return String(text[range])
    }
}
