import Foundation
import TVServices

/// Apple TV Top Shelf provider showing the latest snapshot from the shared App Group.
/// Adapted from dsokolskii/hdrezka-swift architecture.
///
/// NOTE: Do NOT add `@objc(TopShelfContentProvider)` here — `TopShelf-Info.plist` sets
/// `NSExtensionPrincipalClass` to `$(PRODUCT_MODULE_NAME).TopShelfContentProvider`, so the
/// class must retain its Swift module-qualified Objective-C runtime name.
public final class TopShelfContentProvider: TVTopShelfContentProvider {
    private static let storageKey = "topshelf.continue.v1"
    private static let fileName = "topshelf-continue.json"

    private struct Snapshot: Codable {
        struct Item: Codable {
            let path: String
            let title: String
            let subtitle: String
            let posterURL: URL?
            let progress: Double
            let updatedAt: Date
        }

        let sectionTitle: String?
        let items: [Item]
        let updatedAt: Date
    }

    public override func loadTopShelfContent() async -> (any TVTopShelfContent)? {
        buildContent()
    }

    private func buildContent() -> TVTopShelfContent? {
        guard let group = (Bundle.main.object(forInfoDictionaryKey: "TopShelfAppGroup") as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              !group.isEmpty,
              !group.contains("$(")
        else { return nil }

        guard let data = readSnapshotData(group: group),
              let snapshot = try? JSONDecoder().decode(Snapshot.self, from: data),
              !snapshot.items.isEmpty
        else { return nil }

        let items: [TVTopShelfSectionedItem] = snapshot.items.prefix(10).compactMap { entry in
            guard let actionURL = deepLinkURL(for: entry) else { return nil }
            let shelfItem = TVTopShelfSectionedItem(identifier: "\(entry.path)#\(Int(entry.updatedAt.timeIntervalSince1970))")
            shelfItem.title = entry.title
            shelfItem.imageShape = .poster
            if entry.progress > 0 {
                shelfItem.playbackProgress = min(max(entry.progress, 0), 1)
            }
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
        let title = snapshot.sectionTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        collection.title = title.isEmpty
            ? NSLocalizedString("Продолжить просмотр", comment: "Top Shelf continue watching section")
            : title
        return TVTopShelfSectionedContent(sections: [collection])
    }

    private func readSnapshotData(group: String) -> Data? {
        if let data = UserDefaults(suiteName: group)?.data(forKey: Self.storageKey), !data.isEmpty {
            return data
        }
        guard let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) else {
            return nil
        }
        let cachesURL = container
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Caches", isDirectory: true)
            .appendingPathComponent(Self.fileName)
        return try? Data(contentsOf: cachesURL)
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
