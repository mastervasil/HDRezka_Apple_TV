import Foundation
import Network

/// Per-controller loopback HTTP endpoint. Paths only select pre-registered
/// resources; the client cannot supply a destination URL or upstream headers.
@MainActor
final class HLSRelay {
    private var listener: NWListener?
    private(set) var port: UInt16?
    private var origins: [String: RelayOrigin] = [:]
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private var jobs: [ObjectIdentifier: Task<Void, Never>] = [:]

    enum Availability { case healthy, restored, unavailable, obsolete }
    private let identity = UUID().uuidString

    func start() { listen(on: .any) }

    private func listen(on requestedPort: NWEndpoint.Port) {
        guard listener == nil else { return }
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: requestedPort)
        params.requiredInterfaceType = .loopback
        guard let server = try? NWListener(using: params) else { return }
        listener = server
        server.stateUpdateHandler = { [weak self, weak server] state in
            MainActor.assumeIsolated {
                guard let self, let server, self.listener === server else { return }
                #if RELAY_TEST
                if self.simulateStalePort { return }
                #endif
                switch state {
                case .ready: self.port = server.port?.rawValue
                case .failed, .cancelled: self.closeListener()
                default: break
                }
            }
        }
        server.newConnectionHandler = { [weak self, weak server] connection in
            MainActor.assumeIsolated {
                guard let self, let server, self.listener === server, self.port != nil, self.connections.count < 6,
                      case .hostPort(let host, _) = connection.endpoint,
                      case .ipv4(let address) = host, address == .loopback else {
                    connection.cancel()
                    return
                }
                self.accept(connection)
            }
        }
        server.start(queue: .main)
    }

    func register(source: URL, mirror: URL?,
                  onEvent: @escaping @MainActor (URL, RelayEvent) -> Void) -> URL? {
        guard let port, origins.count < 3, RelayPlaylist.allowed(source),
              source.pathExtension.lowercased() == "m3u8" else { return nil }
        let token = UUID().uuidString
        guard let url = URL(string: "http://127.0.0.1:\(port)/\(token)/index.m3u8") else { return nil }
        origins[token] = RelayOrigin(source: source, mirror: mirror) { event in
            Task { @MainActor in onEvent(url, event) }
        }
        return url
    }

    func update(_ url: URL?, risk: Bool, low: Bool, reset: Bool = false) {
        guard let url, let token = url.path.split(separator: "/").first,
              let origin = origins[String(token)] else { return }
        Task { await origin.update(risk: risk, low: low, reset: reset) }
    }

    func keep(_ urls: [URL]) {
        let tokens = Set(urls.compactMap { $0.path.split(separator: "/").first.map(String.init) })
        for key in Array(origins.keys) where !tokens.contains(key) {
            if let origin = origins.removeValue(forKey: key) { Task { await origin.stop() } }
        }
    }

    func stop() {
        closeListener()
        keep([])
    }

    private func closeListener() {
        #if RELAY_TEST
        simulateStalePort = false
        #endif
        listener?.cancel()
        listener = nil
        port = nil
        for id in Array(connections.keys) { close(id) }
    }

    #if RELAY_TEST
    // Simulate a socket lost during suspension, including a stale "ready" state.
    func holdPortForTest(_ value: UInt16) { listen(on: NWEndpoint.Port(rawValue: value)!) }
    private var simulateStalePort = false
    func simulateSleep() {
        simulateStalePort = true
        listener?.cancel()
    }
    #endif

    // A ready NWListener can have lost its socket while the app was suspended.
    // Probe loopback only, without sending a stream URL or triggering a CDN read.
    private func reachable(_ expected: UInt16) async -> Bool {
        guard port == expected,
              let url = URL(string: "http://127.0.0.1:\(expected)/health") else { return false }
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 1
        config.timeoutIntervalForResource = 1
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        guard let (_, raw) = try? await session.data(for: request),
              let response = raw as? HTTPURLResponse else { return false }
        return response.url == url && response.statusCode == 204 &&
            response.value(forHTTPHeaderField: "X-Relay-ID") == identity
    }

    // Rebind the same port and retain registered paths. AVPlayer can keep the
    // existing item, its buffer and paused state. Never revive a retired route.
    func restore(_ url: URL) async -> Availability {
        guard url.host == "127.0.0.1", let value = url.port, let expected = UInt16(exactly: value),
              let socket = NWEndpoint.Port(rawValue: expected),
              let key = url.path.split(separator: "/").first.map(String.init),
              let origin = origins[key] else { return .obsolete }
        func active() -> Bool { !Task.isCancelled && origins[key] === origin }
        guard active() else { return .obsolete }
        if await reachable(expected) { return active() ? .healthy : .obsolete }
        guard active() else { return .obsolete }
        if let port, port != expected { return .unavailable }
        closeListener()
        listen(on: socket)
        for _ in 0..<40 where port == nil && listener != nil {
            try? await Task.sleep(for: .milliseconds(25))
            guard active() else { return .obsolete }
        }
        guard active() else { return .obsolete }
        if await reachable(expected) { return active() ? .restored : .obsolete }
        guard active() else { return .obsolete }
        closeListener()
        start()
        return .unavailable
    }

    private func close(_ id: ObjectIdentifier) {
        jobs.removeValue(forKey: id)?.cancel()
        connections.removeValue(forKey: id)?.cancel()
    }

    private func accept(_ connection: NWConnection) {
        let id = ObjectIdentifier(connection)
        connections[id] = connection
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: MainActor.assumeIsolated { self?.close(id) }
            default: break
            }
        }
        connection.start(queue: .main)
        receive(connection, Data())
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self, weak connection] in
            guard let self, let connection, self.connections[id] === connection,
                  self.jobs[id] == nil else { return }
            self.close(id)
        }
    }

    private func receive(_ connection: NWConnection, _ buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] chunk, _, done, error in
            MainActor.assumeIsolated {
                let id = ObjectIdentifier(connection)
                guard let self, self.connections[id] === connection else { return }
                var data = buffer
                if let chunk { data.append(chunk) }
                guard error == nil, data.count <= 16384 else { self.close(id); return }
                if let end = data.range(of: Data("\r\n\r\n".utf8)) {
                    self.route(connection, header: String(decoding: data[..<end.lowerBound], as: UTF8.self))
                } else if !done { self.receive(connection, data) }
                else { self.close(id) }
            }
        }
    }

    private func route(_ connection: NWConnection, header: String) {
        let id = ObjectIdentifier(connection)
        let lines = header.components(separatedBy: "\r\n")
        let request = lines[0].split(separator: " ")
        guard request.count == 3, request[0] == "GET" || request[0] == "HEAD",
              request[1].hasPrefix("/"), let port,
              lines.contains(where: { $0.lowercased() == "host: 127.0.0.1:\(port)" }) else {
            send(connection, status: "400 Bad Request")
            return
        }
        if request[0] == "HEAD", request[1] == "/health" {
            send(connection, status: "204 No Content", extra: "X-Relay-ID: \(identity)\r\n", head: true)
            return
        }
        let path = request[1].dropFirst().split(separator: "/", maxSplits: 1)
        guard path.count == 2, let origin = origins[String(path[0])] else {
            send(connection, status: "404 Not Found")
            return
        }
        let range = lines.first { $0.lowercased().hasPrefix("range:") }?.dropFirst(6).trimmingCharacters(in: .whitespaces)
        jobs[id] = Task { [weak self] in
            do {
                let reply = try await origin.reply(path: String(path[1]))
                guard !Task.isCancelled else { return }
                self?.respond(connection, reply: reply, head: request[0] == "HEAD", range: range)
            } catch {
                if !Task.isCancelled { self?.send(connection, status: "502 Bad Gateway") }
            }
        }
        // A seek or dismissal may close the reader before the upstream request ends.
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { [weak self] _, _, _, _ in
            MainActor.assumeIsolated { self?.close(id) }
        }
    }

    private func respond(_ connection: NWConnection, reply: RelayReply, head: Bool, range: String?) {
        if let url = reply.redirect {
            send(connection, status: "302 Found", extra: "Location: \(url.absoluteString)\r\n")
            return
        }
        var data = reply.data
        var extra = "Content-Type: \(reply.mime)\r\nAccept-Ranges: bytes\r\n"
        var status = "200 OK"
        if let range {
            guard let bytes = Self.byteRange(range, size: data.count) else {
                send(connection, status: "416 Range Not Satisfiable", extra: "Content-Range: bytes */\(data.count)\r\n")
                return
            }
            status = "206 Partial Content"
            extra += "Content-Range: bytes \(bytes.lowerBound)-\(bytes.upperBound - 1)/\(data.count)\r\n"
            if bytes != data.indices { data = data.subdata(in: bytes) }
        }
        send(connection, status: status, extra: extra, data: data, head: head)
    }

    nonisolated static func byteRange(_ range: String, size: Int) -> Range<Int>? {
        guard range.hasPrefix("bytes="), size > 0 else { return nil }
        let parts = range.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        if parts[0].isEmpty {
            guard let n = Int(parts[1]), n > 0 else { return nil }
            return max(0, size - n)..<size
        }
        guard let start = Int(parts[0]), (0..<size).contains(start) else { return nil }
        if parts[1].isEmpty { return start..<size }
        guard let end = Int(parts[1]), end >= start else { return nil }
        return start..<(min(size - 1, end) + 1)
    }

    private func send(_ connection: NWConnection, status: String, extra: String = "", data: Data = Data(), head: Bool = false) {
        let id = ObjectIdentifier(connection)
        guard connections[id] === connection else { return }
        let header = "HTTP/1.1 \(status)\r\n\(extra)Content-Length: \(data.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(header.utf8), completion: .idempotent)
        connection.send(content: head ? Data() : data, contentContext: .finalMessage, isComplete: true,
                        completion: .contentProcessed { [weak self] _ in
            MainActor.assumeIsolated { self?.close(id) }
        })
    }
}
