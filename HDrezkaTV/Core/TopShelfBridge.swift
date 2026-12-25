import Foundation
#if canImport(TVServices)
import TVServices
#endif

/// Snapshot shared between the main app and the optional Apple TV Top Shelf extension.
struct TopShelfSnapshot: Codable, Equatable {
    struct Item: Codable, Equatable {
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

/// Optional Apple TV Top Shelf bridge.
///
/// Only activates when the build enables `TopShelfAppGroup` (paid Apple Developer account with
/// App Groups capability). Free Personal Team / Sideloadly builds omit the entitlement and leave
/// `TopShelfAppGroup` unset, in which case `publish` is a safe no-op.
enum TopShelfBridge {
    static let maxItems = 6
    static let fileName = "topshelf-continue.json"
    static let urlScheme = "rezkatv"

    static func sanitizedAppGroup(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              !trimmed.contains("$(") else { return nil }
        return trimmed
    }

    static var appGroupIdentifier: String? {
        sanitizedAppGroup(Bundle.main.object(forInfoDictionaryKey: "TopShelfAppGroup") as? String)
    }

    static var containerURL: URL? {
        guard let group = appGroupIdentifier else { return nil }
        return FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group)
    }

    static var isEnabled: Bool { containerURL != nil }

    static func makeSnapshot(items: [MediaItem], progressForPath: (String) -> Double, now: Date = Date()) -> TopShelfSnapshot {
        let capped = items.prefix(maxItems).map { item in
            TopShelfSnapshot.Item(
                path: item.path,
                title: item.title,
                subtitle: item.subtitle,
                posterURL: item.posterURL,
                progress: min(max(progressForPath(item.path), 0), 1),
                updatedAt: now
            )
        }
        return TopShelfSnapshot(items: capped, updatedAt: now)
    }

    @MainActor
    static func publish(items: [MediaItem], progress: WatchProgressStore? = nil) {
        guard let directory = containerURL else { return }
        let store = progress ?? .shared
        let snapshot = makeSnapshot(items: items, progressForPath: { path in
            guard let postId = idFromPath(path) else { return 0 }
            return store.last(postId: postId)?.fraction ?? 0
        })
        let url = directory.appendingPathComponent(fileName)
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        try? data.write(to: url, options: .atomic)
        #if os(tvOS) && canImport(TVServices)
        TVTopShelfContentProvider.topShelfContentDidChange()
        #endif
    }

    static func deepLinkURL(for item: TopShelfSnapshot.Item) -> URL? {
        var components = URLComponents()
        components.scheme = urlScheme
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

    static func mediaItem(from url: URL) -> MediaItem? {
        guard url.scheme?.lowercased() == urlScheme,
              url.host?.lowercased() == "open",
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let rawPath = components.queryItems?.first(where: { $0.name == "path" })?.value?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              !rawPath.isEmpty,
              !rawPath.contains("://") else { return nil }
        let title = components.queryItems?.first(where: { $0.name == "title" })?.value ?? ""
        let subtitle = components.queryItems?.first(where: { $0.name == "subtitle" })?.value ?? ""
        let poster = components.queryItems?.first(where: { $0.name == "poster" })?.value.flatMap(URL.init(string:))
        return MediaItem(path: rawPath, title: title, subtitle: subtitle, posterURL: poster, kind: .unknown, badge: nil)
    }

    /// Lightweight post id extractor without requiring SwiftSoup so TopShelfBridge compiles in standalone tests.
    static func idFromPath(_ path: String) -> String? {
        for component in path.split(separator: "/") {
            let digits = component.prefix { $0.isNumber }
            if !digits.isEmpty, component.dropFirst(digits.count).hasPrefix("-") {
                return String(digits)
            }
        }
        return nil
    }
}
