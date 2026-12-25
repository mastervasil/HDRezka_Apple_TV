import Foundation

/// Per-item evidence. A failed request must not advance the last successful segment time.
struct StreamHealth {
    private(set) var success: Double?
    private(set) var timeout: Double?

    mutating func noteError(_ code: Int?, at now: Double) {
        if code == NSURLErrorTimedOut { timeout = now }
    }

    mutating func noteSegment(status: Int?, error: Int?, at now: Double) {
        if error != nil || status.map({ !(200...299).contains($0) }) == true {
            noteError(error, at: now)
        } else {
            success = now
            timeout = nil
        }
    }

    func timedOut(at now: Double) -> Bool {
        guard let timeout else { return false }
        return (0...90).contains(now - timeout)
    }

    func age(at now: Double) -> Double? { success.map { max(0, now - $0) } }
}

/// Only repair a jump of about one segment directly after a real underrun.
/// A user navigation, a pause or a new item discards the pending correction.
struct StallRewind {
    private var anchor: (time: Double, position: Double)?
    private var jumped = false
    var needsCheck: Bool { anchor != nil }
    private var lastCorrection: Double?
    private var lastNavigation: Double?

    mutating func clear() { anchor = nil; jumped = false }

    mutating func userNavigated(at now: Double) {
        clear()
        lastNavigation = now
    }

    mutating func stalled(at now: Double, position: Double, ahead: Double) {
        if let anchor, now - anchor.time <= 3 { return }
        clear()
        guard position.isFinite, position > 3, ahead < 0.5,
              now - (lastCorrection ?? -.infinity) >= 30,
              now - (lastNavigation ?? -.infinity) >= 3 else { return }
        anchor = (now, position)
    }

    mutating func jump(at now: Double, to position: Double) {
        guard let anchor else { return }
        let delta = anchor.position - position
        // AVPlayer may first announce a discontinuity at the same timestamp.
        if abs(delta) < 0.35 && !jumped { return }
        guard !jumped, (0...1.5).contains(now - anchor.time), (3...7).contains(delta)
        else { clear(); return }
        jumped = true
    }

    mutating func correction(at now: Double, position: Double, ahead: Double) -> Double? {
        guard let anchor else { return nil }
        guard (0...3).contains(now - anchor.time) else { clear(); return nil }
        guard jumped else { return nil }
        guard (0.5...7).contains(anchor.position - position) else { clear(); return nil }
        guard ahead.isFinite, position + ahead >= anchor.position + 1 else { return nil }
        clear()
        lastCorrection = now
        return anchor.position
    }
}

enum ReserveReason: String, Encodable {
    case draining
    case inactive, notReady, recovering, seeking, preview, nearEnd, notPlaying
    case external, memory, disabled, notHLS, unavailable, limit, invalid
    case tracking, plenty, tooLate, confirming, cooldown, full
    case timeout, staleSegment, stalledEdge, preparing, ready, failed
    case refilled, expired, changed, misaligned, insufficient, missed, userNavigation
}

/// Measured in seconds of media, except monotonic timestamps and the runway at the selected rate.
struct BufferForecast {
    struct Plan: Equatable {
        let edge: Double
        let target: Double
        let rate: Double

        func stillNeeded(position: Double, ahead: Double, speed: Double) -> Bool {
            position.isFinite && ahead.isFinite && abs(speed - rate) < 0.01 &&
            position + ahead <= edge + 2 * rate && position <= target + 0.25 &&
            position + ahead >= edge - 0.35
        }

        // Require a continuous stretch past the old frontier and matching presentation times.
        func canSwitch(position: Double, candidate: Double, buffered: Double) -> Bool {
            abs(candidate - target) <= 0.09 && position >= target - 0.035 &&
            abs(candidate - position) <= 0.25 && candidate + buffered >= edge + 2 * rate
        }
    }

    // A drifting edge is expected on a congested connection. Compare the
    // candidate with the *current* frontier, not the one at preparation time.
    mutating func drainingPlan(now: Double, position: Double, ahead: Double,
                               speed: Double, duration: Double) -> Plan? {
        guard (0.5...2).contains(speed), (6...40).contains(ahead / speed),
              duration > position + ahead + 3 * speed else { return nil }
        attempts.removeAll { now - $0 >= 120 }
        guard attempts.count < 3, now - (attempts.last ?? -.infinity) >= 15 else { return nil }
        failedAt = nil
        attempts.append(now)
        reset()
        reason = .draining
        return Plan(edge: position + ahead, target: position + min(10 * speed, ahead - 3 * speed), rate: speed)
    }

    private var anchor: (edge: Double, position: Double, at: Double)?
    private var attempts: [Double] = []
    private var failedAt: Double?
    private(set) var reason: ReserveReason = .tracking
    mutating func reset() { anchor = nil }

    /// A reserve that failed to prepare should not block a retry for the full 35 s
    /// cooldown while buffer still remains; the 3-per-120 s cap still bounds retries.
    mutating func noteFailure(at now: Double) {
        guard now.isFinite, let last = attempts.last, now >= last else { return }
        failedAt = now
    }

