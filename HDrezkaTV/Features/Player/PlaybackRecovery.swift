import Foundation

/// A growing buffer and a moving playhead are different signals. Only arm after
/// an underrun during playback. All decisions run on the player's clock tick.
struct UnderrunRecovery {
    enum Action { case none, resume, advanced, reload }
    private var onset: (time: Double, position: Double)?
    private var attempted: Double?
    private var previous: Double?
    private var threshold = 6.0
    var pending: Bool { onset != nil }

    mutating func cancel() {
        onset = nil
        attempted = nil
    }

    mutating func stalled(now: Double, position: Double, ahead: Double) {
        guard onset == nil, ahead < 0.5, position.isFinite, position > 0 else { return }
        onset = (now, position)
        threshold = now - (previous ?? -.infinity) < 120 ? 12 : 6
        previous = now
    }

    mutating func tick(now: Double, position: Double, ahead: Double, rate: Double,
                       remaining: Double, waiting: Bool, intended: Bool) -> Action {
        guard let start = onset else { return .none }
        guard intended, (0.5...2).contains(rate), remaining > 0,
              position.isFinite, position >= start.position - 0.1 else {
            cancel()
            return .none
        }
        if position > start.position + 0.1 {
            let forced = attempted != nil
            cancel()
            return forced ? .advanced : .none
        }
        if let attempted {
            guard now - attempted >= 2 else { return .none }
            cancel()
            return .reload
        }
        guard waiting, now - start.time >= 2, ahead.isFinite,
              ahead >= threshold * rate || ahead + 0.05 >= remaining else { return .none }
        attempted = now
        return .resume
    }
}

/// Compare wall-clock time with the contiguous media frontier. An empty
/// stream is still handled by BufferForecast, including when metrics are absent.
struct DeliveryTrend {
    private var anchor: (now: Double, position: Double, ahead: Double, rate: Double)?
    private var previous: (duration: Double, elapsed: Double, end: Double)?
    private var sustainedSlow = false
    private(set) var atRisk = false
    private var recoveredAt: Double?

    mutating func transfer(seconds: Double, elapsed: Double, rate: Double, end: Double) {
        guard seconds > 0, seconds.isFinite, elapsed > 0, elapsed.isFinite, rate > 0 else { return }
        defer { previous = (seconds, elapsed, end) }
        guard let last = previous, end - elapsed >= last.end - 0.15,
              end - elapsed - last.end < 3 else { sustainedSlow = false; return }
        sustainedSlow = (last.elapsed + elapsed) * rate > (last.duration + seconds) * 1.1
    }

    mutating func update(now: Double, position: Double, ahead: Double, rate: Double,
                         duration: Double, capacity: Double) {
        guard position.isFinite, ahead.isFinite, ahead > 0, (0.5...2).contains(rate),
              duration - position - ahead > 3 * rate else { self = Self(); return }
        let high = min(60 * rate, max(8, capacity * 0.8))
        let here = (now, position, ahead, rate)
        guard let base = anchor, now > base.now, base.rate == rate,
              abs(position - base.position - (now - base.now) * rate) < 1.5 else {
            self = Self()
            anchor = here
            return
        }
        let interval = now - base.now
        let progress = position - base.position
        let loss = base.ahead - ahead
        if ahead >= high {
            atRisk = false
            recoveredAt = nil
            anchor = here
            sustainedSlow = false
            return
        }
        if loss > 0.5 * rate, progress > rate * 2,
           sustainedSlow || (interval >= 12 && loss > 0.1 * progress && loss < progress - 0.35) {
            atRisk = true
            recoveredAt = nil
        }
        if atRisk && loss < -rate {
            if recoveredAt == nil { recoveredAt = now }
            if now - (recoveredAt ?? now) >= 6 { atRisk = false; recoveredAt = nil }
        } else { recoveredAt = nil }
        if interval >= 12 && !atRisk || interval >= 24 { anchor = here }
    }
}

// AVKit can report both empty and full while evaluating an already buffered seek.
// Follow the playhead, keeping both corrective steps on the same item.
struct BufferedSeekRecovery {
    enum Action { case none, wait, resume, realign, advanced, reload }
    private var target: Double?
    private var since = 0.0
    private var resumedAt: Double?
    private var realignedAt: Double?

    mutating func cancel() { self = Self() }

    mutating func jump(now: Double, position: Double) {
        // An internal realignment may itself send a timeJumped notification.
        if let target, abs(position - target) < 0.25 { return }
        cancel()
        guard position.isFinite, position > 0 else { return }
        target = position
        since = now
    }

    mutating func tick(now: Double, position: Double, ahead: Double, rate: Double,
                       intended: Bool, waiting: Bool) -> Action {
        guard let target else { return .none }
        guard intended, position.isFinite else { cancel(); return .none }
        if abs(position - target) >= 0.25 {
            let acted = resumedAt != nil
            cancel()
            return acted ? .advanced : .none
        }
        if let realignedAt {
            guard now - realignedAt >= 3 else { return .wait }
            cancel()
            return .reload
        }
        guard ahead >= 2 * max(1, rate) else { cancel(); return .none }
        if let resumedAt {
            guard now - resumedAt >= 2 else { return .wait }
            realignedAt = now
            return .realign
        }
        guard waiting else {
            if now - since > 2 { cancel() }
            return .none
        }
        guard now - since >= 1.5 else { return .wait }
        resumedAt = now
        return .resume
    }
}

// Only MP4 reached as a fallback from HLS is eligible. A healthy direct file,
// explicit MP4 selection, manual pause or a new seek must not start a reload.
struct FallbackRecovery {
    private var stalledAt: (time: Double, position: Double)?
    private var lastReturn: Double?

    mutating func cancel() { stalledAt = nil }

    mutating func stalled(now: Double, position: Double) {
        guard position.isFinite, position > 0, stalledAt == nil else { return }
        stalledAt = (now, position)
    }

    mutating func shouldReturn(now: Double, position: Double, ahead: Double, rate: Double,
                               waiting: Bool, intended: Bool, hasHLS: Bool) -> Bool {
        guard let onset = stalledAt else { return false }
        guard intended, hasHLS, position.isFinite, abs(position - onset.position) < 0.25,
              ahead.isFinite, ahead < 3 * rate, now - onset.time < 8 else {
            cancel()
            return false
        }
        guard waiting, now - onset.time >= 1.5 else { return false }
        cancel()
        guard now - (lastReturn ?? -.infinity) >= 60 else { return false }
        lastReturn = now
        return true
    }
}
