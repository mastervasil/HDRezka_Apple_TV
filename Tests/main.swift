import Foundation

let qualities = ["480p", "1080p", "720p"].map { StreamQuality(label: $0, url: URL(string: "https://example.invalid/movie")!, fallbackURL: nil) }
precondition(QualityPreference.pick(from: qualities, allowPremium: true, preferred: "Лучшее")?.label == "1080p")
let ultra = StreamQuality(label: "1080p Ultra", url: URL(string: "https://example.invalid/movie")!, fallbackURL: nil, isPremium: true)
let fourK = StreamQuality(label: "4K", url: URL(string: "https://example.invalid/movie")!, fallbackURL: nil, isPremium: true)
let no4K = qualities + [ultra, StreamQuality(label: "360p", url: URL(string: "https://example.invalid/movie")!, fallbackURL: nil)]
precondition(fourK.rank == 21600 && fourK.rank > ultra.rank)
precondition(QualityPreference.pick(from: no4K, allowPremium: true, preferred: "4K") == ultra)
precondition(QualityPreference.pick(from: no4K, allowPremium: false, preferred: "4K")?.label == "1080p")
precondition(QualityPreference.pick(from: no4K + [fourK], allowPremium: true, preferred: "Лучшее") == fourK)
precondition(QualityPreference.pick(from: no4K + [fourK], allowPremium: true, preferred: "1080p")?.label == "1080p")
precondition(QualityPreference.pick(from: no4K + [fourK], allowPremium: true, preferred: "1080p Ultra") == ultra)
precondition(QualityPreference.pick(from: qualities, allowPremium: true, preferred: "4K HDR")?.label == "1080p")
let twoK = StreamQuality(label: "2K", url: URL(string: "https://example.invalid/movie")!, fallbackURL: nil, isPremium: true)
let with2K = no4K + [twoK]
let menu = (with2K + [fourK]).sorted { $0.rank > $1.rank }.map(\.label)
precondition(menu == ["4K", "2K", "1080p Ultra", "1080p", "720p", "480p", "360p"])
precondition(QualityPreference.options == ["Лучшее"] + menu)
for label in ["2K", "2к", "2 К HDR", "1440p"] {
    precondition(StreamQuality(label: label, url: URL(string: "https://example.invalid/movie")!, fallbackURL: nil).rank == 14400)
}
precondition(QualityPreference.pick(from: with2K, allowPremium: true, preferred: "4K") == twoK)
precondition(QualityPreference.pick(from: with2K, allowPremium: true, preferred: "Лучшее") == twoK)
precondition(QualityPreference.pick(from: with2K, allowPremium: false, preferred: "4K")?.label == "1080p")
precondition(QualityPreference.pick(from: no4K + [fourK], allowPremium: true, preferred: "2K") == ultra)
precondition(QualityPreference.pick(from: with2K, allowPremium: true, preferred: "1080p Ultra") == ultra)
print("Swift quality selection, 2K order and 4K/2K fallback OK")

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
// A failed reserve allows an earlier retry (12 s) while keeping the 35 s normal cooldown and 3/120 s limit.
do {
    var fh = StreamHealth()
    fh.noteSegment(status: 200, error: nil, at: 0)
    fh.noteError(-1001, at: 5)
    var retryForecast = BufferForecast()
    let edge = 200.0
    var firstPlan: BufferForecast.Plan?
    for t in 0...40 {
        let now = Double(t)
        let ahead = 75 - now
        if let p = retryForecast.evaluate(now: now, position: edge - ahead, ahead: ahead,
                                          speed: 1, duration: 3600, health: fh, full: true) {
            firstPlan = p
            break
        }
    }
    precondition(firstPlan != nil && retryForecast.reason == .timeout)
    retryForecast.reset()
    retryForecast.noteFailure(at: 42)
    precondition(retryForecast.evaluate(now: 42, position: edge - 33, ahead: 33, speed: 1, duration: 3600, health: fh, full: true) == nil)
    precondition(retryForecast.evaluate(now: 46, position: edge - 29, ahead: 29, speed: 1, duration: 3600, health: fh, full: true) == nil)
    let secondPlan = retryForecast.evaluate(now: 48, position: edge - 27, ahead: 27, speed: 1, duration: 3600, health: fh, full: true)
    precondition(secondPlan != nil && retryForecast.reason == .timeout)
    retryForecast.reset()
    precondition(retryForecast.evaluate(now: 50, position: edge - 25, ahead: 25, speed: 1, duration: 3600, health: fh, full: true) == nil)
    precondition(retryForecast.evaluate(now: 60, position: edge - 15, ahead: 15, speed: 1, duration: 3600, health: fh, full: true) == nil)
    precondition(retryForecast.reason == .cooldown)
    retryForecast.noteFailure(at: 52)
    let thirdPlan = retryForecast.evaluate(now: 61, position: edge - 14, ahead: 14, speed: 1, duration: 3600, health: fh, full: true)
    precondition(thirdPlan != nil)
    retryForecast.reset()
    retryForecast.noteFailure(at: 62)
    let edge2 = 300.0
    precondition(retryForecast.evaluate(now: 63, position: edge2 - 25, ahead: 25, speed: 1, duration: 3600, health: fh, full: true) == nil)
    precondition(retryForecast.evaluate(now: 75, position: edge2 - 13, ahead: 13, speed: 1, duration: 3600, health: fh, full: true) == nil)
    precondition(retryForecast.reason == .limit)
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

// Only the uninterrupted range ahead contributes to the transport subtitle.
func buffered(_ position: Double, _ ranges: [(Double, Double)]) -> Int? {
    PlaybackInfo.seconds(PlaybackSample.bufferAhead(position, ranges: ranges))
}
let fragments: [(Double, Double)] = [(0, 14), (130, 155), (20, 83), (83, 120.98)]
precondition(buffered(42, fragments) == 78)
precondition(buffered(43, fragments) == 77)
precondition(buffered(43, fragments + [(120.98, 125)]) == 82)
precondition(buffered(127, fragments) == 0)
precondition(buffered(140, fragments) == 15)
precondition(PlaybackInfo.seconds(0.99) == 0)
precondition(PlaybackInfo.seconds(.nan) == nil && PlaybackInfo.seconds(.infinity) == nil)
precondition(PlaybackInfo.line(season: nil, episode: nil, seconds: nil) == nil)
precondition(PlaybackInfo.line(season: nil, episode: nil, seconds: 78) == "Буфер 78 с")
precondition(PlaybackInfo.line(season: "1", episode: "5", seconds: 78) == "Сезон 1 · Серия 5 · Буфер 78 с")
precondition(PlaybackInfo.line(season: "1", episode: "5", seconds: nil) == "Сезон 1 · Серия 5")
precondition(PlaybackInfo.line(season: "2", episode: "10", seconds: 0) == "Сезон 2 · Серия 10 · Буфер 0 с")
precondition(SubtitlePlacement.bottomOffset(controlsVisible: false, unobscuredBottomInset: 245, cachedControlsInset: 245) == -90)
precondition(SubtitlePlacement.bottomOffset(controlsVisible: true, unobscuredBottomInset: 245, cachedControlsInset: 220) == -275)
precondition(SubtitlePlacement.bottomOffset(controlsVisible: true, unobscuredBottomInset: 0, cachedControlsInset: 245) == -275)
precondition(SubtitlePlacement.bottomOffset(controlsVisible: true, unobscuredBottomInset: nil, cachedControlsInset: nil) == -330)
precondition(SubtitlePlacement.translationY(controlsVisible: false, unobscuredBottomInset: 245, cachedControlsInset: 245) == 0)
precondition(SubtitlePlacement.translationY(controlsVisible: true, unobscuredBottomInset: 245, cachedControlsInset: nil) == -185)
precondition(SubtitlePlacement.translationY(controlsVisible: true, unobscuredBottomInset: nil, cachedControlsInset: nil) == -240)
precondition(SubtitlePlacement.shouldPreLiftOnPress(.playPause, isPaused: false))
precondition(SubtitlePlacement.shouldPreLiftOnPress(.select, isPaused: false))
precondition(!SubtitlePlacement.shouldPreLiftOnPress(.playPause, isPaused: true))
precondition(!SubtitlePlacement.shouldPreLiftOnPress(.select, isPaused: true))
precondition(SubtitlePlacement.shouldPreLiftOnPress(.arrow, isPaused: false))
precondition(SubtitlePlacement.shouldPreLiftOnPress(.arrow, isPaused: true))
precondition(!SubtitlePlacement.shouldPreLiftOnPress(.other, isPaused: false))
precondition(!SubtitlePlacement.shouldPreLiftOnPress(.other, isPaused: true))
print("Movie and series subtitles, advancing playback, pause refill, discontinuity and seek OK")

// A paused replacement can jump to zero at Play. Only correct the first unintended jump.
var resumeGuard = PausedResume()
precondition(resumeGuard.correction(position: 0, playing: true) == nil)
resumeGuard.arm(at: 5700.25)
precondition(resumeGuard.correction(position: 5700.250003, playing: false) == nil)
precondition(resumeGuard.correction(position: 0, playing: false) == 5700.25)
precondition(resumeGuard.correction(position: 0, playing: true) == nil)
resumeGuard.arm(at: 5700.25)
resumeGuard.clear() // user seeks to the start
precondition(resumeGuard.correction(position: 0, playing: true) == nil)
resumeGuard.arm(at: 5700.25)
precondition(resumeGuard.correction(position: 5700.30, playing: true) == nil)
precondition(resumeGuard.correction(position: 0, playing: true) == nil)
resumeGuard.arm(at: 5700.25)
precondition(resumeGuard.correction(position: 5680, playing: false) == nil)
precondition(resumeGuard.target == nil)
print("Paused replacement, zero jump, intentional seek and normal resume OK")

func progressAt(_ position: Double, episode: Bool = false, finalEpisode: Bool? = nil) -> WatchProgressStore.Entry {
    .init(postId: "42", translatorId: "1", seasonId: episode ? "1" : nil, episodeId: episode ? "5" : nil,
          position: position, duration: 6000, updatedAt: Date(), isFinalEpisode: finalEpisode)
}
precondition(!progressAt(5519).hideFromContinue && progressAt(5519).canResume)
precondition(progressAt(5520).hideFromContinue && progressAt(5520).isFinishedMovie && !progressAt(5520).canResume)
precondition(!progressAt(5700.25).canResume && progressAt(5700.25).isFinished)
precondition(progressAt(6000).hideFromContinue && !progressAt(6000).canResume)
precondition(!progressAt(6000, episode: true).hideFromContinue && progressAt(6000, episode: true).isFinished)
precondition(progressAt(6000, episode: true, finalEpisode: true).hideFromContinue && !progressAt(6000, episode: true, finalEpisode: true).isFinishedMovie)
precondition(!progressAt(5519, episode: true, finalEpisode: true).hideFromContinue)
precondition(!progressAt(5999, episode: true).canResume && !progressAt(5999, episode: true).hideFromContinue)
precondition(!progressAt(0).canResume && !progressAt(0).hideFromContinue)
let episode5 = Episode(id: "5", seasonId: "1", title: "5")
let episode6 = Episode(id: "6", seasonId: "1", title: "6")
let newSeason = Episode(id: "1", seasonId: "2", title: "1")
let episodesForMenu = [episode5, episode6]
let beforeCredits = progressAt(5519, episode: true).episodeForMenu(in: episodesForMenu)
precondition(beforeCredits?.episode == episode5 && beforeCredits?.entry?.position == 5519)
let onCredits = progressAt(5520, episode: true).episodeForMenu(in: episodesForMenu)
precondition(onCredits?.episode == episode6 && onCredits?.entry == nil)
let lastProgress = progressAt(5700.25, episode: true)
precondition(lastProgress.episodeForMenu(in: [episode5, newSeason])?.episode == newSeason)
precondition(lastProgress.episodeForMenu(in: [episode5])?.entry == nil)
precondition(lastProgress.episodeForMenu(in: []) == nil)
var scrubbedBack = lastProgress
scrubbedBack.position = 5200
precondition(scrubbedBack.episodeForMenu(in: episodesForMenu)?.episode == episode5)
print("92% cutoff on exit, rewind, next episode, season boundary and final episode OK")

var rates = StreamRates()
func measuredRates() -> PlaybackRates {
    rates.display(video: -1, audio: -1, indicated: 0, observed: -1, bytes: -1, mediaDuration: 0)
}
precondition(measuredRates() == PlaybackRates())
rates.record(bytes: 4_000_000, duration: 4, milliseconds: nil)
rates.record(bytes: -1, duration: 4, milliseconds: 200)
precondition(measuredRates() == PlaybackRates())
rates.record(bytes: 4_000_000, duration: 4, milliseconds: 200)
precondition(measuredRates() == PlaybackRates(stream: "8", download: "160"))
for _ in 1...3 { rates.record(bytes: 2_000_000, duration: 4, milliseconds: 400) }
precondition(measuredRates() == PlaybackRates(stream: "4", download: "40"))
let mp4Rates = StreamRates().display(video: 7_800_000, audio: 200_000, indicated: 0,
                                      observed: 40_000_000, bytes: 0, mediaDuration: 0)
precondition(mp4Rates == PlaybackRates(stream: "8", download: "40"))
precondition(PlaybackInfo.line(season: nil, episode: nil, seconds: 60, rates: mp4Rates) ==
             "Буфер 60 с · Поток 8 Мбит/с · Загрузка 40 Мбит/с")
precondition(PlaybackInfo.line(season: nil, episode: nil, seconds: nil, rates: mp4Rates) == nil)
print("HLS rates, cache exclusion, rolling window, AVPlayer fallback and labels OK")

var episodePlayback = EpisodePlayback()
precondition(episodePlayback.endAction(hasNext: true) == .advance)
precondition(episodePlayback.endAction(hasNext: false) == .returnToPage)
episodePlayback.autoplayNext = false
precondition(episodePlayback.endAction(hasNext: true) == .returnToPage)
precondition(episodePlayback.endAction(hasNext: false) == .returnToPage)
precondition(EpisodePlayback().autoplayNext)
episodePlayback.autoplayNext = true
precondition(episodePlayback.endAction(hasNext: true) == .advance)
print("Per-episode autoplay, return to source page and default reset OK")

MainActor.assumeIsolated {
    let suite = "PlayerProgressTests." + UUID().uuidString
    let prefs = UserDefaults(suiteName: suite)!
    defer { prefs.removePersistentDomain(forName: suite) }
    let store = WatchProgressStore(defaults: prefs)
    store.saveCheckpoint(progressAt(5200, episode: true))
    _ = store.finishPlayback()
    store.saveCheckpoint(progressAt(5700.25, episode: true))
    store.persist()
    precondition(store.last(postId: "42")?.position == 5200)
    precondition(WatchProgressStore(defaults: prefs).last(postId: "42")?.position == 5700.25)
    store.saveCheckpoint(progressAt(5100, episode: true))
    precondition(store.finishPlayback()?.canResume == true)
    precondition(store.last(postId: "42")?.episodeForMenu(in: episodesForMenu)?.episode == episode5)
    store.saveCheckpoint(progressAt(5520, episode: true))
    precondition(store.last(postId: "42")?.episodeForMenu(in: episodesForMenu)?.episode == episode5)
    _ = store.finishPlayback()
    precondition(store.last(postId: "42")?.episodeForMenu(in: episodesForMenu)?.episode == episode6)
    precondition(store.finishPlayback() == nil)
    store.remove(postId: "42")
    store.saveCheckpoint(progressAt(1200))
    _ = store.finishPlayback()
    store.saveCheckpoint(progressAt(1800))
    precondition(store.last(postId: "42")?.position == 1200)
    precondition(store.resumePosition(postId: "42", seasonId: nil, episodeId: nil) == 1797)
    precondition(store.resumePosition(postId: "42", seasonId: nil, episodeId: nil, fromStart: true) == 0)
    precondition(store.resumePosition(postId: "43", seasonId: nil, episodeId: nil) == nil)
    precondition(store.resumePosition(postId: "42", seasonId: "1", episodeId: "5") == nil)
    for value in [0, 1.5, 6, 15] {
        precondition(!store.saveCheckpoint(progressAt(value)))
        _ = store.finishPlayback()
        store.persist()
        precondition(WatchProgressStore(defaults: prefs).last(postId: "42")?.position == 1800)
    }
    precondition(store.saveCheckpoint(progressAt(5), allowRestart: true))
    precondition(store.resumePosition(postId: "42", seasonId: nil, episodeId: nil) == nil)
    store.saveCheckpoint(progressAt(5520, episode: true))
    precondition(!store.saveCheckpoint(progressAt(1, episode: true)))
    precondition(store.finishPlayback()?.episodeForMenu(in: episodesForMenu)?.episode == episode6)
    store.remove(postId: "42")
    precondition(store.last(postId: "42") == nil && store.finishPlayback() == nil)
    print("Resume, short opens, explicit restart, title and episode isolation OK")

    let first = UUID(), second = UUID()
    store.beginPlayback(first)
    precondition(store.saveCheckpoint(progressAt(1800), session: first))
    // "Watch" is still drawn while AVKit finishes dismissing. At tap time we
    // must resolve the live checkpoint even with no published entry.
    precondition(store.entry(postId: "42", seasonId: nil, episodeId: nil) == nil)
    precondition(store.resumePosition(postId: "42", seasonId: nil, episodeId: nil) == 1797)
    precondition(store.resumePosition(postId: "42", seasonId: nil, episodeId: nil, fromStart: true) == 0)
    store.beginPlayback(second)
    precondition(store.entry(postId: "42", seasonId: nil, episodeId: nil)?.position == 1800)
    precondition(!store.saveCheckpoint(progressAt(1), session: second))
    precondition(store.saveCheckpoint(progressAt(3550), session: second))
    precondition(!store.saveCheckpoint(progressAt(200), session: first))
    precondition(store.finishPlayback(session: first) == nil)
    precondition(store.resumePosition(postId: "42", seasonId: nil, episodeId: nil) == 3547)
    precondition(store.finishPlayback(session: second)?.position == 3550)
    precondition(store.finishPlayback(session: second) == nil)
    let reopened = WatchProgressStore(defaults: prefs)
    precondition(reopened.resumePosition(postId: "42", seasonId: nil, episodeId: nil) == 3547)
    precondition(store.saveCheckpoint(progressAt(5520), session: second))
    precondition(store.finishPlayback(session: second)?.hideFromContinue == true)
    precondition(store.shouldHideFromContinue(postId: "42"))
    precondition(store.resumePosition(postId: "42", seasonId: nil, episodeId: nil) == nil)
    store.remove(postId: "42")

    // Finished series hides on its final episode, backfills legacy entries, and reappears when a new episode drops.
    precondition(store.saveCheckpoint(progressAt(5600, episode: true), session: second))
    _ = store.finishPlayback(session: second)
    precondition(!store.shouldHideFromContinue(postId: "42"))
    precondition(store.needsSeriesCompletionCheck(postId: "42") != nil)
    precondition(store.reconcileSeriesCompletion(postId: "42", episodes: [episode5]))
    precondition(store.shouldHideFromContinue(postId: "42"))
    precondition(!store.reconcileSeriesCompletion(postId: "42", episodes: [episode5]))
    precondition(store.needsSeriesCompletionCheck(postId: "42") != nil)
    precondition(store.reconcileSeriesCompletion(postId: "42", episodes: [episode5, episode6]))
    precondition(!store.shouldHideFromContinue(postId: "42"))
    precondition(store.needsSeriesCompletionCheck(postId: "42") == nil)
    // A new season also resurfaces a finished series.
    precondition(store.reconcileSeriesCompletion(postId: "42", episodes: [episode5]))
    precondition(store.shouldHideFromContinue(postId: "42"))
    precondition(store.reconcileSeriesCompletion(postId: "42", episodes: [episode5, newSeason]))
    precondition(!store.shouldHideFromContinue(postId: "42"))

    let sched = [
        ScheduleEpisode(id: "e1", label: "1 серия", seasonNumber: "1", episodeNumber: "1", title: "A", originalTitle: nil, date: "", isReleased: true, isWatched: true),
        ScheduleEpisode(id: "e2", label: "2 серия", seasonNumber: "1", episodeNumber: "2", title: "B", originalTitle: nil, date: "", isReleased: true, isWatched: false),
        ScheduleEpisode(id: "e3", label: "3 серия", seasonNumber: "1", episodeNumber: "3", title: "C", originalTitle: nil, date: "", isReleased: false, isWatched: false),
    ]
    precondition(SeasonWatchedMarks.targets(in: sched, watchedIds: ["e1"], markWatched: true, onlyReleased: true).map(\.id) == ["e2"])
    precondition(SeasonWatchedMarks.targets(in: sched, watchedIds: ["e1"], markWatched: true, onlyReleased: false).map(\.id) == ["e2", "e3"])
    precondition(SeasonWatchedMarks.targets(in: sched, watchedIds: ["e1", "e2"], markWatched: false, onlyReleased: true).map(\.id) == ["e1", "e2"])

    // Site-watched series auto-hide even when local playback on the last episode is unfinished or absent.
    let ep1 = Episode(id: "1", seasonId: "1", title: "Серия 1")
    let ep2 = Episode(id: "2", seasonId: "1", title: "Серия 2")
    let ep3 = Episode(id: "3", seasonId: "1", title: "Серия 3")
    let seriesSchedule = [ScheduleSeason(title: "1 сезон", episodes: sched)]
    let watchedSession = UUID()
    store.beginPlayback(watchedSession)
    precondition(store.saveCheckpoint(.init(postId: "88460", translatorId: "238", seasonId: "1", episodeId: "1",
                                            position: 3579.4, duration: 3689.5, updatedAt: Date(), isFinalEpisode: nil), session: watchedSession))
    _ = store.finishPlayback(session: watchedSession)
    precondition(store.saveCheckpoint(.init(postId: "88460", translatorId: "238", seasonId: "1", episodeId: "2",
                                            position: 222.1, duration: 3765.2, updatedAt: Date().addingTimeInterval(60), isFinalEpisode: true), session: watchedSession))
    _ = store.finishPlayback(session: watchedSession)
    precondition(!store.shouldHideFromContinue(postId: "88460"))
    precondition(store.reconcileSeriesCompletion(postId: "88460", episodes: [ep1, ep2], schedule: seriesSchedule, watchedIds: ["e1", "e2"], translatorId: "238"))
    precondition(store.shouldHideFromContinue(postId: "88460"))
    precondition(store.isSeriesHidden(postId: "88460"))
    precondition(WatchProgressStore(defaults: prefs).shouldHideFromContinue(postId: "88460"))
    // Rewatching an episode mid-way unhides without being re-hidden by passive background checks.
    precondition(store.saveCheckpoint(.init(postId: "88460", translatorId: "238", seasonId: "1", episodeId: "1",
                                            position: 1500, duration: 3689.5, updatedAt: Date().addingTimeInterval(120), isFinalEpisode: false), session: watchedSession))
    _ = store.finishPlayback(session: watchedSession)
    precondition(!store.shouldHideFromContinue(postId: "88460"))
    precondition(store.isPausedForRewatch(postId: "88460"))
    precondition(!store.reconcileSeriesCompletion(postId: "88460", episodes: [ep1, ep2], schedule: seriesSchedule, watchedIds: ["e1", "e2"], translatorId: "238", userAction: false))
    precondition(!store.shouldHideFromContinue(postId: "88460"))
    precondition(store.reconcileSeriesCompletion(postId: "88460", episodes: [ep1, ep2], schedule: seriesSchedule, watchedIds: ["e1", "e2"], translatorId: "238", userAction: true))
    precondition(store.shouldHideFromContinue(postId: "88460"))
    // New episode 3 drops -> automatically resurfaces.
    precondition(store.reconcileSeriesCompletion(postId: "88460", episodes: [ep1, ep2, ep3], schedule: seriesSchedule, watchedIds: ["e1", "e2"], translatorId: "238"))
    precondition(!store.shouldHideFromContinue(postId: "88460"))
    // Series never played locally, all episodes marked watched on site -> hides and unmarks cleanly.
    precondition(!store.shouldHideFromContinue(postId: "99001"))
    precondition(store.reconcileSeriesCompletion(postId: "99001", episodes: [ep1, ep2], schedule: seriesSchedule, watchedIds: ["e1", "e2"], translatorId: "110"))
    precondition(store.shouldHideFromContinue(postId: "99001"))
    precondition(store.preferredTranslatorId(postId: "99001") == "110")
    precondition(store.reconcileSeriesCompletion(postId: "99001", episodes: [ep1, ep2], schedule: seriesSchedule, watchedIds: ["e1"], translatorId: "110", userAction: true))
    precondition(!store.shouldHideFromContinue(postId: "99001"))
    // Mixed local finished + site watched -> hides; explicit unmark clears local finished too.
    precondition(store.saveCheckpoint(.init(postId: "99002", translatorId: "110", seasonId: "1", episodeId: "1",
                                            position: 3500, duration: 3600, updatedAt: Date(), isFinalEpisode: false), session: watchedSession))
    _ = store.finishPlayback(session: watchedSession)
    precondition(store.reconcileSeriesCompletion(postId: "99002", episodes: [ep1, ep2], schedule: seriesSchedule, watchedIds: ["e2"], translatorId: "110"))
    precondition(store.shouldHideFromContinue(postId: "99002"))
    store.clearFinished(postId: "99002", episodes: [sched[0]])
    precondition(store.entry(postId: "99002", seasonId: "1", episodeId: "1") == nil)
    precondition(store.reconcileSeriesCompletion(postId: "99002", episodes: [ep1, ep2], schedule: seriesSchedule, watchedIds: ["e2"], translatorId: "110", userAction: true))
    precondition(!store.shouldHideFromContinue(postId: "99002"))
    // Background candidate selection: skips films, prioritizes hidden series, includes visible series, respects cooldown.
    precondition(store.reconcileSeriesCompletion(postId: "99001", episodes: [ep1, ep2], schedule: seriesSchedule, watchedIds: ["e1", "e2"], translatorId: "110"))
    let filmItem = MediaItem(path: "/films/drama/981-example-film.html", title: "Film", subtitle: "", posterURL: nil, kind: .unknown, badge: nil)
    let visibleSeries = MediaItem(path: "/series/drama/88460-example-series.html", title: "Series", subtitle: "", posterURL: nil, kind: .unknown, badge: nil)
    let hiddenSeries = MediaItem(path: "/series/drama/99001-hidden-series.html", title: "Hidden", subtitle: "", posterURL: nil, kind: .unknown, badge: nil)
    let now = Date()
    let cands = store.seriesCompletionCheckCandidates(
        from: [filmItem, visibleSeries, hiddenSeries],
        checkedAt: [:],
        now: now,
        idFromPath: TopShelfBridge.idFromPath
    )
    precondition(cands.map(\.postId) == ["99001", "88460"])
    let cooled = store.seriesCompletionCheckCandidates(
        from: [filmItem, visibleSeries, hiddenSeries],
        checkedAt: ["99001": now.addingTimeInterval(-60), "88460": now.addingTimeInterval(-20 * 60)],
        now: now,
        idFromPath: TopShelfBridge.idFromPath
    )
    precondition(cooled.map(\.postId) == ["88460"])
    store.remove(postId: "99001")
    precondition(!store.shouldHideFromContinue(postId: "99001"))

    print("Back, stale Watch button, late dismissal, explicit restart and 92% OK")
    print("Menu progress published on exit only, persistent recovery and replay OK")
}

// Cold starts. Only one background player and no duplicate opens on the fast path.
var fastStart = StartupRace(order: [0, 1, 2, 3], now: 10)
precondition(fastStart.advance(at: 11, main: .ready, other: nil, canRace: true) == .accept)
precondition(fastStart.alternate == nil)
var slow = StartupRace(order: [0, 1, 2, 3], now: 0)
precondition(slow.advance(at: 3.999, main: .pending, other: nil, canRace: true) == .wait)
precondition(slow.advance(at: 4, main: .pending, other: nil, canRace: true) == .parallel(1))
precondition(slow.advance(at: 4.001, main: .pending, other: .pending, canRace: true) == .wait)
var primaryWins = slow
var secondWins = slow
precondition(primaryWins.advance(at: 5, main: .ready, other: .pending, canRace: true) == .accept)
precondition(secondWins.advance(at: 5, main: .pending, other: .ready, canRace: true) == .promote)
precondition(slow.advance(at: 7.999, main: .pending, other: .pending, canRace: true) == .wait)
precondition(slow.advance(at: 8, main: .pending, other: .pending, canRace: true) == .replace(2))
precondition(slow.primary == 2 && slow.alternate == 1)
var mp4Wins = slow
precondition(mp4Wins.advance(at: 9, main: .ready, other: .pending, canRace: true) == .accept)
precondition(slow.advance(at: 16, main: .pending, other: .pending, canRace: true) == .replace(3))
// The second HLS can still win after both direct file attempts.
precondition(slow.primary == 3 && slow.alternate == 1)
precondition(slow.advance(at: 24.16, main: .failed, other: .ready, canRace: true) == .promote)
precondition(slow.advance(at: 32, main: .pending, other: .pending, canRace: true) == .exhausted)
var hardFailure = StartupRace(order: [0,1], now: 0)
precondition(hardFailure.advance(at: 0.1, main: .failed, other: nil, canRace: true) == .replace(1))
precondition(hardFailure.advance(at: 0.2, main: .failed, other: nil, canRace: true) == .exhausted)
var backupFailure = StartupRace(order: [0,1,2], now: 0)
precondition(backupFailure.advance(at: 4, main: .pending, other: nil, canRace: false) == .wait)
precondition(backupFailure.advance(at: 4, main: .pending, other: nil, canRace: true) == .parallel(1))
precondition(backupFailure.advance(at: 5, main: .pending, other: .failed, canRace: true) == .discardAlternate)
precondition(backupFailure.advance(at: 5, main: .pending, other: nil, canRace: true) == .parallel(2))
precondition(backupFailure.advance(at: 6, main: .failed, other: .pending, canRace: true) == .wait)
precondition(backupFailure.advance(at: 7, main: .failed, other: .ready, canRace: true) == .promote)
var singleSource = StartupRace(order: [0], now: 0)
precondition(singleSource.advance(at: 4, main: .pending, other: nil, canRace: true) == .wait)
precondition(singleSource.advance(at: 32, main: .pending, other: nil, canRace: true) == .exhausted)
let sourceList = "[1080p]https://a.example/clip.mp4 or https://b.example/clip.mp4"
let hls = StreamDecoder.qualities(from: sourceList, format: .hls)[0]
let mp4 = StreamDecoder.qualities(from: sourceList, format: .mp4)[0]
var hosts = StartupHosts()
precondition(hosts.order(hls.sources, at: 0) == [0,1,2,3])
hosts.note(hls.sources[0], slow: true, at: 10)
precondition(hosts.order(hls.sources, at: 11) == [1,0,3,2])
precondition(hosts.order(mp4.sources, at: 609) == [1,0])
precondition(hosts.order(hls.sources, at: 610) == [0,1,2,3])
hosts.note(hls.sources[0], slow: true, at: 611)
hosts.note(hls.sources[0], slow: false, at: 612)
precondition(hosts.order(hls.sources, at: 613) == [0,1,2,3])
print("Slow start trace, MP4 fallback, hard failure, timeout and host priority OK")

// Growth alone must never suppress an in-place resume.
func checkUnderrunTrace(_ samples: [(Double, Double)], thresholdTime: Double, at position: Double) {
    var policy = UnderrunRecovery()
    policy.stalled(now: 0, position: position, ahead: 0.09)
    for (time, ahead) in samples {
        let action = policy.tick(now: time, position: position, ahead: ahead, rate: 1,
                                 remaining: 300, waiting: true, intended: true)
        precondition(action == (time == thresholdTime ? .resume : .none))
    }
    precondition(policy.tick(now: thresholdTime + 1, position: position + 0.8, ahead: 6,
                             rate: 1, remaining: 300, waiting: false, intended: true) == .advanced)
    precondition(!policy.pending)
}
checkUnderrunTrace([(0.43,0.58),(2.55,3.03),(4.55,5.1),(7.55,7.55)], thresholdTime: 7.55, at: 400)
checkUnderrunTrace([(0.33,0.58),(2.44,2.05),(5.43,4.01),(7.43,5.49),(7.92,6.08)], thresholdTime: 7.92, at: 500)
for rate in [0.5, 1.0, 1.5, 2.0] {
    var policy = UnderrunRecovery()
    policy.stalled(now: 0, position: 400, ahead: 0.1)
    func testTick(_ time: Double, _ buffer: Double, intended: Bool = true, end: Double = 500) -> UnderrunRecovery.Action {
        policy.tick(now: time, position: 400, ahead: buffer, rate: rate,
                    remaining: end, waiting: true, intended: intended)
    }
    precondition(testTick(1, 20) == .none)
    precondition(testTick(3, 5 * rate) == .none)
    precondition(testTick(4, 6 * rate) == .resume)
    precondition(testTick(5, 8 * rate) == .none)
    precondition(testTick(6, 10 * rate) == .reload)
    precondition(testTick(7, 12 * rate) == .none)
    policy.stalled(now: 80, position: 400, ahead: 0)
    precondition(testTick(90, 8 * rate) == .none && testTick(95, 12 * rate) == .resume)
    precondition(testTick(96, 16, intended: false) == .none && testTick(99, 20) == .none)
    policy.stalled(now: 140, position: 400, ahead: 0)
    policy.cancel()
    precondition(testTick(150, 30) == .none)
    policy.stalled(now: 300, position: 400, ahead: 0)
    precondition(testTick(303, 1.8, end: 1.8) == .resume)
    var paused = UnderrunRecovery()
    paused.stalled(now: 0, position: 100, ahead: 0.09)
    precondition(paused.tick(now: 9, position: 100, ahead: 20, rate: rate,
                             remaining: 200, waiting: false, intended: false) == .none)
    precondition(!paused.pending)
}
print("30s/40s buffering, pause, seek, repeat underrun, speed and end OK")

for (first, second, initial) in [(7.891,7.674,39.9), (8.280,8.450,22.1)] {
    var trend = DeliveryTrend()
    func measure(_ t: Double, _ ahead: Double) {
        trend.update(now: t, position: 500 + t, ahead: ahead, rate: 1, duration: 3600, capacity: 75)
    }
    measure(0, initial)
    trend.transfer(seconds: 6, elapsed: first, rate: 1, end: first)
    measure(first, initial + 6 - first)
    precondition(!trend.atRisk)
    trend.transfer(seconds: 6, elapsed: second, rate: 1, end: first + second)
    measure(first + second, initial + 12 - first - second)
    precondition(trend.atRisk)
    measure(first + second + 1, initial + 12.5 - first - second)
    precondition(trend.atRisk)
    measure(first + second + 5, 72)
    precondition(!trend.atRisk)
}
var drift = DeliveryTrend()
for second in 0...14 {
    let t = Double(second)
    drift.update(now: t, position: 100 + t, ahead: 36 - t / 4, rate: 1, duration: 900, capacity: 75)
}
precondition(drift.atRisk)
var driftingForecast = BufferForecast()
let movingPlan = driftingForecast.drainingPlan(now: 100, position: 100, ahead: 30, speed: 1, duration: 900)!
precondition(movingPlan.target == 110)
precondition(driftingForecast.drainingPlan(now: 101, position: 101, ahead: 28, speed: 1, duration: 900) == nil)
print("Declining buffer with HTTP 200, overlapping transfers and direct path OK")

// Exercise two interruptions on a single item, including a second stall within 120 s.
var sequence = UnderrunRecovery()
func replay(_ t: Double, at p: Double, with ahead: Double, playing: Bool = false) -> UnderrunRecovery.Action {
    sequence.tick(now: t, position: p, ahead: ahead, rate: 1, remaining: 900,
                  waiting: !playing, intended: true)
}
sequence.stalled(now: 0, position: 400, ahead: 0.09)
precondition(replay(7.55, at: 400, with: 7.55) == .resume)
precondition(replay(8.55, at: 401, with: 7, playing: true) == .advanced)
sequence.stalled(now: 106.11, position: 500, ahead: 0.09)
precondition(replay(114.03, at: 500, with: 6.08) == .none)
precondition(replay(122.98, at: 500, with: 12.08) == .resume)
precondition(replay(123.98, at: 501, with: 12.3, playing: true) == .advanced)
precondition(plan.stillNeeded(position: 733, ahead: 17.49, speed: 1))
var healthy = DeliveryTrend()
for t in 0...60 {
    let elapsed = Double(t)
    if t % 6 == 0 { healthy.transfer(seconds: 6, elapsed: 0.4, rate: 1, end: elapsed) }
    healthy.update(now: elapsed, position: 50 + elapsed, ahead: 42 - Double(t % 6),
                   rate: 1, duration: 2000, capacity: 75)
    precondition(!healthy.atRisk)
}
print("Same-item 6/12s recovery, partial refill and healthy buffer OK")

do {
    var repair = BufferedSeekRecovery()
    func step(_ now: Double, _ position: Double = 300.5, ahead: Double = 80,
              intended: Bool = true, waiting: Bool = true) -> BufferedSeekRecovery.Action {
        repair.tick(now: now, position: position, ahead: ahead, rate: 1, intended: intended, waiting: waiting)
    }
    repair.jump(now: 0, position: 300.5)
    precondition(step(0.2) == .wait)
    precondition(step(2.27) == .resume)
    precondition(step(3.3) == .wait)
    precondition(step(4.28) == .realign)
    repair.jump(now: 4.29, position: 300.5)
    precondition(step(5.3) == .wait)
    precondition(step(7.4) == .reload)
    precondition(step(9) == .none)
    repair.jump(now: 10, position: 300.5)
    precondition(step(12) == .resume)
    precondition(step(13, 301.3, waiting: false) == .advanced)
    precondition(step(20) == .none)
    repair.jump(now: 21, position: 310.5)
    repair.jump(now: 22, position: 300.5)
    precondition(step(23) == .wait)
    precondition(step(24) == .resume)
    precondition(step(25, intended: false) == .none)
    precondition(step(28) == .none)
    repair.jump(now: 30, position: 300.5)
    precondition(step(32, ahead: 0.1) == .none)
    repair.jump(now: 33, position: 300.5)
    precondition(step(35, 301.5, waiting: false) == .none)
    print("Buffered seek recovery, rapid navigation, manual pause and bounded fallback OK")
}

do {
    var policy = FallbackRecovery()
    func tick(_ t: Double, _ ahead: Double, at position: Double = 300.5,
              playing: Bool = false, pause: Bool = false, hasHLS: Bool = true) -> Bool {
        policy.shouldReturn(now: t, position: position, ahead: ahead, rate: 1,
                            waiting: !playing, intended: !pause, hasHLS: hasHLS)
    }
    // On a slow fallback transfer, AVPlayer's average rate can still look healthy.
    policy.stalled(now: 0, position: 300.5)
    precondition(!tick(0.1, 0.16, playing: true))
    precondition(!tick(1, 0.3))
    policy.stalled(now: 1.1, position: 300.5)
    precondition(tick(2, 0.45))
    precondition(!tick(3, 0.6))
    policy.stalled(now: 10, position: 300.5)
    precondition(!tick(12, 0.1))
    policy.stalled(now: 61, position: 300.5)
    precondition(!tick(63, 0.2, pause: true) && !tick(64, 0.2))
    policy.stalled(now: 65, position: 300.5)
    precondition(!tick(67, 0.2, hasHLS: false))
    policy.stalled(now: 68, position: 300.5)
    precondition(!tick(70, 0.2, at: 290.5))
    policy.stalled(now: 71, position: 300.5)
    precondition(!tick(73, 4.2))
    policy.stalled(now: 75, position: 300.5)
    policy.cancel()
    precondition(!tick(77, 0.1))
    policy.stalled(now: 80, position: 300.5)
    precondition(!tick(95, 0.1))
    policy.stalled(now: 96, position: 300.5)
    precondition(tick(98, 1.2))
    print("MP4 fallback stall, HLS return, refill, pause, manual seek and cooldown OK")
}

MainActor.assumeIsolated {
    let suite = UserDefaults(suiteName: "subtitle-look-tests-\(UUID().uuidString)")!
    let look = SubtitleLook(defaults: suite)
    precondition(look.size == .normal && look.backdrop == .shadow)
    look.size = .large
    look.backdrop = .translucent
    look.setShift(0.75, for: "42|56")
    look.setShift(-500, for: "42|99")
    precondition(look.shift(for: "42|56") == 0.75)
    precondition(look.shift(for: "42|99") == -300)
    precondition(SubtitleLook.shiftText(0) == nil)
    precondition(SubtitleLook.shiftText(0.5) != nil)
    look.setShift(0, for: "42|56")
    precondition(look.shift(for: "42|56") == 0)

    let orig = Translator(id: "238", name: "Оригинал (+субтитры)")
    let dub = Translator(id: "56", name: "Дубляж")
    precondition(orig.hasSubtitles && !dub.hasSubtitles)
    let ruFull = SubtitleTrack(label: "Русский", url: URL(string: "https://cdn.test/ru-full.vtt")!, language: "ru")
    let enFull = SubtitleTrack(label: "English", url: URL(string: "https://cdn.test/en-full.vtt")!, language: "en")
    let ruForced = SubtitleTrack(label: "Русский", url: URL(string: "https://cdn.test/ru-forced.vtt")!, language: "ru")

    let merged = SubtitleCatalog.mergedTracks(
        current: dub,
        original: orig,
        translators: [dub, orig],
        otherSources: [orig],
        subtitlesByDub: [dub: [ruForced], orig: [ruFull, enFull]],
        linesByFile: [ruFull.url: 800, enFull.url: 820, ruForced.url: 24],
        unreadFiles: [],
        duration: 3600
    )
    precondition(merged.count == 3)
    precondition(merged.contains(where: { $0.label == "Русский" && !$0.isForced && $0.url == ruFull.url }))
    precondition(merged.contains(where: { $0.label == "Русский" && $0.isForced && $0.url == ruForced.url }))
    let second = SubtitleCatalog.secondTracks(in: merged, primary: ruFull)
    precondition(second.map(\.label) == ["English"])
    precondition(SubtitleCatalog.clampedSeekTarget(4200, duration: 3600) == 3598)

    // Without Premium, saved Premium preference falls back to highest free quality.
    let q4k = StreamQuality(label: "4K", url: URL(string: "https://cdn.test/4k.m3u8")!, fallbackURL: nil, isPremium: true)
    let q1080 = StreamQuality(label: "1080p", url: URL(string: "https://cdn.test/1080.m3u8")!, fallbackURL: nil, isPremium: false)
    precondition(QualityPreference.pick(from: [q4k, q1080], allowPremium: false, preferred: "4K")?.label == "1080p")
    precondition(QualityPreference.pick(from: [q4k, q1080], allowPremium: true, preferred: "4K")?.label == "4K")

    let day = SeriesUpdateDay(dateLabel: "Сегодня, 24 декабря 2026", updates: [
        SeriesUpdate(item: MediaItem(path: "/series/12-show.html", title: "Show", subtitle: "", posterURL: nil, kind: .series, badge: nil),
                     season: "2", episode: "5", translation: "LostFilm"),
        SeriesUpdate(item: MediaItem(path: "/series/12-show.html", title: "Show", subtitle: "", posterURL: nil, kind: .series, badge: nil),
                     season: "2", episode: "5", translation: "HDrezka Studio"),
    ])
    precondition(day.isToday && Set(day.updates.map(\.id)).count == 2)

    precondition(TopShelfBridge.sanitizedAppGroup("$(TOPSHELF_APP_GROUP)") == nil)
    precondition(TopShelfBridge.sanitizedAppGroup("group.com.mrgsdev.hdrezkatv") == "group.com.mrgsdev.hdrezkatv")
    let sampleItems = (1...12).map { i in
        MediaItem(path: "/films/drama/\(1000 + i)-film-\(i).html", title: "Film \(i)", subtitle: "2026",
                  posterURL: URL(string: "https://static.hdrezka.ac/i/\(i).jpg"), kind: .film, badge: nil)
    }
    let snap = TopShelfBridge.makeSnapshot(items: sampleItems, sectionTitle: "Продолжить просмотр", progressForPath: { $0.contains("1001") ? 0.42 : 0 })
    precondition(snap.sectionTitle == "Продолжить просмотр")
    precondition(snap.items.count == TopShelfBridge.maxItems)
    let deepURL = TopShelfBridge.deepLinkURL(for: snap.items[0])!
    precondition(TopShelfBridge.mediaItem(from: deepURL)?.path == snap.items[0].path)
    precondition(TopShelfBridge.mediaItem(from: URL(string: "rezkatv://open?path=https://evil.example/x")!) == nil)
    print("Subtitles, Premium quality lock, SeriesUpdate and TopShelfBridge OK")
}
