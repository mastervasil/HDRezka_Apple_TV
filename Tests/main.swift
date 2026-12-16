import Foundation

precondition(PlaybackSample.bufferAhead(5, ranges: [(25,90), (0,8), (8,11)]) == 6)
precondition(PlaybackSample.bufferAhead(8, ranges: [(0,5), (10,14)]) == 0)
var stall = PlaybackStall()
func blocked(_ time: Double, _ state: PlaybackSample.Transport, _ seconds: Double = 4, _ buffer: Double = 0) -> Bool {
    stall.blocked(at: time, position: seconds, ahead: buffer, state: state)
}
precondition(!blocked(0,.playing) && !blocked(4,.playing) && blocked(8,.playing))
precondition(!blocked(9,.waiting) && !blocked(12.9,.waiting) && blocked(13,.waiting))
precondition(!blocked(30,.playing) && !blocked(90,.paused) && !blocked(190,.paused))
precondition(!blocked(200,.waiting) && !blocked(220,.waiting,4,1) && !blocked(223,.waiting,4,1.5))
precondition(!blocked(250,.playing,12) && !blocked(270,.playing,15) && !blocked(290,.playing,5))
print("Clock and buffer OK")

let begin = Date(timeIntervalSinceReferenceDate: 0)
func timing(_ elapsed: Double?, task: Double? = nil, resource: Double = 0, cached: Bool = false) -> SegmentTiming {
    SegmentTiming(cached: cached, start: begin, end: elapsed.map { begin.addingTimeInterval($0) },
                  task: task, resource: resource)
}
let transfer = timing(0.125, task: 0.5)
precondition(transfer.source == .transaction && transfer.milliseconds == 125)
precondition(timing(0.00025).milliseconds == 0.25)
precondition(timing(0, task: 0.75).source == .task)
precondition(timing(nil, task: 0.75).milliseconds == 750)
precondition(timing(-1, task: .nan, resource: 1).source == .resource)
precondition(timing(nil, task: .infinity, resource: 3600).source == .unavailable)
precondition(timing(0, task: 0).milliseconds == nil)
let cached = timing(0.125, task: 0.75, cached: true)
precondition(cached.source == .cache && cached.milliseconds == nil)
var missing = PlaybackSample(event: .heartbeat)
missing.segmentTiming = cached.source
missing.segmentMS = cached.milliseconds
let fields = try JSONSerialization.jsonObject(with: JSONEncoder().encode(missing)) as! [String: Any]
precondition(fields["segmentTiming"] as? String == "cache" && fields["segmentMS"] == nil)
print("HLS transaction timing, fallback, missing metrics and cache OK")

let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
let ring = PlaybackFiles(directory: dir, capacity: 1024)
for index in 0..<150 {
    var record = PlaybackSample(event: .heartbeat)
    record.seconds = Double(index)
    try ring.append(record)
    let urls = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
    precondition(urls.count <= 2)
    for url in urls {
        let content = try Data(contentsOf: url)
        precondition(content.count <= 1024)
        for line in content.split(separator: 10) {
            let json = try JSONSerialization.jsonObject(with: Data(line)) as! [String: Any]
            precondition(json["event"] as? String == "heartbeat")
            precondition(json["url"] == nil && json["title"] == nil)
        }
    }
}
let logs = try FileManager.default.contentsOfDirectory(atPath: dir.path)
precondition(Set(logs) == ["current.jsonl","previous.jsonl"])
try ring.clear()
let empty = try FileManager.default.contentsOfDirectory(atPath: dir.path)
precondition(empty.isEmpty)
try FileManager.default.removeItem(at: dir)
print("Rotation and clear OK")

