import Foundation

/// Measured in seconds of media, except monotonic timestamps and the runway at the selected rate.
struct BufferForecast {
    struct Plan: Equatable {
        let edge: Double
        let target: Double
        let rate: Double

        func stillNeeded(position: Double, ahead: Double, speed: Double) -> Bool {
            position.isFinite && ahead.isFinite && abs(speed - rate) < 0.01 &&
            position + ahead <= edge + 0.35 && position <= target + 0.25 &&
            position + ahead >= edge - 0.35
        }

        // Require a continuous stretch past the old frontier and matching presentation times.
        func canSwitch(position: Double, candidate: Double, buffered: Double) -> Bool {
            abs(candidate - target) <= 0.09 && position >= target - 0.035 &&
            abs(candidate - position) <= 0.25 && candidate + buffered >= edge + 2 * rate
        }
    }

    private var anchor: (edge: Double, position: Double, at: Double)?
    private var attempts: [Double] = []
    mutating func reset() { anchor = nil }

    mutating func evaluate(now: Double, position: Double, ahead: Double, speed: Double,
                           duration: Double) -> Plan? {
        let edge = position + ahead
        guard now.isFinite, position.isFinite, ahead.isFinite, speed.isFinite, duration.isFinite,
              speed >= 0.5, speed <= 2, ahead > 0, duration > edge + 3 * speed else {
            reset()
            return nil
        }
        guard let last = anchor, now >= last.at, position >= last.position,
              abs(edge - last.edge) < 0.35 else {
            anchor = (edge, position, now)
            return nil
        }
        let runway = ahead / speed
        guard now - last.at >= 12, position - last.position >= 5 * speed,
              runway <= 30, runway >= 7 else { return nil }
        attempts.removeAll { now - $0 >= 120 }
        guard attempts.count < 3, now - (attempts.last ?? -.infinity) >= 35 else { return nil }
        attempts.append(now)
        reset()
        return Plan(edge: edge, target: edge - 4 * speed, rate: speed)
    }
}

#if os(tvOS)
import AVFoundation

/// One muted, paused candidate for the same rendition. No UI or history attached.
@MainActor
final class StreamReserve {
    let plan: BufferForecast.Plan
    let player: AVPlayer
    let item: AVPlayerItem
    let source: Int
    let started: Double
    private var observation: NSKeyValueObservation?
    private var seeking = false
    private(set) var prepared = false
    private(set) var failed = false
    var announced = false
    private var cancelled = false
    private weak var primary: AVPlayer?
    private var boundary: Any?

    init(plan: BufferForecast.Plan, url: URL, source: Int, started: Double) {
        self.plan = plan
        self.source = source
        self.started = started
        let item = AVPlayerItem(url: url)
        item.preferredForwardBufferDuration = 16 * plan.rate
        self.item = item
        player = AVPlayer()
        player.isMuted = true
        player.allowsExternalPlayback = false
        player.automaticallyWaitsToMinimizeStalling = true
    }

    func start(alongside primary: AVPlayer, crossing: @escaping @MainActor () -> Void) {
        self.primary = primary
        let time = CMTime(seconds: plan.target, preferredTimescale: 600)
        boundary = primary.addBoundaryTimeObserver(forTimes: [NSValue(time: time)], queue: .main) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.cancelled else { return }
                crossing()
            }
        }
        observation = item.observe(\.status, options: [.new]) { [weak self] _, _ in
            DispatchQueue.main.async { self?.prepare() }
        }
        player.replaceCurrentItem(with: item)
        prepare()
    }

    private func prepare() {
        guard !cancelled, !seeking, item.status == .readyToPlay else { return }
        seeking = true
        let time = CMTime(seconds: plan.target, preferredTimescale: 600)
        player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] ok in
            DispatchQueue.main.async {
                guard let self, !self.cancelled else { return }
                guard ok, self.player.status == .readyToPlay, self.player.rate == 0 else {
                    self.failed = true
                    return
                }
                self.player.preroll(atRate: Float(self.plan.rate)) { [weak self] ready in
                    DispatchQueue.main.async {
                        guard let self, !self.cancelled else { return }
                        self.prepared = ready
                        self.failed = !ready
                    }
                }
            }
        }
    }

    var position: Double { player.currentTime().seconds }
    var ahead: Double {
        PlaybackSample.bufferAhead(position, ranges: item.loadedTimeRanges.map {
            ($0.timeRangeValue.start.seconds, $0.timeRangeValue.end.seconds)
        })
    }

    func detach(promoting: Bool = false) {
        guard !cancelled else { return }
        cancelled = true
        if let boundary { primary?.removeTimeObserver(boundary) }
        boundary = nil
        observation = nil
        if !promoting {
            player.cancelPendingPrerolls()
            item.cancelPendingSeeks()
            player.replaceCurrentItem(with: nil)
        }
    }
}
#endif
