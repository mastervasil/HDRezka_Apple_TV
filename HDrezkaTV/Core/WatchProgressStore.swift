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

    /// Tracks series where every playable episode is watched on the site (or finished locally),
    /// even when the latest local playback entry is unfinished or absent.
    struct WatchedSeriesState: Codable, Hashable {
        var translatorId: String?
        var episodeCount: Int
        var lastSeasonId: String
        var lastEpisodeId: String
        /// Set when the user actively starts rewatching after all episodes were already marked watched,
        /// so passive background checks do not immediately re-hide an in-progress rewatch.
        var pausedForRewatch: Bool = false
    }

    static let shared = WatchProgressStore()

    private static let storageKey = "watchProgress.v1"
    private static let watchedSeriesKey = "watchProgress.watchedSeries.v1"
    private static let limit = 600

    private var entries: [String: Entry]
    private var watchedSeries: [String: WatchedSeriesState]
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
        if let data = defaults.data(forKey: Self.watchedSeriesKey),
           let decoded = try? JSONDecoder().decode([String: WatchedSeriesState].self, from: data) {
            watchedSeries = decoded
        } else {
            watchedSeries = [:]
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

    /// True when the title's most recently watched item is a finished movie or the final episode of a series,
    /// or when all playable episodes of the series are marked watched on the site (unless actively rewatching).
    func shouldHideFromContinue(postId: String) -> Bool {
        if last(postId: postId)?.hideFromContinue == true { return true }
        if let state = watchedSeries[postId], !state.pausedForRewatch { return true }
        return false
    }

    /// True when a series is currently hidden from Continue Watching (via local playback or site marks).
    func isSeriesHidden(postId: String) -> Bool {
        if let latest = last(postId: postId), !latest.isMovie, latest.hideFromContinue { return true }
        if let state = watchedSeries[postId], !state.pausedForRewatch { return true }
        return false
    }

    func isPausedForRewatch(postId: String) -> Bool {
        watchedSeries[postId]?.pausedForRewatch == true
    }

    func preferredTranslatorId(postId: String) -> String? {
        last(postId: postId)?.translatorId ?? watchedSeries[postId]?.translatorId
    }

    /// Returns the latest finished episode of a series when we should check the site for newer episodes
    /// (either it is currently hidden as final, or it predates `isFinalEpisode`).
    func needsSeriesCompletionCheck(postId: String) -> Entry? {
        guard let latest = last(postId: postId), !latest.isMovie, latest.isFinished,
              latest.isFinalEpisode != false else { return nil }
        return latest
    }

    /// Pure check: true when every playable episode is marked watched in the site's schedule or finished
    /// locally (>= 92%), and at least one episode is marked watched on the site.
    func areAllPlayableEpisodesCompleted(
        postId: String,
        episodes: [Episode],
        schedule: [ScheduleSeason],
        watchedIds: Set<String>
    ) -> Bool {
        guard !episodes.isEmpty, !schedule.isEmpty, !watchedIds.isEmpty else { return false }
        var scheduleIdsByKey: [String: [String]] = [:]
        for row in schedule.lazy.flatMap(\.episodes) {
            guard let season = row.seasonNumber, let ep = row.episodeNumber else { continue }
            scheduleIdsByKey["\(season)|\(ep)", default: []].append(row.id)
        }
        var matchedAnyWatched = false
        for episode in episodes {
            let key = "\(episode.seasonId)|\(episode.id)"
            if scheduleIdsByKey[key]?.contains(where: { watchedIds.contains($0) }) == true {
                matchedAnyWatched = true
                continue
            }
            if entry(postId: postId, seasonId: episode.seasonId, episodeId: episode.id)?.isFinished == true {
                continue
            }
            return false
        }
        return matchedAnyWatched
    }

    /// Reconciles local `isFinalEpisode` and site-watched completion against the current episode list.
    /// Returns `true` when `shouldHideFromContinue` changed (a finished series hid, or resurfaced).
    @discardableResult
    func reconcileSeriesCompletion(
        postId: String,
        episodes: [Episode],
        schedule: [ScheduleSeason] = [],
        watchedIds: Set<String> = [],
        translatorId: String? = nil,
        userAction: Bool = false
    ) -> Bool {
        guard !episodes.isEmpty else { return false }
        let wasHidden = shouldHideFromContinue(postId: postId)
        var changed = false

        if var latest = last(postId: postId),
           let seasonId = latest.seasonId, let episodeId = latest.episodeId,
           let index = episodes.firstIndex(where: { $0.seasonId == seasonId && $0.id == episodeId }) {
            let isFinal = (index + 1 == episodes.count)
            if latest.isFinalEpisode != isFinal {
                latest.isFinalEpisode = isFinal
                entries[Self.key(latest.postId, seasonId, episodeId)] = latest
                changed = true
            }
        }

        if !schedule.isEmpty, let lastEpisode = episodes.last {
            let allCompleted = areAllPlayableEpisodesCompleted(
                postId: postId,
                episodes: episodes,
                schedule: schedule,
                watchedIds: watchedIds
            )
            if allCompleted {
                let existing = watchedSeries[postId]
                let sameSnapshot = existing?.episodeCount == episodes.count
                    && existing?.lastSeasonId == lastEpisode.seasonId
                    && existing?.lastEpisodeId == lastEpisode.id
                let keepPaused = !userAction && sameSnapshot && (existing?.pausedForRewatch == true)
                let next = WatchedSeriesState(
                    translatorId: translatorId ?? existing?.translatorId ?? last(postId: postId)?.translatorId,
                    episodeCount: episodes.count,
                    lastSeasonId: lastEpisode.seasonId,
                    lastEpisodeId: lastEpisode.id,
                    pausedForRewatch: keepPaused
                )
                if existing != next {
                    watchedSeries[postId] = next
                    changed = true
                }
            } else if watchedSeries.removeValue(forKey: postId) != nil {
                changed = true
            }
        }

        if changed { persist() }
        return wasHidden != shouldHideFromContinue(postId: postId)
    }

    /// Removes locally-finished entries for explicitly unmarked schedule episodes so unmarking an episode
    /// or season clears its local checkmark and unhides the series from Continue Watching.
    func clearFinished(postId: String, episodes: [ScheduleEpisode]) {
        var changed = false
        for episode in episodes {
            guard let seasonId = episode.seasonNumber, let episodeId = episode.episodeNumber else { continue }
            let key = Self.key(postId, seasonId, episodeId)
            if entries[key]?.isFinished == true {
                entries.removeValue(forKey: key)
                changed = true
            }
        }
        if changed { persist() }
    }

    /// Selects non-film items from Continue Watching to inspect in the background:
    /// hidden finished series and legacy finished entries first, followed by recent visible series
    /// (so titles marked watched on the site or another device also auto-hide).
    func seriesCompletionCheckCandidates(
        from items: [MediaItem],
        checkedAt: [String: Date],
        now: Date = Date(),
        cooldown: TimeInterval = 15 * 60,
        passiveLimit: Int = 12,
        idFromPath: (String) -> String?
    ) -> [(item: MediaItem, postId: String)] {
        var priority: [(MediaItem, String)] = []
        var passive: [(MediaItem, String)] = []
        for item in items {
            guard !item.path.hasPrefix("/films/"),
                  let postId = idFromPath(item.path) else { continue }
            let latest = last(postId: postId)
            if latest?.isMovie == true { continue }
            let legacyFinished = latest != nil && latest!.isFinished && latest!.isFinalEpisode == nil
            if !legacyFinished,
               let lastCheck = checkedAt[postId],
               now.timeIntervalSince(lastCheck) < cooldown {
                continue
            }
            if legacyFinished || isSeriesHidden(postId: postId) {
                priority.append((item, postId))
            } else if passive.count < passiveLimit {
                passive.append((item, postId))
            }
        }
        return priority + passive
    }

    // A remote launch may arrive before the player has published its exit to the menu.
    func latestForPlayback(postId: String) -> Entry? {
        if let checkpoint, checkpoint.postId == postId { return checkpoint }
        return last(postId: postId)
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
        if !entry.isMovie, var state = watchedSeries[entry.postId] {
            if entry.canResume {
                state.pausedForRewatch = true
                watchedSeries[entry.postId] = state
            } else if entry.isFinished && entry.isFinalEpisode == true {
                state.pausedForRewatch = false
                watchedSeries[entry.postId] = state
            }
        }
        persist()
        return entry
    }

    /// Forgets every saved position of a title (e.g. after removing it from "continue watching").
    func remove(postId: String) {
        if checkpoint?.postId == postId { checkpoint = nil }
        entries = entries.filter { $0.value.postId != postId }
        watchedSeries.removeValue(forKey: postId)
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
        if watchedSeries.isEmpty {
            defaults.removeObject(forKey: Self.watchedSeriesKey)
        } else if let data = try? JSONEncoder().encode(watchedSeries) {
            defaults.set(data, forKey: Self.watchedSeriesKey)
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
