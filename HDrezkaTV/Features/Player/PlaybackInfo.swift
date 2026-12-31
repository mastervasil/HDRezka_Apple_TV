import Foundation

/// The transport bar only needs rounded display values, independent of logging.
enum PlaybackInfo {
    static func seconds(_ ahead: Double) -> Int? {
        guard ahead.isFinite, ahead >= 0 else { return nil }
        return Int(exactly: ahead.rounded(.down))
    }

    static func line(season: String?, episode: String?, seconds: Int?, rates: PlaybackRates = .init()) -> String? {
        var fields: [String] = []
        if let season, !season.isEmpty, let episode, !episode.isEmpty {
            fields.append(String(localized: "Сезон \(season)"))
            fields.append(String(localized: "Серия \(episode)"))
        }
        if let seconds {
            fields.append(String(localized: "Буфер \(seconds) с"))
            if let stream = rates.stream { fields.append(String(localized: "Поток \(stream) Мбит/с")) }
            if let download = rates.download { fields.append(String(localized: "Загрузка \(download) Мбит/с")) }
        }
        return fields.isEmpty ? nil : fields.joined(separator: " · ")
    }
}

/// Bottom offset of the primary subtitle view inside `contentOverlayView`.
/// Keeps the constraint local to the overlay so transport-bar animations do not wait on
/// `AVPlayerViewController.view` to relayout `unobscuredContentGuide`.
enum SubtitlePlacement {
    static let bottomMargin: Double = 90
    static let aboveControlsGap: Double = 30
    static let fallbackControlsInset: Double = 300
    static let minimumControlsInset: Double = 120

    static func bottomOffset(controlsVisible: Bool, unobscuredBottomInset: Double?, cachedControlsInset: Double?) -> Double {
        guard controlsVisible else { return -bottomMargin }
        let inset: Double
        if let unobscuredBottomInset, unobscuredBottomInset.isFinite, unobscuredBottomInset > minimumControlsInset {
            inset = unobscuredBottomInset
        } else if let cachedControlsInset, cachedControlsInset.isFinite, cachedControlsInset > minimumControlsInset {
            inset = cachedControlsInset
        } else {
            inset = fallbackControlsInset
        }
        return -(inset + aboveControlsGap)
    }

    /// Vertical translation relative to the resting `-bottomMargin` constraint (0 at rest, negative when lifted).
    static func translationY(controlsVisible: Bool, unobscuredBottomInset: Double?, cachedControlsInset: Double?) -> Double {
        bottomOffset(controlsVisible: controlsVisible,
                     unobscuredBottomInset: unobscuredBottomInset,
                     cachedControlsInset: cachedControlsInset) + bottomMargin
    }

    enum RemotePress {
        case select, playPause, arrow, other
    }

    /// Whether a remote press while the transport bar is hidden is expected to reveal it.
    /// On tvOS, pressing Select or Play/Pause while paused with a hidden bar resumes playback
    /// without showing the transport bar, so pre-lifting would lift subtitles and drop them back.
    static func shouldPreLiftOnPress(_ press: RemotePress, isPaused: Bool) -> Bool {
        switch press {
        case .arrow:
            return true
        case .select, .playPause:
            return !isPaused
        case .other:
            return false
        }
    }
}

struct PlaybackRates: Equatable {
    var stream: String?
    var download: String?

    static func label(_ bits: Double) -> String? {
        guard bits.isFinite, bits > 0, bits < 1e15 else { return nil }
        let value = bits / 1_000_000
        if value < 0.05 { return "<" + 0.1.formatted() }
        return value.formatted(.number.precision(.fractionLength(value < 100 ? 0...1 : 0...0)))
    }
}

/// Average the last three network transfers, excluding idle time between requests.
/// AVPlayer's access log fills gaps for MP4 and streams with separate audio.
struct StreamRates {
    private struct Segment {
        let bits: Double
        let duration: Double
        let elapsed: Double
    }
    private var recent: [Segment] = []

    mutating func record(bytes: Int64, duration: Double, milliseconds: Double?) {
        guard bytes > 0, duration.isFinite, duration > 0,
              let milliseconds, milliseconds.isFinite, milliseconds > 0 else { return }
        recent.append(Segment(bits: Double(bytes) * 8, duration: duration, elapsed: milliseconds / 1000))
        if recent.count > 3 { recent.removeFirst() }
    }

    func display(video: Double, audio: Double, indicated: Double, observed: Double,
                 bytes: Int64, mediaDuration: Double) -> PlaybackRates {
        let bits = recent.reduce(0) { $0 + $1.bits }
        let stream = recent.isEmpty ? 0 : bits / recent.reduce(0) { $0 + $1.duration }
        let download = recent.isEmpty ? 0 : bits / recent.reduce(0) { $0 + $1.elapsed }
        let average = video > 0 ? video + max(0, audio) : 0
        let measured = mediaDuration > 0 && bytes > 0 ? Double(bytes) * 8 / mediaDuration : 0
        return PlaybackRates(
            stream: [stream, average, measured, indicated].lazy.compactMap(PlaybackRates.label).first,
            download: PlaybackRates.label(download) ?? PlaybackRates.label(observed))
    }
}

/// Created once per episode. Quality changes and HLS handoffs keep the same choice.
struct EpisodePlayback {
    var autoplayNext = true

    enum EndAction { case advance, returnToPage }

    func endAction(hasNext: Bool) -> EndAction {
        autoplayNext && hasNext ? .advance : .returnToPage
    }
}
