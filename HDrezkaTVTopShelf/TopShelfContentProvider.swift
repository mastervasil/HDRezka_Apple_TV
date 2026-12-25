import Foundation
import TVServices

/// Apple TV Top Shelf provider showing "Продолжить просмотр" from the shared App Group snapshot.
/// Adapted from dsokolskii/hdrezka-swift architecture.
@objc(TopShelfContentProvider)
public final class TopShelfContentProvider: TVTopShelfContentProvider {
    private struct Snapshot: Codable {
        struct Item: Codable {
            let path: String
            let title: String
            let subtitle: String
            let posterURL: URL?
            let progress: Double
            let updatedAt: Date
        }

        let items: [Item]
        let updatedAt: Date
    }

    public override func loadTopShelfContent(completionHandler: @escaping (TVTopShelfContent?) -> Void) {
        completionHandler(buildContent())
    }

    private func buildContent() -> TVTopShelfContent? {
        guard let group = (Bundle.main.object(forInfoDictionaryKey: "TopShelfAppGroup") as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              !group.isEmpty,
              !group.contains("$("),
              let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group)
        else { return nil }

        let fileURL = container.appendingPathComponent("topshelf-continue.json")
        guard let data = try? Data(contentsOf: fileURL),
              let snapshot = try? JSONDecoder().decode(Snapshot.self, from: data),
              !snapshot.items.isEmpty
        else { return nil }

        let items: [TVTopShelfSectionedItem] = snapshot.items.prefix(6).compactMap { entry in
            guard let actionURL = deepLinkURL(for: entry) else { return nil }
            let shelfItem = TVTopShelfSectionedItem(identifier: "\(entry.path)#\(Int(entry.updatedAt.timeIntervalSince1970))")
            shelfItem.title = entry.title
            shelfItem.imageShape = .poster
            shelfItem.playbackProgress = min(max(entry.progress, 0), 1)
            if let posterURL = entry.posterURL {
                shelfItem.setImageURL(posterURL, for: [.screenScale1x, .screenScale2x])
            }
            let action = TVTopShelfAction(url: actionURL)
            shelfItem.displayAction = action
            shelfItem.playAction = action
            return shelfItem
        }
        guard !items.isEmpty else { return nil }

        let collection = TVTopShelfItemCollection(items: items)
        collection.title = NSLocalizedString("Продолжить просмотр", comment: "Top Shelf continue watching section")
        return TVTopShelfSectionedContent(sections: [collection])
    }

    private func deepLinkURL(for item: Snapshot.Item) -> URL? {
        var components = URLComponents()
        components.scheme = "rezkatv"
        components.host = "open"
        var query = [
            URLQueryItem(name: "path", value: item.path),
            URLQueryItem(name: "title", value: item.title),
        ]
        if !item.subtitle.isEmpty {
            query.append(URLQueryItem(name: "subtitle", value: item.subtitle))
        }
        if let poster = item.posterURL?.absoluteString {
            query.append(URLQueryItem(name: "poster", value: poster))
        }
        components.queryItems = query
        return components.url
    }
}