    mutating func evaluate(now: Double, position: Double, ahead: Double, speed: Double,
                           duration: Double, health: StreamHealth = StreamHealth(),
                           full: Bool = false) -> Plan? {
        let edge = position + ahead
        guard now.isFinite, position.isFinite, ahead.isFinite, speed.isFinite, duration.isFinite,
              speed >= 0.5, speed <= 2, ahead > 0 else {
            reason = .invalid
            reset()
            return nil
        }
        guard duration > edge + 3 * speed else {
            reason = .nearEnd
            reset()
            return nil
        }
        guard let last = anchor, now >= last.at, position >= last.position,
              abs(edge - last.edge) < 0.35 else {
            reason = .tracking
            anchor = (edge, position, now)
            return nil
        }
        // A full flag describes the internal buffer, not the continuous range ahead.
        // Never discard the measured frontier just because this flag is set.
        let runway = ahead / speed
        let timeout = health.timedOut(at: now)
        let stale = (health.age(at: now) ?? 0) >= 20
        guard runway <= (timeout ? 40 : 30) else { reason = .plenty; return nil }
        guard runway >= 7 else { reason = .tooLate; return nil }
        let confirmation: Double = timeout ? 6 : (stale ? 8 : 12)
        guard now - last.at >= confirmation, position - last.position >= 5 * speed else {
            reason = .confirming
            return nil
        }
        if full && !timeout && !stale && now - last.at < 18 {
            reason = .full
            return nil
        }
        attempts.removeAll { now - $0 >= 120 }
        guard attempts.count < 3 else { reason = .limit; return nil }
        let cooldown: Double = (failedAt.map { $0 >= (attempts.last ?? .infinity) } ?? false) ? 12 : 35
        guard now - (attempts.last ?? -.infinity) >= cooldown else { reason = .cooldown; return nil }
        reason = timeout ? .timeout : (stale ? .staleSegment : .stalledEdge)
        failedAt = nil
        attempts.append(now)
        reset()
        return Plan(edge: edge, target: edge - 4 * speed, rate: speed)
    }
}

/// A terminal failure during a pause invalidates the session even when AVPlayer
/// still advertises buffered ranges. The playhead remains owned by the user.
struct PausedRecovery {
    enum Action: Equatable { case wait, discard, deferUntilPlay, replacePaused, replacePlaying, reload }
    enum Candidate { case preparing, ready, failed }
    let position: Double
    let duration: Double
    let started: Double
    private var resumeAt: Double?

    init(position: Double, duration: Double, started: Double) {
        self.position = position
        self.duration = duration
        self.started = started
    }

    func matches(_ current: Double) -> Bool { abs(current - position) <= 0.25 }

    func usable(position candidate: Double, duration length: Double, ahead: Double) -> Bool {
        abs(candidate - position) <= 0.09 && length.isFinite && length > position &&
        (duration <= 0 || abs(length - duration) < 0.5) &&
        ahead.isFinite && ahead >= min(2, length - position)
    }

    mutating func action(at now: Double, current: Double, state: PlaybackSample.Transport,
                         rate: Double, candidate: Candidate) -> Action {
        guard matches(current) else { return .discard }
        let paused = state == .paused && rate == 0
        let wantsPlay = (state == .waiting || state == .playing) && rate > 0
        guard paused || wantsPlay else { return .wait }
        if paused { resumeAt = nil }
        if candidate == .ready { return paused ? .replacePaused : .replacePlaying }
        if candidate == .failed || now - started >= 20 {
            return paused ? .deferUntilPlay : .reload
        }
        if wantsPlay {
            if let resumeAt, now - resumeAt >= 1.5 { return .reload }
            if resumeAt == nil { resumeAt = now }
        }
        return .wait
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
    let moving: Bool
    private var observation: NSKeyValueObservation?
    private var seeking = false
    private(set) var prepared = false
    private(set) var failed = false
    var announced = false
    private var cancelled = false
    private weak var primary: AVPlayer?
    private var boundary: Any?

    init(plan: BufferForecast.Plan, url: URL, source: Int, started: Double, moving: Bool = false) {
        self.moving = moving
        self.plan = plan
        self.source = source
        self.started = started
        let item = AVPlayerItem(url: url)
        // Avoid downloading 16–45 s of media at 0:00 before seeking to plan.target.
        item.preferredForwardBufferDuration = plan.target > 2 ? 1 : (moving ? 45 : 16) * plan.rate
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
        prime()
    }

    // Paused repair needs no boundary observer on the failed player.
    func prime() {
        guard !cancelled, observation == nil else { return }
        observation = item.observe(\.status, options: [.new]) { [weak self] _, _ in
            DispatchQueue.main.async { self?.prepare() }
        }
        player.replaceCurrentItem(with: item)
        prepare()
    }

    private func prepare() {
        guard !cancelled, !seeking, item.status == .readyToPlay else { return }
        seeking = true
        item.preferredForwardBufferDuration = (moving ? 45 : 16) * plan.rate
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

/// After replacing a failed HLS player on pause, AVKit can jump to zero
/// just before Play. Protect only that first resume. Explicit scrubbing wins.
struct PausedResume {
    private(set) var target: Double?

    mutating func arm(at position: Double) {
        target = position.isFinite && position > 15 ? position : nil
    }

    mutating func clear() { target = nil }

    mutating func correction(position: Double, playing: Bool) -> Double? {
        guard let target, position.isFinite else { return nil }
        if (0...1).contains(position) {
            clear()
            return target
        }
        if playing || abs(position - target) > 0.5 { clear() }
        return nil
    }
}
