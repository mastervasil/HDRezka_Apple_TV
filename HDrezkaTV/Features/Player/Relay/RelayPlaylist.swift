import Foundation

/// Only known, finite VOD playlists are rewritten. Unknown URI-bearing tags, DRM,
/// live streams and byte-range playlists stay with the original AVFoundation loader.
struct RelayPlaylist {
    enum Kind { case master, media }
    let kind: Kind
    let resources: [URL]
    let durations: [Double]
    let initialization: URL?
    let body: Data

    init?(_ data: Data, base: URL) {
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        var lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard lines.first == "#EXTM3U", lines.count <= 40_000 else { return nil }
        let master = lines.contains { $0.hasPrefix("#EXT-X-STREAM-INF:") }
        guard master || lines.contains("#EXT-X-ENDLIST") else { return nil }
        var urls: [URL] = []
        var times: [Double] = []
        var map: URL?
        var needsURI = false
        for index in lines.indices {
            let line = lines[index]
            if line.isEmpty { continue }
            guard !line.contains("{$") else { return nil }
            if line.hasPrefix("#EXT-X-MAP:") {
                guard !master, urls.isEmpty, map == nil, line.hasPrefix("#EXT-X-MAP:URI=\""),
                      line.last == "\"" else { return nil }
                let path = String(line.dropFirst("#EXT-X-MAP:URI=\"".count).dropLast())
                guard !path.contains("\""), let url = Self.resolve(path, base) else { return nil }
                map = url
                lines[index] = "#EXT-X-MAP:URI=\"init.mp4\""
            } else if line.hasPrefix("#") {
                guard !line.contains("URI="), !line.hasPrefix("#EXT-X-KEY:"),
                      !line.hasPrefix("#EXT-X-BYTERANGE:"), !line.hasPrefix("#EXT-X-DEFINE:"),
                      !line.hasPrefix("#EXT-X-PART"), !line.hasPrefix("#EXT-X-GAP"),
                      !line.hasPrefix("#EXT-X-I-FRAMES-ONLY") else { return nil }
                if line.hasPrefix("#EXTINF:") {
                    guard !master, !needsURI, let raw = line.dropFirst(8).split(separator: ",").first,
                          let duration = Double(raw), duration.isFinite, duration > 0 else { return nil }
                    times.append(duration)
                    needsURI = true
                } else if line.hasPrefix("#EXT-X-STREAM-INF:") {
                    guard master, !needsURI else { return nil }
                    needsURI = true
                }
            } else {
                guard needsURI, let url = Self.resolve(line, base), urls.count < (master ? 16 : 12_000) else { return nil }
                let ext = map == nil ? "ts" : "m4s"
                lines[index] = master ? "v\(urls.count)/index.m3u8" : "s\(urls.count).\(ext)"
                urls.append(url)
                needsURI = false
            }
        }
        guard !needsURI, !urls.isEmpty else { return nil }
        kind = master ? .master : .media
        resources = urls
        durations = times
        initialization = map
        // This representation has no CDN addresses. Comparing it also checks
        // sequence numbers, discontinuities, codecs and every EXTINF duration.
        body = Data(lines.joined(separator: "\n").utf8)
    }

    private static func resolve(_ raw: String, _ base: URL) -> URL? {
        guard !raw.isEmpty, let url = URL(string: raw, relativeTo: base)?.absoluteURL,
              allowed(url) else { return nil }
        return url
    }

    static func allowed(_ url: URL) -> Bool {
        guard url.user == nil, url.password == nil, let host = url.host, !host.isEmpty else { return false }
        #if RELAY_TEST
        if host == "127.0.0.1", url.scheme == "http" { return true }
        #endif
        return url.scheme?.lowercased() == "https"
    }
}