// Rounded timings reproduce a stall with 45 seconds of playback and no new data.
var forecast = BufferForecast()
func sample(_ now: Double, _ position: Double, _ buffer: Double, _ rate: Double = 1,
            _ duration: Double = 3600) -> BufferForecast.Plan? {
    forecast.evaluate(now: now, position: position, ahead: buffer, speed: rate, duration: duration)
}
precondition(sample(0, 685, 53) == nil && sample(20, 705, 45) == nil)
let plan = sample(41, 726, 24)!
precondition(plan.edge == 750 && plan.target == 746)
precondition(plan.stillNeeded(position: 733, ahead: 17, speed: 1))
precondition(!plan.stillNeeded(position: 733, ahead: 23, speed: 1))
precondition(!plan.stillNeeded(position: 733, ahead: 17, speed: 2))
precondition(!plan.canSwitch(position: 745, candidate: 746, buffered: 10))
precondition(!plan.canSwitch(position: 746, candidate: 746, buffered: 4))
precondition(!plan.canSwitch(position: 746, candidate: 744, buffered: 12))
precondition(!plan.canSwitch(position: 747, candidate: 746, buffered: 12))
precondition(plan.canSwitch(position: 746.04, candidate: 746, buffered: 12))
forecast = BufferForecast()
for second in 0...200 {
    let time = Double(second)
    precondition(sample(time, time, 22 - Double(second % 6)) == nil)
}
forecast = BufferForecast()
precondition(sample(0, 0, 25) == nil)
forecast.reset()  // seek/pause
precondition(sample(13, 13, 12) == nil)
precondition(sample(15, 15, 10) == nil)
forecast = BufferForecast()
precondition(sample(0, 10, 50, 2) == nil)
let fast = sample(12, 34, 26, 2)!
precondition(fast.target == 52 && fast.canSwitch(position: 52, candidate: 52, buffered: 15))
forecast = BufferForecast()
precondition(sample(0, 20, 30, 1, 50) == nil && sample(15, 35, 15, 1, 50) == nil)
precondition(sample(0, 0, .nan) == nil && sample(12, 12, 17, 0) == nil)
forecast = BufferForecast()
var starts = 0
for window in 0..<6 {
    let t = Double(window * 18)
    _ = sample(t, t, 38)
    if sample(t + 13, t + 13, 25) != nil { starts += 1 }
}
precondition(starts == 3)
print("HLS reserve plan, timing, cancellation and rate limit OK")

// A request timed out, but AVPlayer kept claiming it could continue.
// Include the stronger case where "full" stays true until the underrun.
for full in [false, true] {
    for (edge, timeoutAhead, stall, jump, delay) in [
        (299.85, 55.5, 299.76, 294.0, 0.49),
        (425.92, 58.7, 425.78, 420.0, 0.65)
    ] {
        var health = StreamHealth()
        health.noteSegment(status: 200, error: nil, at: 0)
        var predictor = BufferForecast()
        var triggered: BufferForecast.Plan?
        for t in 0...75 {
            let now = Double(t)
            let ahead = 75 - now
            if ahead <= timeoutAhead && health.timeout == nil { health.noteError(-1001, at: now) }
            if let plan = predictor.evaluate(now: now, position: edge - ahead, ahead: ahead,
                                              speed: 1, duration: 3600, health: health, full: full) {
                precondition(triggered == nil && predictor.reason == .timeout)
                precondition(ahead == 40 && abs(plan.target - (edge - 4)) < 0.001)
                precondition(plan.canSwitch(position: plan.target, candidate: plan.target, buffered: 8))
                precondition(!plan.canSwitch(position: plan.target, candidate: plan.target, buffered: 4))
                triggered = plan
            }
        }
        precondition(triggered != nil)
        var rewind = StallRewind()
        rewind.stalled(at: 75, position: stall, ahead: edge - stall)
        rewind.jump(at: 75.2, to: stall + 0.1)
        rewind.jump(at: 75 + delay, to: jump)
        precondition(rewind.correction(at: 75.9, position: jump, ahead: 0) == nil)
        precondition(rewind.correction(at: 76, position: jump + 0.2, ahead: 4) == nil)
        precondition(rewind.correction(at: 76.3, position: jump + 0.5, ahead: 10) == stall)
        precondition(rewind.correction(at: 76.4, position: jump + 0.6, ahead: 12) == nil)
        rewind.stalled(at: 80, position: stall, ahead: 0)
        precondition(!rewind.needsCheck)
    }
}
var h = StreamHealth()
h.noteSegment(status: 200, error: nil, at: 1)
h.noteSegment(status: nil, error: -1001, at: 23)
h.noteSegment(status: 503, error: nil, at: 24)
precondition(h.timedOut(at: 25) && h.age(at: 25) == 24 && !h.timedOut(at: 114))
h.noteSegment(status: 206, error: nil, at: 28)
precondition(!h.timedOut(at: 29) && h.age(at: 29) == 1)
var f = BufferForecast()
for second in 0...120 {
    // An old segment, timeout or full flag alone must not trigger on a moving frontier.
    let t = Double(second)
    if second == 35 { h.noteError(-1001, at: t) }
    precondition(f.evaluate(now: t, position: t, ahead: 23 - Double(second % 6), speed: 1,
                            duration: 3600, health: h, full: true) == nil)
}
h.noteSegment(status: 200, error: nil, at: 125)
f = BufferForecast()
precondition(f.evaluate(now: 145, position: 10, ahead: 35, speed: 1, duration: 100, health: h, full: true) == nil)
precondition(f.evaluate(now: 153, position: 18, ahead: 27, speed: 1, duration: 100, health: h, full: true) != nil)
precondition(f.reason == .staleSegment)
for action in ["pause", "user", "forward", "long", "late", "small", "expired", "noJump"] {
    var r = StallRewind()
    r.stalled(at: 20, position: 120, ahead: 0.1)
    if action != "noJump" {
        let target: Double = ["forward": 126.0, "long": 110.0, "small": 118.0][action] ?? 114
        r.jump(at: action == "late" ? 22 : 20.3, to: target)
    }
    if action == "pause" { r.clear() }
    if action == "user" { r.userNavigated(at: 20.6) }
    precondition(r.correction(at: action == "expired" ? 24 : 20.9, position: 115, ahead: 12) == nil)
}
print("Timeout, stale segments, full flag, rollback and user navigation OK")

