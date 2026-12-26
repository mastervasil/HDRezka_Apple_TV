import Foundation
import Observation

/// Local playback positions, used for "continue" buttons and episode progress bars.
@MainActor
@Observable
final class WatchProgressStore {
    struct Entry: Codable, Hashable {
        var postId: String
        var translatorId: String
        var seasonId: String?
        var episodeId: String?
        var position: Double
        var duration: Double
        var updatedAt: Date
        /// True when this episode was the last available episode of the series; nil for movies or older records.
        var isFinalEpisode: Bool? = nil

        var fraction: Double { duration > 0 ? min(position / duration, 1) : 0 }
        // Menu decisions only. The live player always uses its own playhead, even in credits.
        var isFinished: Bool { duration > 0 && position >= duration * 0.92 }
        var canResume: Bool { duration > 0 && position > 15 && !isFinished }
        var isMovie: Bool { seasonId == nil && episodeId == nil }
        var isFinishedMovie: Bool { isMovie && isFinished }
        var hideFromContinue: Bool { isFinished && (isMovie || isFinalEpisode == true) }

        func episodeForMenu(in episodes: [Episode]) -> (episode: Episode, entry: Entry?)? {
            guard let index = episodes.firstIndex(where: { $0.seasonId == seasonId && $0.id == episodeId })
            else { return nil }
            if isFinished, index + 1 < episodes.count { return (episodes[index + 1], nil) }
            return (episodes[index], canResume ? self : nil)
        }
    }

    static let shared = WatchProgressStore()

    private static let storageKey = "watchProgress.v1"
    private static let limit = 600

    private var entries: [String: Entry]
    // Keep crash recovery current without changing the selected menu button under AVKit.
    @ObservationIgnored private var checkpoint: Entry?
    @ObservationIgnored private var activeSession: UUID?

    // A late callback from the previous controller must not publish or overwrite
    // the next player's position, even for two consecutive opens of the same film.
    func beginPlayback(_ session: UUID) {
        guard session != activeSession else { return }
        _ = finishPlayback(session: activeSession)
        activeSession = session
    }
    private let defaults: UserDefaults
    private var lastPersist = Date.distantPast

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.storageKey),
           let decoded = try? JSONDecoder().decode([String: Entry].self, from: data) {
            entries = decoded
        } else {
            entries = [:]
        }
    }

    /// The most recently played episode (or the movie itself) of a title.
    func last(postId: String) -> Entry? {
        entries.values.filter { $0.postId == postId }.max { $0.updatedAt < $1.updatedAt }
    }

    func entry(postId: String, seasonId: String?, episodeId: String?) -> Entry? {
        entries[Self.key(postId, seasonId, episodeId)]
    }

    /// Every film and episode played to the end, as far back as positions are kept.
    func finishedEntries() -> [Entry] {
        entries.values.filter(\.isFinished)
    }

    /// True when the title's most recently watched item is a finished movie or the final episode of a series.
    func shouldHideFromContinue(postId: String) -> Bool {
        last(postId: postId)?.hideFromContinue == true
    }

    /// Returns the latest finished episode of a series when we should check the site for newer episodes
    /// (either it is currently hidden as final, or it predates `isFinalEpisode`).
    func needsSeriesCompletionCheck(postId: String) -> Entry? {
        guard let latest = last(postId: postId), !latest.isMovie, latest.isFinished,
              latest.isFinalEpisode != false else { return nil }
        return latest
    }

    /// Reconciles `isFinalEpisode` for the latest watched episode against the site's current episode list.
    /// Returns `true` when `hideFromContinue` changed (a finished series hid, or a new episode made it reappear).
    @discardableResult
    func reconcileSeriesCompletion(postId: String, episodes: [Episode]) -> Bool {
        guard !episodes.isEmpty, var latest = last(postId: postId),
              let seasonId = latest.seasonId, let episodeId = latest.episodeId,
              let index = episodes.firstIndex(where: { $0.seasonId == seasonId && $0.id == episodeId })
        else { return false }
        let isFinal = (index + 1 == episodes.count)
        guard latest.isFinalEpisode != isFinal else { return false }
        let wasHidden = latest.hideFromContinue
        latest.isFinalEpisode = isFinal
        entries[Self.key(latest.postId, seasonId, episodeId)] = latest
        persist()
        return wasHidden != latest.hideFromContinue
    }

    private func playbackEntry(postId: String, seasonId: String?, episodeId: String?) -> Entry? {
        if let checkpoint, checkpoint.postId == postId, checkpoint.seasonId == seasonId,
           checkpoint.episodeId == episodeId { return checkpoint }
        return entry(postId: postId, seasonId: seasonId, episodeId: episodeId)
    }

    func resumePosition(postId: String, seasonId: String?, episodeId: String?, fromStart: Bool = false) -> Double? {
        if fromStart { return 0 }
        guard let saved = playbackEntry(postId: postId, seasonId: seasonId, episodeId: episodeId),
              saved.canResume else { return nil }
        return saved.position - 3
    }

    @discardableResult
    func saveCheckpoint(_ entry: Entry, allowRestart: Bool = false, session: UUID? = nil) -> Bool {
        guard session == activeSession else { return false }
        // A short open or a transient zero during an AVKit seek must not erase a bookmark.
        if !allowRestart, !entry.isFinished, entry.position <= 15,
           let previous = playbackEntry(postId: entry.postId, seasonId: entry.seasonId, episodeId: entry.episodeId),
           previous.canResume || previous.isFinished { return false }
        if let old = checkpoint, old.postId != entry.postId || old.seasonId != entry.seasonId || old.episodeId != entry.episodeId {
            _ = finishPlayback(session: session)
        }
        checkpoint = entry
        if Date().timeIntervalSince(lastPersist) > 10 { persist() }
        return true
    }

    /// Publish once when leaving the item, including when the last AVPlayer time was invalid.
    func finishPlayback(session: UUID? = nil) -> Entry? {
        guard session == activeSession, let entry = checkpoint else { return nil }
        checkpoint = nil
        entries[Self.key(entry.postId, entry.seasonId, entry.episodeId)] = entry
        persist()
        return entry
    }

    /// Forgets every saved position of a title (e.g. after removing it from "continue watching").
    func remove(postId: String) {
        if checkpoint?.postId == postId { checkpoint = nil }
        entries = entries.filter { $0.value.postId != postId }
        persist()
    }

    func persist() {
        lastPersist = Date()
        if entries.count > Self.limit {
            let keep = entries.sorted { $0.value.updatedAt > $1.value.updatedAt }.prefix(Self.limit)
            entries = Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
        }
        var snapshot = entries
        if let checkpoint {
            snapshot[Self.key(checkpoint.postId, checkpoint.seasonId, checkpoint.episodeId)] = checkpoint
        }
        if let data = try? JSONEncoder().encode(snapshot) {
            defaults.set(data, forKey: Self.storageKey)
        }
    }

    private static func key(_ postId: String, _ seasonId: String?, _ episodeId: String?) -> String {
        "\(postId)|\(seasonId ?? "-")|\(episodeId ?? "-")"
    }
}

/// Pure selection of schedule rows to toggle when marking or unmarking a whole season on the site.
enum SeasonWatchedMarks {
    static func targets(
        in episodes: [ScheduleEpisode],
        watchedIds: Set<String>,
        markWatched: Bool,
        onlyReleased: Bool
    ) -> [ScheduleEpisode] {
        episodes.filter { episode in
            if markWatched {
                return (!onlyReleased || episode.isReleased) && !watchedIds.contains(episode.id)
            } else {
                return watchedIds.contains(episode.id)
            }
        }
    }
}
