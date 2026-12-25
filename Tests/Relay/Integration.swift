import AVFoundation
import Foundation

@main
struct RelayIntegration {
    @MainActor
    static func main() async throws {
        setbuf(stdout, nil)
        let base = "http://127.0.0.1:" + CommandLine.arguments[1]
        let testURL = URL(string: base + "/vod/index.m3u8")!
        let sample = "#EXTM3U\r\n#EXTINF:2,\r\ns0.ts?t=a%2Bb\r\n"
        let end = "#EXT-X-ENDLIST\r\n"
        precondition(RelayPlaylist(Data(sample.utf8), base: testURL) == nil)
        precondition(RelayPlaylist(Data((sample + end).utf8), base: testURL)?.resources.first?.query == "t=a%2Bb")
        precondition(RelayPlaylist(Data((sample + "#EXT-X-BYTERANGE:80@0\r\n" + end).utf8), base: testURL) == nil)
        precondition(HLSRelay.byteRange("bytes=-5", size: 8) == 3..<8)
        precondition(HLSRelay.byteRange("bytes=8-", size: 8) == nil)
        precondition(!RelayOrigin.validMedia(Data("Not media".utf8), fragmented: false))
        let idleTest = Task { @MainActor in
            let idleRelay = HLSRelay()
            idleRelay.start()
            defer { idleRelay.stop() }
            for _ in 0..<100 where idleRelay.port == nil { try await Task.sleep(for: .milliseconds(20)) }
            let root = idleRelay.register(source: URL(string: base + "/ts/pause/index.m3u8")!, mirror: nil) { _, _ in }!
            let item = AVPlayerItem(url: root)
            item.preferredForwardBufferDuration = 4
            let player = AVPlayer(playerItem: item)
            player.isMuted = true
            player.play()
            for _ in 0..<150 where player.currentTime().seconds < 1 { try await Task.sleep(for: .milliseconds(100)) }
            precondition(player.currentTime().seconds >= 1)
            player.pause()
            let at = player.currentTime().seconds
            let before = await idleRelay.restore(root)
            precondition(before == .healthy)
            idleRelay.simulateSleep()
            try await Task.sleep(for: .milliseconds(250))
            let after = await idleRelay.restore(root)
            precondition(after == .restored)
            let again = await idleRelay.restore(root)
            precondition(again == .healthy && idleRelay.port.map(Int.init) == root.port)
            let (_, response) = try await URLSession.shared.data(from: root)
            precondition((response as? HTTPURLResponse)?.statusCode == 200)
            print("Stale listener restored at original URL with paused AVPlayer OK")
            try await Task.sleep(for: .seconds(42))
            precondition(player.timeControlStatus == .paused && abs(player.currentTime().seconds - at) < 0.15)
            player.play()
            for _ in 0..<150 where player.currentTime().seconds < at + 3 { try await Task.sleep(for: .milliseconds(100)) }
            precondition(player.currentItem === item && player.currentTime().seconds > at + 2)
            player.pause()
            player.replaceCurrentItem(with: nil)
            idleRelay.stop()
            let closed = await idleRelay.restore(root)
            precondition(closed == .obsolete && idleRelay.port == nil)
            print("42s manual pause, explicit play and continuity OK")
        }
        let relay = HLSRelay()
        relay.start()
        defer { relay.stop() }
        for _ in 0..<100 where relay.port == nil { try await Task.sleep(for: .milliseconds(20)) }
        guard let port = relay.port else { throw URLError(.cannotConnectToHost) }
        print("Listener ready")
        var repairs = 0
        var incompatible = 0
        var probes = 0
        var bypasses = 0
        var sessionSegments = 0
        func register(_ path: String, _ backup: String?) -> URL {
            relay.register(source: URL(string: base + path)!, mirror: backup.map { URL(string: base + $0)! }) { [weak relay] local, event in
                switch event {
                case .loaded(_, _, let elapsed, let alternate, let recovered):
                    if path.contains("/session/") {
                        sessionSegments += 1
                        if sessionSegments == 5 { relay?.update(local, risk: true, low: false) }
                    }
                    if elapsed > 1 { print("Slow fetch", elapsed) }
                    if recovered { repairs += 1; print("Repaired, alternate =", alternate) }
                case .probe: probes += 1
                case .bypass: bypasses += 1
                case .incompatible: incompatible += 1
                default: print(event)
                }
            }!
        }
        @Sendable func request(_ url: URL, _ expected: Int = 200, range: String? = nil) async throws -> Data {
            var req = URLRequest(url: url)
            req.setValue(range, forHTTPHeaderField: "Range")
            let (data, response) = try await URLSession.shared.data(for: req)
            guard (response as? HTTPURLResponse)?.statusCode == expected else { throw URLError(.badServerResponse) }
            return data
        }
        _ = try await request(URL(string: "http://127.0.0.1:\(port)/invalid/index.m3u8")!, 404)
        // Another listener owns the old port. Its 204 response is not ours.
        let stale = HLSRelay()
        stale.start()
        for _ in 0..<100 where stale.port == nil { try await Task.sleep(for: .milliseconds(20)) }
        let oldPort = stale.port!
        let direct = URL(string: base + "/ts/rebind/index.m3u8")!
        let expired = stale.register(source: direct, mirror: nil) { _, _ in }!
        stale.simulateSleep()
        try await Task.sleep(for: .milliseconds(200))
        let occupant = HLSRelay()
        occupant.holdPortForTest(oldPort)
        for _ in 0..<100 where occupant.port == nil { try await Task.sleep(for: .milliseconds(20)) }
        precondition(occupant.port == oldPort)
        let result = await stale.restore(expired)
        precondition(result == .unavailable)
        _ = try await request(direct)
        for _ in 0..<100 where stale.port == nil { try await Task.sleep(for: .milliseconds(20)) }
        precondition(stale.port != nil && stale.port != oldPort)
        let fresh = stale.register(source: direct, mirror: nil) { _, _ in }!
        _ = try await request(fresh)
        stale.stop()
        occupant.stop()
        print("Occupied port detected, direct HLS and fresh relay available OK")
        let unsupported = register("/ts/a/protected.m3u8", nil)
        let original = try await request(unsupported)
        precondition(String(decoding: original, as: UTF8.self).contains("EXT-X-KEY"))
        precondition(bypasses == 1)
        relay.keep([])
        // Transient 503 on index.m3u8 recovers via fresh session or mirror without bypassing relay.
        let beforeBypass = bypasses
        let plRetry = register("/ts/plretry/index.m3u8", nil)
        let retriedBody = try await request(plRetry)
        precondition(String(decoding: retriedBody, as: UTF8.self).contains("s0.ts"))
        _ = try await request(URL(string: "s0.ts", relativeTo: plRetry)!)
        precondition(bypasses == beforeBypass)
        relay.keep([])
        let plFail = register("/ts/plfail/index.m3u8", "/ts/backup/index.m3u8")
        let mirrorBody = try await request(plFail)
        precondition(String(decoding: mirrorBody, as: UTF8.self).contains("s0.ts"))
        _ = try await request(URL(string: "s0.ts", relativeTo: plFail)!)
        precondition(bypasses == beforeBypass)
        relay.keep([])
        // After a failed segment, low-buffer requests race a fresh session at 0.15 s instead of 1.5 s.
        let lowProbe = register("/ts/lowprobe/index.m3u8", nil)
        _ = try await request(lowProbe)
        _ = try await request(URL(string: "s4.ts", relativeTo: lowProbe)!, 503)
        relay.update(lowProbe, risk: false, low: true)
        try await Task.sleep(for: .milliseconds(50))
        let probesBeforeLow = probes
        let lowStart = ProcessInfo.processInfo.systemUptime
        _ = try await request(URL(string: "s1.ts", relativeTo: lowProbe)!)
        let lowElapsed = ProcessInfo.processInfo.systemUptime - lowStart
        precondition(lowElapsed < 1.0 && probes - probesBeforeLow == 1)
        relay.keep([])
        print("Playlist retry, mirror playlist fallback and low-buffer fast probe OK")
        for host in ["wrong","shifted"] {
            let root = register("/ts/primary/index.m3u8", "/ts/\(host)/index.m3u8")
            _ = try await request(root)
            let first = try await request(URL(string: "s0.ts", relativeTo: root)!, 206, range: "bytes=0-15")
            precondition(first.count == 16)
            _ = try await request(URL(string: "s4.ts", relativeTo: root)!, 503)
            relay.keep([])
        }
        precondition(incompatible == 2)
        print("Mismatched media and timeline rejected")
        let duplicate = register("/ts/duplicate/index.m3u8", nil)
        _ = try await request(duplicate)
        let part = URL(string: "s0.ts", relativeTo: duplicate)!
        async let left = request(part)
        async let right = request(part)
        try await Task.sleep(for: .milliseconds(180))
        relay.update(duplicate, risk: false, low: false, reset: true)
        let pair = try await (left, right)
        precondition(pair.0 == pair.1)
        relay.keep([])
        let renewed = register("/ts/refreshed/index.m3u8", nil)
        _ = try await request(renewed)
        _ = try await request(URL(string: "s0.ts", relativeTo: renewed)!)
        _ = try await request(URL(string: "s3.ts", relativeTo: renewed)!)
        relay.keep([])
        let probesBeforeLimited = probes
        let limited = register("/ts/limited/index.m3u8", nil)
        _ = try await request(limited)
        relay.update(limited, risk: true, low: false)
        try await Task.sleep(for: .milliseconds(50))
        _ = try await request(URL(string: "s1.ts", relativeTo: limited)!)
        _ = try await request(URL(string: "s2.ts", relativeTo: limited)!)
        precondition(probes - probesBeforeLimited == 1)
        relay.keep([])
        for (fmt, host) in [("ts","session"), ("ts","primary"), ("fmp4","primary"), ("ts","during")] {
            let previousRepairs = repairs
            let mirror = host == "during" ? "rescue" : "backup"
            let url = register("/\(fmt)/\(host)/master.m3u8", "/\(fmt)/\(mirror)/master.m3u8")
            let item = AVPlayerItem(url: url)
            let output = AVPlayerItemVideoOutput(pixelBufferAttributes: nil)
            item.add(output)
            let player = AVPlayer(playerItem: item)
            player.isMuted = true
            item.preferredForwardBufferDuration = 75
            player.play()
            var last = 0.0, gap = 0.0, frames = 0
            let started = ProcessInfo.processInfo.systemUptime
            var previous = started
            while ProcessInfo.processInfo.systemUptime - started < 27 {
                try await Task.sleep(for: .milliseconds(20))
                if let error = item.error { print("AVPlayer error", error); throw error }
                let time = player.currentTime()
                guard time.seconds.isFinite, time.seconds > 0 else { continue }
                let now = ProcessInfo.processInfo.systemUptime
                if output.hasNewPixelBuffer(forItemTime: time),
                   output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: nil) != nil {
                    if frames > 0 { gap = max(gap, now - previous) }
                    previous = now
                    frames += 1
                }
                precondition(item === player.currentItem && time.seconds >= last - 0.04)
                last = time.seconds
                if last > 13 { break }
            }
            precondition(repairs - previousRepairs >= (host == "primary" ? 2 : 1))
            print(fmt, host, "position", last, "frames", frames, "max frame sample gap", gap)
            precondition(last > 13 && frames > 200 && gap < 0.35)
            player.pause()
            player.replaceCurrentItem(with: nil)
            relay.keep([])
        }
        precondition(repairs >= 4)
        let beforeTimeout = repairs
        let slow = register("/ts/slow/index.m3u8", "/ts/backup/index.m3u8")
        _ = try await request(slow)
        _ = try await request(URL(string: "s0.ts", relativeTo: slow)!)
        _ = try await request(URL(string: "s4.ts", relativeTo: slow)!)
        precondition(repairs > beforeTimeout)
        let interrupted = register("/ts/slow/index.m3u8", nil)
        _ = try await request(interrupted)
        let pending = Task { try await request(URL(string: "s4.ts", relativeTo: interrupted)!) }
        try await Task.sleep(for: .milliseconds(100))
        relay.keep([])
        if case .success = await pending.result { fatalError("Retired route survived") }
        _ = try await request(slow, 404)
        let client = RelayHTTP()
        let waitURL = URL(string: base + "/ts/slow/s4.ts")!
        let load = Task { try await client.get(waitURL) }
        try await Task.sleep(for: .milliseconds(80))
        client.stop()
        if case .success = await load.result { fatalError("Request survived stop()") }
        do {
            _ = try await client.get(waitURL)
            fatalError("Request after shutdown")
        } catch is CancellationError {}
        print("Cancellation and expired routes OK")
        try await idleTest.value
        let scrub = register("/ts/scrub/master.m3u8", nil)
        let item = AVPlayerItem(url: scrub)
        let player = AVPlayer(playerItem: item)
        player.isMuted = true
        player.play()
        for _ in 0..<100 {
            if item.status == .readyToPlay && player.currentTime().seconds > 0.1 { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        precondition(item.status == .readyToPlay)
        for target in [12, 2, 12, 2, 12, 2] {
            relay.update(scrub, risk: false, low: false, reset: true)
            player.seek(to: CMTime(seconds: Double(target), preferredTimescale: 600),
                        toleranceBefore: .zero, toleranceAfter: .zero) { _ in }
            try await Task.sleep(for: .milliseconds(100))
        }
        for _ in 0..<60 {
            let position = player.currentTime().seconds
            if position > 2.5 && position < 5 && player.timeControlStatus == .playing { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        precondition(item === player.currentItem && player.timeControlStatus == .playing)
        precondition((2.5..<5).contains(player.currentTime().seconds))
        player.pause()
        print("AVPlayer rapid +/-10s seeks on same item and active relay readers OK")
        print("Relay integration OK")
    }
}
