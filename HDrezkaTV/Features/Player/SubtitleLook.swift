import Foundation
import Observation

/// How subtitles look over the video and how far they are shifted in time.
/// Adapted from mrgsdev/HDRezka_macOS v2.1 (MIT).
@MainActor
@Observable
final class SubtitleLook {
    static let shared = SubtitleLook()

    enum Size: String, CaseIterable, Identifiable {
        case small, normal, large, huge

        var id: String { rawValue }

        var scale: CGFloat {
            switch self {
            case .small: 0.8
            case .normal: 1.0
            case .large: 1.3
            case .huge: 1.6
            }
        }

        var title: String {
            switch self {
            case .small: String(localized: "Мелкие")
            case .normal: String(localized: "Обычные")
            case .large: String(localized: "Крупные")
            case .huge: String(localized: "Очень крупные")
            }
        }
    }

    /// What sits behind the letters so they remain readable over a bright frame.
    enum Backdrop: String, CaseIterable, Identifiable {
        case shadow, translucent, black

        var id: String { rawValue }

        var title: String {
            switch self {
            case .shadow: String(localized: "Без фона")
            case .translucent: String(localized: "Полупрозрачный")
            case .black: String(localized: "Чёрный")
            }
        }
    }

    /// Seconds one menu press shifts the subtitles by.
    static let shiftStep = 0.25
    static let maxShift = 300.0

    private static let sizeKey = "subtitleSize"
    private static let backdropKey = "subtitleBackdrop"
    private static let shiftsKey = "subtitleShifts"

    private let defaults: UserDefaults

    var size: Size {
        didSet { defaults.set(size.rawValue, forKey: Self.sizeKey) }
    }

    var backdrop: Backdrop {
        didSet { defaults.set(backdrop.rawValue, forKey: Self.backdropKey) }
    }

    /// Seconds later than the file says (negative = earlier), keyed by "\(postId)|\(translatorId)".
    private var shifts: [String: Double] {
        didSet { defaults.set(shifts, forKey: Self.shiftsKey) }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        size = defaults.string(forKey: Self.sizeKey).flatMap(Size.init) ?? .normal
        backdrop = defaults.string(forKey: Self.backdropKey).flatMap(Backdrop.init) ?? .shadow
        shifts = defaults.dictionary(forKey: Self.shiftsKey) as? [String: Double] ?? [:]
    }

    func shift(for key: String) -> Double {
        shifts[key] ?? 0
    }

    func setShift(_ seconds: Double, for key: String) {
        let rounded = (seconds * 100).rounded() / 100
        let clamped = min(max(rounded, -Self.maxShift), Self.maxShift)
        shifts[key] = clamped == 0 ? nil : clamped
    }

    static func number(_ seconds: Double) -> String {
        abs(seconds).formatted(.number.precision(.fractionLength(0...2)))
    }

    /// «позже на 0,5 с», or nil when not moved.
    static func shiftText(_ seconds: Double) -> String? {
        if seconds == 0 { return nil }
        return seconds > 0
            ? String(localized: "позже на \(number(seconds)) с")
            : String(localized: "раньше на \(number(seconds)) с")
    }

    static func shiftMenuTitle(_ seconds: Double) -> String {
        shiftText(seconds).map { String(localized: "Сдвиг: \($0)") } ?? String(localized: "Сдвиг")
    }
}

/// Pure helpers for combining subtitles across dubs and distinguishing full vs forced tracks.
enum SubtitleCatalog {
    /// A forced track has less than half the lines of the original in the same language,
    /// or less than a quarter of another language, or fewer than 1 line per 3 minutes.
    static func isForced(
        track: SubtitleTrack,
        of dub: Translator,
        original: Translator?,
        subtitlesByDub: [Translator: [SubtitleTrack]],
        linesByFile: [URL: Int],
        duration: Double
    ) -> Bool {
        guard dub != original, let lines = linesByFile[track.url] else { return false }
        let originalTracks = original.flatMap { subtitlesByDub[$0] } ?? []
        if let same = originalTracks.first(where: { $0.label == track.label }).flatMap({ linesByFile[$0.url] }) {
            return lines * 2 < same
        }
        if let other = originalTracks.compactMap({ linesByFile[$0.url] }).max() {
            return lines * 4 < other
        }
        let others = linesByFile.filter { $0.key != track.url }.values.max() ?? 0
        return lines * 4 < others || (duration > 0 && Double(lines) * 3 < duration / 60)
    }

    /// One full and one forced track per language: preferring current dub, then original, then others.
    static func mergedTracks(
        current: Translator,
        original: Translator?,
        translators: [Translator],
        otherSources: [Translator],
        subtitlesByDub: [Translator: [SubtitleTrack]],
        linesByFile: [URL: Int],
        unreadFiles: Set<URL>,
        duration: Double
    ) -> [SubtitleTrack] {
        var full: [String: SubtitleTrack] = [:]
        var forced: [String: SubtitleTrack] = [:]
        var doubtful: [String: SubtitleTrack] = [:]

        for dub in [current] + otherSources {
            for track in subtitlesByDub[dub] ?? [] {
                if isForced(
                    track: track,
                    of: dub,
                    original: original,
                    subtitlesByDub: subtitlesByDub,
                    linesByFile: linesByFile,
                    duration: duration
                ) {
                    if forced[track.label] == nil { forced[track.label] = track.forced }
                } else if linesByFile[track.url] != nil || (dub == original && !unreadFiles.contains(track.url)) {
                    if full[track.label] == nil { full[track.label] = track }
                } else if dub == current || dub == original {
                    if doubtful[track.label] == nil { doubtful[track.label] = track }
                }
            }
        }
        full.merge(doubtful) { known, _ in known }

        var languages: [String] = []
        for dub in [original].compactMap({ $0 }) + translators {
            for track in subtitlesByDub[dub] ?? [] where !languages.contains(track.label) {
                languages.append(track.label)
            }
        }
        return languages.flatMap { [full[$0], forced[$0]].compactMap { $0 } }
    }

    /// Eligible top (second) subtitle tracks: full tracks in a different language than the primary.
    static func secondTracks(in tracks: [SubtitleTrack], primary: SubtitleTrack?) -> [SubtitleTrack] {
        tracks.filter { !$0.isForced && $0.label != primary?.label }
    }

    /// Clamp a seek target against a newly opened dub's duration (cuts can differ in length).
    static func clampedSeekTarget(_ target: Double, duration: Double) -> Double {
        guard duration > 0 else { return max(0, target) }
        return min(max(0, target), max(0, duration - 2))
    }
}
