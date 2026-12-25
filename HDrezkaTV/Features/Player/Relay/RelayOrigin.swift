import Foundation
import CryptoKit

/// No remote URLs or headers are included in player diagnostics.
enum RelayEvent: Sendable {
    case active, bypass, retry, incompatible, oversize, failed(Int), probe(Int), switched(Int)
    case timing(bytes: Int, duration: Double, firstByteMS: Int?, elapsed: Double, reused: Bool?, generation: Int)
    case loaded(bytes: Int, seconds: Double, elapsed: Double, alternate: Bool, repaired: Bool)
}

struct RelayReply {
    let mime: String
    let data: Data
    var redirect: URL?
    static func direct(_ url: URL) -> Self { .init(mime: "text/plain", data: Data(), redirect: url) }
}

/// One source and one optional mirror from the same stream quality. A failed
/// segment never causes an AVPlayer action here, only another HTTP request.
actor RelayOrigin {
    private let source: URL
    private let mirror: URL?
    private var client = RelayHTTP()
    private let emit: @Sendable (RelayEvent) -> Void
    private var lists: [Int: RelayPlaylist] = [:]
    private var verified: [Int: RelayPlaylist] = [:]
    private var rejected = Set<Int>()
    private var reference: [Int: (index: Int, digest: SHA256.Digest)] = [:]
    // AVFoundation can cancel a pending request before URLSession times out.
    // Keep a bounded record across readers so reopening the same segment does
    // not restart the entire retry budget. A seek to another index is unrelated.
    private var pending: [Int: (index: Int, start: Double)] = [:]
    private var stopped = false

    init(source: URL, mirror: URL?, emit: @escaping @Sendable (RelayEvent) -> Void) {
        self.source = source
        self.mirror = mirror
        self.emit = emit
    }

    func stop() {
        stopped = true
        update(risk: false, low: false, reset: true)
        client.stop()
    }

    private func check() throws {
        try Task.checkCancellation()
        if stopped { throw CancellationError() }
    }

    private func playlist(_ url: URL, network: RelayHTTP? = nil) async throws -> RelayPlaylist {
        try check()
        let response = try await (network ?? client).get(url, limit: 2 * 1024 * 1024)
        guard let list = RelayPlaylist(response.data, base: response.url) else { throw RelayHTTP.Failure.invalid }
        return list
    }

    private static func isTransientPlaylistError(_ error: Error) -> Bool {
        if error is CancellationError { return false }
        if case RelayHTTP.Failure.invalid = error { return false }
        if case RelayHTTP.Failure.tooLarge = error { return false }
        if case RelayHTTP.Failure.unavailable(let code) = error {
            return code >= 500 || code == 429 || code == 408
        }
        return true
    }

    private func loadPlaylist(_ url: URL, variant: Int) async throws -> (list: RelayPlaylist, fromMirror: Bool) {
        let start = now
        do {
            let list = try await playlist(url)
            guard variant == -1 || list.kind == .media else { throw RelayHTTP.Failure.invalid }
            return (list, variant >= 0 && mirrorRoot)
        } catch {
            try check()
            guard Self.isTransientPlaylistError(error) else { throw error }
            emit(.retry)
            var lastError: Error = error
            var candidates: [(url: URL, fromMirror: Bool)] = []
            if variant == -1, let mirror, mirror != url {
                candidates.append((mirror, true))
            }
            candidates.append((url, variant >= 0 && mirrorRoot))
            for candidate in candidates {
                try check()
                if now - start > 10 { break }
                let fresh = RelayHTTP()
                var adopted = false
                defer { if !adopted { fresh.stop() } }
                do {
                    let list = try await playlist(candidate.url, network: fresh)
                    guard variant == -1 || list.kind == .media else { throw RelayHTTP.Failure.invalid }
                    try check()
                    let old = client
                    client = fresh
                    generation += 1
                    old.retire()
                    adopted = true
                    emit(.switched(generation))
                    return (list, candidate.fromMirror)
                } catch {
                    try check()
                    lastError = error
                    if !Self.isTransientPlaylistError(error) && !candidate.fromMirror {
                        throw error
                    }
                }
            }
            throw lastError
        }
    }

    func reply(path: String) async throws -> RelayReply {
        try check()
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard let file = parts.last else { throw RelayHTTP.Failure.invalid }
        let variant: Int
        let url: URL
        if parts.count == 2, let master = lists[-1], master.kind == .master,
           let i = Int(parts[0].dropFirst()), parts[0] == "v\(i)", master.resources.indices.contains(i) {
            variant = i
            url = master.resources[i]
        } else if parts.count == 1 {
            variant = -1
            url = source
        } else { throw RelayHTTP.Failure.invalid }

        if file == "index.m3u8" {
            if lists[variant] == nil {
                do {
                    let loaded = try await loadPlaylist(url, variant: variant)
                    if lists[variant] == nil {
                        lists[variant] = loaded.list
                        if loaded.fromMirror {
                            if variant == -1 { mirrorRoot = true }
                            onMirror.insert(variant)
                        }
                        if loaded.list.kind == .media { emit(.active) }
                    }
                } catch {
                    try check()
                    emit(.bypass)
                    return .direct(url)
                }
            }
            guard let list = lists[variant] else { throw RelayHTTP.Failure.invalid }
            return RelayReply(mime: "application/vnd.apple.mpegurl", data: list.body)
        }
        guard let list = lists[variant], list.kind == .media else { throw RelayHTTP.Failure.invalid }
        if file == "init.mp4", let map = list.initialization {
            do { return RelayReply(mime: "video/mp4", data: try await client.get(map).data) }
            catch { try check(); return .direct(map) }
        }
        let ext = list.initialization == nil ? "ts" : "m4s"
        guard let i = Int(file.dropFirst().prefix(while: \.isNumber)), file == "s\(i).\(ext)",
              list.resources.indices.contains(i) else { throw RelayHTTP.Failure.invalid }
        return try await segment(list, variant: variant, index: i)
    }

    // Compare the full timeline and a byte-identical media segment before
    // allowing cross-host repair. Never splice by sequence number alone.
    private func compatible(_ list: RelayPlaylist, variant: Int, index: Int,
                            root: URL, network: RelayHTTP, isMirror: Bool) async throws -> RelayPlaylist? {
        if isMirror && rejected.contains(variant) { return nil }
        if isMirror, let known = verified[variant] { return known }
        var other = try await playlist(root, network: network)
        if variant >= 0 {
            guard other.kind == .master, lists[-1]?.body == other.body,
                  other.resources.indices.contains(variant) else { return reject(variant, mirror: isMirror) }
            other = try await playlist(other.resources[variant], network: network)
        }
        guard other.kind == .media, list.body == other.body, list.resources.count == other.resources.count,
              (!isMirror || list.resources[index] != other.resources[index]) else { return reject(variant, mirror: isMirror) }
        if !isMirror && other.resources == list.resources && other.initialization == list.initialization { return list }
        if let map = list.initialization, let otherMap = other.initialization, map != otherMap {
            try check()
            let first = try await network.get(map).data
            try check()
            guard try await network.get(otherMap).data == first else { return reject(variant, mirror: isMirror) }
        }
        let sample: (index: Int, digest: SHA256.Digest)
        if let previous = reference[variant] {
            sample = previous
        } else {
            // At the first segment, verify using an adjacent segment if available.
            guard list.resources.count > 1 else { return nil }
            let adjacent = index == 0 ? 1 : index - 1
            try check()
            sample = (adjacent, SHA256.hash(data: try await network.get(list.resources[adjacent]).data))
        }
        try check()
        let bytes = try await network.get(other.resources[sample.index]).data
        guard SHA256.hash(data: bytes) == sample.digest else { return reject(variant, mirror: isMirror) }
        try check()
        if isMirror { verified[variant] = other }
        return other
    }

    private func reject(_ variant: Int, mirror: Bool) -> RelayPlaylist? {
        if mirror { rejected.insert(variant) }
        emit(.incompatible)
        return nil
    }

    // Reopened requests and concurrent range readers share one upstream transfer.
    // Keep one recent response, only briefly and only while the route is alive.
    private struct Key: Hashable { let variant: Int; let index: Int }
    private struct Flight {
        let id: UUID
        let task: Task<RelayReply, Error>
        var readers: Set<UUID>
    }
    private var flights: [Key: Flight] = [:]
    private var recent: (key: Key, expires: Double, reply: RelayReply)?
    private var prefetch: Task<Void, Never>?
    private var risk = false
    private var low = false
    private var lastCompleted: Double?
    private var nextProbe = 0.0
    private var probing = false
    private var probeStage = 0
    private var generation = 0
    private var routeEpoch = 0
    private var selected: [Int: RelayPlaylist] = [:]
    private var onMirror = Set<Int>()
    private var mirrorRoot = false
    private var now: Double { ProcessInfo.processInfo.systemUptime }

    func update(risk: Bool, low: Bool, reset: Bool) {
        self.risk = risk
        self.low = low
        if !risk {
            probeStage = 0
            prefetch?.cancel()
            prefetch = nil
        }
        if reset {
            routeEpoch += 1
            recent = nil
            pending.removeAll()
            // A short backward seek can reuse an AVPlayer request already in progress.
            // detach() retires unused readers. Only teardown cancels active ones.
            if stopped {
                for flight in flights.values { flight.task.cancel() }
                flights.removeAll()
            }
        }
    }

    private func detach(_ key: Key, reader: UUID) {
        guard var flight = flights[key], flight.readers.remove(reader) != nil else { return }
        flights[key] = flight
        if flight.readers.isEmpty {
            let id = flight.id
            Task {
                try? await Task.sleep(for: .milliseconds(350))
                guard let orphan = flights[key], orphan.id == id, orphan.readers.isEmpty else { return }
                orphan.task.cancel()
                flights[key] = nil
            }
        }
    }

    private func segment(_ list: RelayPlaylist, variant: Int, index: Int) async throws -> RelayReply {
        let key = Key(variant: variant, index: index)
        if let recent, recent.key == key, recent.expires > now { return recent.reply }
        let reader = UUID()
        let task: Task<RelayReply, Error>
        if let existing = flights[key] {
            flights[key]?.readers.insert(reader)
            task = existing.task
        } else {
            guard flights.count < 6 else { throw RelayHTTP.Failure.invalid }
            let id = UUID()
            task = Task {
                defer { if flights[key]?.id == id { flights[key] = nil } }
                let reply = try await boundedFetch(list, variant: variant, index: index)
                try check()
                if reply.redirect == nil, reply.data.count <= 12 * 1024 * 1024 {
                    recent = (key, now + 3, reply)
                }
                return reply
            }
            flights[key] = Flight(id: id, task: task, readers: [reader])
        }
        return try await withTaskCancellationHandler {
            let reply = try await task.value
            try check()
            return reply
        } onCancel: {
            Task { await self.detach(key, reader: reader) }
        }
    }

    // One hard budget for the entire repair, including checking a second playlist.
    // Per-URL deadlines alone can add up to a minute across several requests.
    private func boundedFetch(_ base: RelayPlaylist, variant: Int, index: Int) async throws -> RelayReply {
        let seconds = low ? 10 : 20
        let fallback = (selected[variant] ?? base).resources[index]
        return try await withThrowingTaskGroup(of: RelayReply?.self) { group in
            group.addTask { try await self.fetch(base, variant: variant, index: index) }
            group.addTask {
                try await Task.sleep(for: .seconds(seconds))
                return nil
            }
            defer { group.cancelAll() }
            if let first = try await group.next(), let result = first { return result }
            try check()
            return failAndReset(NSURLErrorTimedOut, fallback: fallback)
        }
    }

    private func failAndReset(_ code: Int, fallback: URL) -> RelayReply {
        let old = client
        client = RelayHTTP()
        generation += 1
        old.retire()
        nextProbe = 0
        emit(.failed(code))
        return .direct(fallback)
    }

    // Only after a fast, successful reconnection. Reuse the same in-flight
    // request if AVPlayer asks for it. Never recursively fill a second buffer.
    private func warmNext(_ base: RelayPlaylist, variant: Int, index: Int) {
        let next = index + 1
        guard risk, prefetch == nil, base.resources.indices.contains(next),
              flights.count == 1, !stopped else { return }
        let epoch = routeEpoch
        prefetch = Task {
            defer { if routeEpoch == epoch { prefetch = nil } }
            guard !Task.isCancelled, risk, epoch == routeEpoch else { return }
            _ = try? await segment(base, variant: variant, index: next)
        }
    }

    private struct Winner {
        let response: RelayHTTP.Response
        let list: RelayPlaylist
        let mirror: Bool
        let fresh: Bool
        let seconds: Double
    }

    private func read(_ network: RelayHTTP, _ list: RelayPlaylist, _ index: Int,
                      mirror: Bool, fresh: Bool) async throws -> Winner {
        try check()
        let start = now
        let response = try await network.get(list.resources[index])
        try check()
        guard Self.validMedia(response.data, fragmented: list.initialization != nil) else {
            throw RelayHTTP.Failure.invalid
        }
        return Winner(response: response, list: list, mirror: mirror, fresh: fresh, seconds: now - start)
    }

    // The first valid response wins. Never wait for a slow probe if the incumbent works.
    private func race(_ base: RelayPlaylist, current: RelayPlaylist, variant: Int, index: Int,
                      delay: Double, stage: Int, epoch: Int) async throws -> Winner {
        let primary = client
        let spare = RelayHTTP()
        let alternate = onMirror.contains(variant)
        let version = generation
        var adopted = false
        probing = true
        defer {
            probing = false
            if !adopted { spare.stop() }
        }
        let result = try await withThrowingTaskGroup(of: Winner.self) { group in
            group.addTask {
                try await self.read(primary, current, index, mirror: alternate, fresh: false)
            }
            group.addTask {
                if delay > 0 { try await Task.sleep(for: .seconds(delay)) }
                try Task.checkCancellation()
                return try await self.probe(spare, base: base, current: current, variant: variant,
                                            index: index, alternate: alternate, stage: stage)
            }
            var failure: Error = RelayHTTP.Failure.invalid
            while let result = await group.nextResult() {
                switch result {
                case .success(let value):
                    group.cancelAll()
                    return value
                case .failure(let error):
                    if case RelayHTTP.Failure.tooLarge = error { failure = error }
                    else if !(error is CancellationError) { failure = error }
                }
            }
            throw failure
        }
        try check()
        if result.fresh && epoch == routeEpoch && generation == version {
            adopted = true
            switchClient(spare, result, variant)
        }
        return result
    }

    private func probe(_ network: RelayHTTP, base: RelayPlaylist, current: RelayPlaylist,
                       variant: Int, index: Int, alternate: Bool, stage: Int) async throws -> Winner {
        try check()
        nextProbe = now + (risk ? (stage >= 2 ? 35 : 8) : 15)
        if risk { probeStage = min(2, stage + 1) }
        emit(.probe(stage))
        if stage > 0 {
            if !alternate, stage >= 2, let mirror,
               let other = try await compatible(base, variant: variant, index: index,
                                                root: mirror, network: network, isMirror: true) {
                return try await read(network, other, index, mirror: true, fresh: true)
            }
            if let updated = try await compatible(base, variant: variant, index: index,
                                                  root: source, network: network, isMirror: false) {
                return try await read(network, updated, index, mirror: false, fresh: true)
            }
        }
        return try await read(network, current, index, mirror: alternate, fresh: true)
    }

    private func switchClient(_ fresh: RelayHTTP, _ result: Winner, _ variant: Int) {
        let old = client
        client = fresh
        generation += 1
        selected[variant] = result.list
        if result.mirror { onMirror.insert(variant) } else { onMirror.remove(variant) }
        old.retire()
        emit(.switched(generation))
    }

    private func fetch(_ base: RelayPlaylist, variant: Int, index: Int) async throws -> RelayReply {
        let start = now
        let current = selected[variant] ?? base
        let epoch = routeEpoch
        let version = generation
        let repeated = pending[variant].map {
            $0.index == index && (1.5...30).contains(start - $0.start)
        } ?? false
        pending[variant] = (index, start)
        let idle = lastCompleted.map { start - $0 > 25 } ?? false
        let alternate = onMirror.contains(variant)
        let urgent = risk || low
        let test = !probing && start >= nextProbe && (urgent || idle)
        let stage = risk ? probeStage : 0
        var lastError = 0
        // On a real failure use a new session even if the normal probe is cooling down.
        // Refresh the original manifest or validate the alternate before redirecting.
        for attempt in 0...3 {
            try check()
            do {
                let winner: Winner
                if attempt == 0 && !repeated {
                    if test {
                        winner = try await race(base, current: current, variant: variant, index: index,
                                                delay: urgent ? 0.15 : 1.5, stage: stage, epoch: epoch)
                    } else {
                        winner = try await read(client, current, index, mirror: alternate, fresh: false)
                    }
                } else {
                    if attempt == 0 { emit(.retry); continue }
                    let fresh = RelayHTTP()
                    var adopted = false
                    defer { if !adopted { fresh.stop() } }
                    // AVPlayer can retry at 3 s, before URLSession's 4 s timeout.
                    // Never spend every new reader's time budget on the same slow URL.
                    let mirrorFirst = (repeated || lastError == NSURLErrorTimedOut) && mirror != nil && !alternate
                    if attempt == (mirrorFirst ? 2 : 1) {
                        winner = try await read(fresh, current, index, mirror: alternate, fresh: true)
                    } else {
                        let other = attempt == (mirrorFirst ? 1 : 2) && !alternate
                        if attempt == 3 && alternate { continue }
                        guard let root = other ? mirror : source,
                              let list = try await compatible(base, variant: variant, index: index,
                                                               root: root, network: fresh, isMirror: other) else { continue }
                        winner = try await read(fresh, list, index, mirror: other, fresh: true)
                    }
                    try check()
                    if generation == version && epoch == routeEpoch {
                        adopted = true
                        switchClient(fresh, winner, variant)
                    }
                }
                try check()
                let data = winner.response.data
                if !winner.mirror, reference[variant] == nil {
                    reference[variant] = (index, SHA256.hash(data: data))
                }
                if pending[variant]?.index == index { pending.removeValue(forKey: variant) }
                lastCompleted = now
                let elapsed = now - start
                let repaired = attempt > 0 || winner.fresh
                if winner.fresh && winner.seconds < base.durations[index] / 2 &&
                    data.count <= 12 * 1024 * 1024 && epoch == routeEpoch {
                    warmNext(base, variant: variant, index: index)
                }
                if repaired || elapsed >= 2 || test {
                    emit(.timing(bytes: data.count, duration: base.durations[index],
                                 firstByteMS: winner.response.firstByteMS, elapsed: winner.seconds,
                                 reused: winner.response.reused, generation: generation))
                }
                emit(.loaded(bytes: data.count, seconds: base.durations[index], elapsed: elapsed,
                             alternate: winner.mirror, repaired: repaired))
                return RelayReply(mime: base.initialization == nil ? "video/mp2t" : "video/mp4", data: data)
            } catch RelayHTTP.Failure.tooLarge {
                pending[variant] = nil
                emit(.oversize)
                return .direct(current.resources[index])
            } catch {
                try check()
                if case RelayHTTP.Failure.unavailable(let code) = error { lastError = code }
                else { lastError = (error as NSError).code }
                if attempt == 0 { emit(.retry) }
                if now - start > 13 { break }
            }
        }
        try check()
        return failAndReset(lastError, fallback: current.resources[index])
    }

    static func validMedia(_ data: Data, fragmented: Bool) -> Bool {
        if !fragmented {
            return data.count >= 188 && data.count % 188 == 0 && data.first == 0x47 &&
                (data.count == 188 || data[188] == 0x47)
        }
        var offset = 0
        var moof = false
        var mdat = false
        while offset + 8 <= data.count {
            let size = data[offset..<(offset + 4)].reduce(0) { ($0 << 8) | Int($1) }
            guard size >= 8, size <= data.count - offset else { return false }
            let type = String(decoding: data[(offset + 4)..<(offset + 8)], as: UTF8.self)
            if type == "moof" { moof = true }
            if type == "mdat" { mdat = true }
            offset += size
        }
        return moof && mdat && offset == data.count
    }
}
