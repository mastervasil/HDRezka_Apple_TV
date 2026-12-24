import Foundation

// No unconstrained strings. Never persist URLs, media titles, account IDs, server
// responses, localized errors or AVPlayer's raw access/error logs.
struct SegmentTiming {
    enum Source: String, Encodable { case transaction, task, resource, cache, unavailable }
    let source: Source
    let milliseconds: Double?

    init(cached: Bool, start: Date?, end: Date?, task: TimeInterval?, resource: TimeInterval) {
        if cached {
            source = .cache
            milliseconds = nil
            return
        }
        // tvOS may provide identical start and end dates for the AVFoundation event.
        let transaction = start.flatMap { begin in end?.timeIntervalSince(begin) }
        let options: [(Source, TimeInterval?)] = [
            (.transaction, transaction), (.task, task), (.resource, resource)
        ]
        for (kind, interval) in options {
            guard let seconds = interval, seconds.isFinite, seconds > 0, seconds < 3600 else { continue }
            source = kind
            milliseconds = seconds * 1000
            return
        }
        source = .unavailable
        milliseconds = nil
    }
}

struct SegmentSample {
    let timing: SegmentTiming
    let status: Int?
    let code: Int?
    let completedAt: Double
}

struct PlaybackSample: Encodable {
    enum Event: String, Encodable {
        case relayWakeCheck, relayHealthy, relayRestored, relayUnavailable, directHLS, returnToHLS
        case relayActive, relayBypass, relayRetry, relayIncompatible, relayFailed, relayRepaired, relayAlternate
        case bufferDraining, bufferRecovered, resumeNudge, resumeAdvanced, resumeFailed
        case menuResume, menuRestart, menuNoPosition, progressPublished, progressProtected
        case startSeekRetry, startSeekFailed
        case seekResume, seekRealign, seekAdvanced, seekReload
        case relayProbe, relaySession, relayOversize
        case barShown, barHidden, recoveredFrame
        case reserveStart, reserveReady, reserveCancelled, handoff, handoffResult
        case segmentWarning, metricsEnded, rewindCorrection
        case pausePrepare, pausePrepared, pauseDeferred, pauseCancelled, pauseResume, pauseReload, pauseCorrection
        case startupParallel, startupAlternateReady, startupAlternateFailed, startupFallback, startupExhausted
        case open, ready, transport, seek, stalled, errorLog, failed, failedToEnd
        case heartbeat, frozen, blocked, retry, limit, end, close, streamError
    }
    enum Transport: String, Encodable { case playing, waiting, paused, unknown }
    enum Wait: String, Encodable { case buffering, evaluating, noItem, other }
    let event: Event
    var at = Date().timeIntervalSince1970
    var transport: Transport = .unknown
    var wait: Wait?
    var hls = false
    var source = 0
    var startupSeconds: Double?
    var alternateSource: Int?
    var qualityRank = 0
    var seconds = 0.0
    var ahead = 0.0
    var requestedBuffer = 0.0
    var rate = 0.0
    var empty = false
    var likelyToKeepUp = false
    var frameWaitMS: Int?
    var viaRelay: Bool?
    var networkGeneration: Int?
    var upstreamBytes: Int?
    var mediaMS: Int?
    var firstByteMS: Int?
    var upstreamMS: Int?
    var reusedConnection: Bool?
    var observedKbps: Int?
    var indicatedKbps: Int?
    var dropped: Int?
    var stalls: Int?
    var errorCode: Int?
    var attempt = 0
    var build: Int?
    var backupAhead: Double?
    var target: Double?
    var mediaDuration: Double?
    var segmentMS: Double?
    var segmentTiming: SegmentTiming.Source?
    var segmentStatus: Int?
    var segmentCode: Int?
    var segmentAge: Double?
    var successAge: Double?
    var timeoutAge: Double?
    var reserveReason: ReserveReason?
    var full: Bool?
    var backupPosition: Double?

    // Count only the loaded interval that actually contains the playhead.
    static func bufferAhead(_ position: Double, ranges: [(Double, Double)]) -> Double {
        guard position.isFinite else { return 0 }
        var edge = position
        for (start, end) in ranges.sorted(by: { $0.0 < $1.0 }) {
            guard start.isFinite, end.isFinite, start <= edge + 0.005 else { continue }
            edge = max(edge, end)
        }
        return edge - position
    }
}

// Called on a serial utility queue. At most two files, including during rotation.
struct PlaybackFiles {
    let directory: URL
    var capacity = 256 * 1024
    private var current: URL { directory.appendingPathComponent("current.jsonl") }
    private var previous: URL { directory.appendingPathComponent("previous.jsonl") }

    func append(_ sample: PlaybackSample) throws {
        var bytes = try JSONEncoder().encode(sample)
        bytes.append(10)
        guard bytes.count <= capacity else { return }
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        if fm.fileExists(atPath: current.path) {
            let size = try fm.attributesOfItem(atPath: current.path)[.size] as? NSNumber
            if (size?.intValue ?? capacity) > capacity - bytes.count {
                if fm.fileExists(atPath: previous.path) { try fm.removeItem(at: previous) }
                try fm.moveItem(at: current, to: previous)
            }
        }
        if !fm.fileExists(atPath: current.path) { try bytes.write(to: current); return }
        let file = try FileHandle(forWritingTo: current)
        defer { try? file.close() }
        try file.seekToEnd()
        try file.write(contentsOf: bytes)
    }

    func clear() throws {
        for file in [current, previous] where FileManager.default.fileExists(atPath: file.path) {
            try FileManager.default.removeItem(at: file)
        }
    }
}

final class PlaybackDiagnostics {
    static let key = "playbackDiagnostics"
    static let shared = PlaybackDiagnostics()
    private let queue = DispatchQueue(label: "player.diagnostics", qos: .utility)
    private let permits = DispatchSemaphore(value: 16)
    private let files = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first.map {
        PlaybackFiles(directory: $0.appendingPathComponent("PlayerDiagnostics", isDirectory: true))
    }

    static var enabled: Bool { UserDefaults.standard.bool(forKey: key) }

    func write(_ sample: PlaybackSample) {
        guard Self.enabled, permits.wait(timeout: .now()) == .success else { return }
        queue.async { [self] in
            defer { permits.signal() }
            guard Self.enabled else { return }
            try? files?.append(sample)
        }
    }

    func clear(completion: @escaping (Bool) -> Void) {
        queue.async { [self] in
            let success = (try? files?.clear()) != nil
            DispatchQueue.main.async { completion(success) }
        }
    }
}

// Use a wall clock independent of the media clock. Neither a paused player nor
// a growing buffer should cause a reload. Network waits use the shorter timeout.
struct PlaybackStall {
    private var previous: (position: Double, ahead: Double, state: PlaybackSample.Transport)?
    private var since: TimeInterval?
    mutating func reset() { self = Self() }

    mutating func blocked(at now: TimeInterval, position: Double, ahead: Double,
                          state: PlaybackSample.Transport) -> Bool {
        guard state == .playing || state == .waiting, position.isFinite, ahead.isFinite else {
            reset()
            return false
        }
        guard let last = previous, let start = since, last.state == state,
              abs(position - last.position) < 0.1, ahead < last.ahead + 0.25 else {
            previous = (position, ahead, state)
            since = now
            return false
        }
        guard now - start >= (state == .waiting ? 4 : 8) else { return false }
        reset()
        return true
    }
}
