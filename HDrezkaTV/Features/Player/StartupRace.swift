import Foundation

/// Only host names live in memory. Never persist signed URLs, even for diagnostics.
struct StartupHosts {
    private var until: [String: Double] = [:]

    mutating func note(_ url: URL, slow: Bool, at now: Double) {
        guard let host = url.host?.lowercased() else { return }
        until = until.filter { $0.value > now }
        if slow {
            if until.count >= 32, let oldest = until.min(by: { $0.value < $1.value }) {
                until[oldest.key] = nil
            }
            until[host] = now + 600
        } else {
            until[host] = nil
        }
    }

    func order(_ urls: [URL], at now: Double) -> [Int] {
        func priority(_ url: URL) -> Int {
            let slow = (until[url.host?.lowercased() ?? ""] ?? 0) > now
            return (url.pathExtension.lowercased() == "m3u8" ? 0 : 2) + (slow ? 1 : 0)
        }
        return urls.indices.sorted { priority(urls[$0]) < priority(urls[$1]) }
    }
}

/// The first item is the normal AVKit player. Only one muted alternate can exist.
/// Keep the second HLS request alive while trying direct files on the primary.
struct StartupRace {
    enum State { case pending, ready, failed }
    enum Action: Equatable {
        case wait, accept, promote, discardAlternate, parallel(Int), replace(Int), exhausted
    }

    let started: Double
    private(set) var primary: Int
    var alternate: Int?
    private var remaining: [Int]
    private var nextAt: Double

    init(order: [Int], now: Double) {
        started = now
        primary = order[0]
        remaining = Array(order.dropFirst())
        nextAt = now + 4
    }

    mutating func advance(at now: Double, main: State, other: State?, canRace: Bool) -> Action {
        if main == .ready { return .accept }
        if other == .ready { return .promote }
        if other == .failed {
            alternate = nil
            nextAt = now
            return .discardAlternate
        }
        if now - started >= 32 { return .exhausted }
        if main == .failed && remaining.isEmpty && alternate == nil { return .exhausted }
        guard !remaining.isEmpty else { return .wait }
        let failed = main == .failed
        guard failed || (canRace && now >= nextAt) else { return .wait }
        let index = remaining.removeFirst()
        if !failed && alternate == nil {
            alternate = index
            nextAt = now + 4
            return .parallel(index)
        }
        primary = index
        nextAt = now + (alternate == nil ? 4 : 8)
        return .replace(index)
    }
}
