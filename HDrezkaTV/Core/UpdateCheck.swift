import Foundation
import Observation
import OSLog

/// Looks for a newer version among the GitHub releases of mastervasil/HDRezka_Apple_TV. An app on Apple TV
/// can't replace itself, so this only says that a version is out: it is installed as the first time, from
/// Xcode or as an .ipa file.
@MainActor
@Observable
final class UpdateCheck {
    struct Release: Decodable, Equatable, Identifiable {
        let tagName: String
        let page: URL

        enum CodingKeys: String, CodingKey {
            case tagName = "tag_name"
            case page = "html_url"
        }

        var id: String { tagName }

        /// "v1.8" → "1.8".
        var version: String {
            tagName.lowercased().hasPrefix("v") ? String(tagName.dropFirst()) : tagName
        }
    }

    enum State: Equatable {
        case idle, checking, upToDate, failed
        case available(Release)
    }

    static let shared = UpdateCheck()

    private(set) var state: State = .idle

    static let currentVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    private static let latestRelease = URL(string: "https://api.github.com/repos/mastervasil/HDRezka_Apple_TV/releases/latest")!
    private static let announcedKey = "announcedVersion"
    private static let log = Logger(subsystem: "com.mastervasil.hdrezkatv", category: "update")

    @ObservationIgnored private var lastCheck = Date.distantPast
    private let session = URLSession(configuration: .ephemeral)

    private init() {}

    /// Checks at most twice a day without asking. Returns a version the viewer has not been told about:
    /// each one is announced once, after that only Settings shows it.
    func newRelease() async -> Release? {
        if Date().timeIntervalSince(lastCheck) > 12 * 3600 { await check() }
        guard case let .available(release) = state,
              UserDefaults.standard.string(forKey: Self.announcedKey) != release.version else {
            if state == .failed { state = .idle }
            return nil
        }
        return release
    }

    func noteAnnounced(_ release: Release) {
        UserDefaults.standard.set(release.version, forKey: Self.announcedKey)
    }

    func check() async {
        guard state != .checking else { return }
        state = .checking
        lastCheck = Date()
        do {
            var request = URLRequest(url: Self.feedURL)
            request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            let (data, response) = try await session.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 200
            if status == 404 {
                state = .upToDate
                return
            }
            guard (200..<300).contains(status) else { throw URLError(.badServerResponse) }
            let release = try JSONDecoder().decode(Release.self, from: data)
            state = Self.isVersion(release.version, newerThan: Self.currentVersion) ? .available(release) : .upToDate
        } catch where error.isCancellation {
            state = .idle
            lastCheck = .distantPast
        } catch {
            Self.log.error("update check failed: \(error.localizedDescription, privacy: .public)")
            state = .failed
        }
    }

    /// GitHub's API, or a local feed for testing (Debug builds only).
    private static var feedURL: URL {
        #if DEBUG
        if let override = UserDefaults.standard.string(forKey: "updateFeedURL"), let url = URL(string: override) {
            return url
        }
        #endif
        return latestRelease
    }

    /// Number by number, so 1.10 is newer than 1.9.
    static func isVersion(_ candidate: String, newerThan current: String) -> Bool {
        let parse = { (version: String) in version.split(separator: ".").map { Int($0.filter(\.isNumber)) ?? 0 } }
        let lhs = parse(candidate), rhs = parse(current)
        for index in 0..<max(lhs.count, rhs.count) {
            let a = index < lhs.count ? lhs[index] : 0
            let b = index < rhs.count ? rhs[index] : 0
            if a != b { return a > b }
        }
        return false
    }
}
