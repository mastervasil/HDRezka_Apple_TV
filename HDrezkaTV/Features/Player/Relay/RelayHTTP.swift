import Foundation

/// A per-playback, credential-free client with a hard per-response memory limit.
/// URLSession delivers delegate callbacks serially. Registration and cancellation
/// may run on another queue, so the table is protected separately.
final class RelayHTTP: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    enum Failure: Error { case invalid, tooLarge, unavailable(Int) }
    struct Response {
        let url: URL
        let data: Data
        let firstByteMS: Int?
        let reused: Bool?
    }
    private final class Transfer {
        var bytes = Data()
        let start = ProcessInfo.processInfo.systemUptime
        var firstByteMS: Int?
        var reused: Bool?
        var error: Error?
        let limit: Int
        let continuation: CheckedContinuation<Response, Error>
        init(limit: Int, continuation: CheckedContinuation<Response, Error>) {
            self.limit = limit
            self.continuation = continuation
        }
    }
    private let lock = NSLock()
    private var transfers: [Int: Transfer] = [:]
    private var session: URLSession!
    private var stopped = false

    override init() {
        super.init()
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.httpMaximumConnectionsPerHost = 4
        config.timeoutIntervalForRequest = 4
        config.timeoutIntervalForResource = 14
        session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }

    func retire() {
        lock.withLock { stopped = true }
        session.finishTasksAndInvalidate()
    }

    func stop() {
        lock.withLock { stopped = true }
        session.invalidateAndCancel()
    }

    func get(_ url: URL, limit: Int = 24 * 1024 * 1024) async throws -> Response {
        try Task.checkCancellation()
        guard RelayPlaylist.allowed(url) else { throw Failure.invalid }
        let task = try lock.withLock {
            if stopped { throw CancellationError() }
            return session.dataTask(with: url)
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                // Cancellation may already have completed before registration.
                if stopped || Task.isCancelled {
                    lock.unlock()
                    task.cancel()
                    continuation.resume(throwing: CancellationError())
                    return
                }
                transfers[task.taskIdentifier] = Transfer(limit: limit, continuation: continuation)
                lock.unlock()
                task.resume()
                if Task.isCancelled { task.cancel() }
            }
        } onCancel: {
            task.cancel()
        }
    }

    private func lookup(_ task: URLSessionTask, remove: Bool = false) -> Transfer? {
        lock.lock()
        defer { lock.unlock() }
        if remove { return transfers.removeValue(forKey: task.taskIdentifier) }
        return transfers[task.taskIdentifier]
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(request.url.map(RelayPlaylist.allowed) == true ? request : nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let transfer = lookup(dataTask), let http = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            return
        }
        if http.statusCode != 200 { transfer.error = Failure.unavailable(http.statusCode) }
        else if http.expectedContentLength > transfer.limit { transfer.error = Failure.tooLarge }
        completionHandler(transfer.error == nil ? .allow : .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let transfer = lookup(dataTask) else { return }
        guard transfer.bytes.count + data.count <= transfer.limit else {
            transfer.error = Failure.tooLarge
            dataTask.cancel()
            return
        }
        if transfer.firstByteMS == nil {
            transfer.firstByteMS = Int((ProcessInfo.processInfo.systemUptime - transfer.start) * 1000)
        }
        transfer.bytes.append(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        lookup(task)?.reused = metrics.transactionMetrics.last?.isReusedConnection
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let transfer = lookup(task, remove: true) else { return }
        if let error = transfer.error ?? error {
            transfer.continuation.resume(throwing: error)
        } else if let url = task.response?.url, !transfer.bytes.isEmpty {
            transfer.continuation.resume(returning: Response(url: url, data: transfer.bytes,
                firstByteMS: transfer.firstByteMS, reused: transfer.reused))
        } else {
            transfer.continuation.resume(throwing: Failure.invalid)
        }
    }
}
