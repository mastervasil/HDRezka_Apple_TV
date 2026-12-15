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