// Simulate a failed HLS session with apparently buffered data during a long pause.
let stoppedAt = 150.25
func pauseCase() -> PausedRecovery {
    PausedRecovery(position: stoppedAt, duration: 3600, started: 32.8)
}
var repair = pauseCase()
precondition(repair.usable(position: stoppedAt - 0.001, duration: 3600, ahead: 3))
precondition(!repair.usable(position: stoppedAt, duration: 3600, ahead: 0.5))
precondition(!repair.usable(position: stoppedAt - 5.8, duration: 3600, ahead: 80))
precondition(!repair.usable(position: stoppedAt, duration: 3610, ahead: 80))
precondition(!repair.usable(position: stoppedAt, duration: .nan, ahead: 80))
precondition(repair.action(at: 33, current: stoppedAt, state: .paused, rate: 0, candidate: .preparing) == .wait)
precondition(repair.action(at: 36, current: stoppedAt, state: .paused, rate: 0, candidate: .ready) == .replacePaused)
precondition(repair.action(at: 36, current: stoppedAt, state: .waiting, rate: 0, candidate: .ready) == .wait)
precondition(repair.action(at: 36, current: stoppedAt, state: .waiting, rate: 1, candidate: .ready) == .replacePlaying)
precondition(repair.action(at: 36, current: stoppedAt - 10, state: .waiting, rate: 1, candidate: .ready) == .discard)
precondition(repair.action(at: 36, current: stoppedAt + 0.4, state: .playing, rate: 1, candidate: .failed) == .discard)
repair = pauseCase()
precondition(repair.action(at: 53, current: stoppedAt, state: .paused, rate: 0, candidate: .preparing) == .deferUntilPlay)
precondition(repair.action(at: 245.0, current: stoppedAt, state: .waiting, rate: 1, candidate: .failed) == .reload)
repair = pauseCase()
precondition(repair.action(at: 34, current: stoppedAt, state: .waiting, rate: 1, candidate: .preparing) == .wait)
precondition(repair.action(at: 34.66, current: stoppedAt, state: .paused, rate: 0, candidate: .preparing) == .wait)
precondition(repair.action(at: 36, current: stoppedAt, state: .paused, rate: 0, candidate: .ready) == .replacePaused)
precondition(repair.action(at: 37, current: stoppedAt, state: .waiting, rate: 1, candidate: .preparing) == .wait)
precondition(repair.action(at: 38.6, current: stoppedAt, state: .waiting, rate: 1, candidate: .preparing) == .reload)
for state in [PausedRecovery.Candidate.preparing, .failed, .ready] {
    var pending = pauseCase()
    for t in [33.0, 38, 53, 245.0, 265.0] {
        let decision = pending.action(at: t, current: stoppedAt, state: .paused, rate: 0, candidate: state)
        precondition(decision != .replacePlaying && decision != .reload)
    }
}
print("Paused HLS failure, readiness, timeout, Play/Pause races and scrubbing OK")
