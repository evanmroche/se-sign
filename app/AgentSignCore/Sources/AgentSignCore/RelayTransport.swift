import Foundation

/// Moves the bytes of RelayClient's calls: one pooled URLSession for each origin, a total deadline
/// and a size limit for each call, and no redirects. It knows nothing about signatures.
///
/// The desk makes a new RelayClient for each poll. They all share `shared`, so a poll reuses the
/// open connection. An error drops the pool of that origin, so a dead connection is never used
/// twice, and a relay that is off costs the others nothing.
final class RelayTransport: @unchecked Sendable {
    static let shared: RelayTransport = {
        let c = URLSessionConfiguration.ephemeral
        c.httpCookieStorage = nil
        c.urlCache = nil
        return RelayTransport(configuration: c)
    }()

    /// The answer is larger than the call allows.
    struct TooLarge: Error {}

    /// A pool that was not used for this long is dropped. The desk polls every 2 seconds, so a
    /// gap means that the Mac slept or the app was suspended, and the connections may be dead.
    static let maxIdle: TimeInterval = 60

    private let configuration: URLSessionConfiguration
    private let lock = NSLock()
    /// By origin: scheme, host, and port.
    private var pools: [String: Pool] = [:]

    init(configuration: URLSessionConfiguration) { self.configuration = configuration }

    // A session with a delegate lives until it is invalidated.
    deinit { pools.values.forEach { $0.session.finishTasksAndInvalidate() } }

    /// Sends `req`. `firstAnswer` is the time until the response headers, and `total` the time
    /// until the last byte. Throws CancellationError when the task is canceled, TooLarge, or the
    /// network error. A redirect is not followed: it is the answer.
    ///
    /// `resent`: a connection broke, and URLSession sent the same bytes again by itself. Apple's
    /// URLSession does that for a GET, and has no switch for it.
    func load(_ req: URLRequest, firstAnswer: TimeInterval, total: TimeInterval,
              maxBytes: Int) async throws -> (data: Data, response: URLResponse, resent: Bool) {
        let load = Load(maxBytes: maxBytes)
        let used = start(req, load)
        for (after, onlyWithoutResponse) in [(firstAnswer, true), (total, false)] {
            DispatchQueue.global().asyncAfter(deadline: .now() + after) { [weak load] in
                load?.expire(onlyWithoutResponse: onlyWithoutResponse)
            }
        }
        do {
            let (data, response) = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { load.wait($0) }
            } onCancel: {
                load.finish(.failure(CancellationError()))
            }
            return (data, response, load.wasResent)
        } catch let e as URLError {
            if e.code == .cancelled { throw CancellationError() }
            drop(used)
            throw e
        }
    }

    /// Makes and starts the task under the lock: a task must not be made in a session that
    /// `drop` invalidated in the meantime.
    private func start(_ req: URLRequest, _ load: Load) -> Pool {
        lock.lock(); defer { lock.unlock() }
        let now = Date()
        for p in pools.values where abs(now.timeIntervalSince(p.lastUse)) > Self.maxIdle { remove(p) }
        let origin = Self.origin(req.url)
        let pool = pools[origin] ?? Pool(origin, configuration)
        pools[origin] = pool
        pool.lastUse = now
        let task = pool.session.dataTask(with: req)
        pool.delegate.add(load, for: task)
        load.start(task)
        return pool
    }

    private func drop(_ used: Pool) {
        lock.lock(); defer { lock.unlock() }
        if pools[used.origin] === used { remove(used) }
    }

    /// Calls that still run in the pool finish there. Needs the lock.
    private func remove(_ p: Pool) {
        pools[p.origin] = nil
        p.session.finishTasksAndInvalidate()
    }

    private static func origin(_ url: URL?) -> String {
        "\(url?.scheme ?? "")://\(url?.host ?? ""):\(url?.port.map(String.init) ?? "")".lowercased()
    }

    private final class Pool {
        let origin: String
        let delegate = Delegate()
        let session: URLSession
        /// Guarded by the transport's lock.
        var lastUse = Date()

        init(_ origin: String, _ c: URLSessionConfiguration) {
            self.origin = origin
            session = URLSession(configuration: c, delegate: delegate, delegateQueue: nil)
        }
    }

    /// One call. The first result wins and stops the task.
    private final class Load: @unchecked Sendable {
        private let lock = NSLock()
        private let maxBytes: Int
        private var task: URLSessionTask?
        private var response: URLResponse?
        private var data = Data()
        private var resent = false
        private var result: Result<(Data, URLResponse), Error>?
        private var waiter: CheckedContinuation<(Data, URLResponse), Error>?

        init(maxBytes: Int) { self.maxBytes = maxBytes }

        var wasResent: Bool { lock.lock(); defer { lock.unlock() }; return resent }

        func markResent() { lock.lock(); resent = true; lock.unlock() }

        func start(_ t: URLSessionTask) {
            lock.lock(); defer { lock.unlock() }
            task = t
            t.resume()
        }

        func wait(_ c: CheckedContinuation<(Data, URLResponse), Error>) {
            lock.lock()
            guard let result else {
                waiter = c
                lock.unlock()
                return
            }
            lock.unlock()
            c.resume(with: result)
        }

        func finish(_ r: Result<(Data, URLResponse), Error>) {
            lock.lock()
            guard result == nil else { lock.unlock(); return }
            result = r
            let c = waiter, t = task
            waiter = nil
            lock.unlock()
            if case .failure = r { t?.cancel() }
            c?.resume(with: r)
        }

        func expire(onlyWithoutResponse: Bool) {
            lock.lock()
            let late = !onlyWithoutResponse || response == nil
            lock.unlock()
            if late { finish(.failure(URLError(.timedOut, userInfo: [NSLocalizedDescriptionKey: "The request timed out."]))) }
        }

        /// False when the answer says that it is too large.
        func receive(_ r: URLResponse) -> Bool {
            lock.lock()
            response = r
            lock.unlock()
            guard r.expectedContentLength <= Int64(maxBytes) else {
                finish(.failure(TooLarge()))
                return false
            }
            return true
        }

        func receive(_ d: Data) {
            lock.lock()
            let fits = result == nil && data.count + d.count <= maxBytes
            if fits { data.append(d) }
            lock.unlock()
            if !fits { finish(.failure(TooLarge())) }
        }

        func complete(_ error: Error?) {
            lock.lock()
            let r = response, d = data
            lock.unlock()
            if let error { finish(.failure(error)) }
            else if let r { finish(.success((d, r))) }
            else { finish(.failure(URLError(.badServerResponse))) }
        }
    }

    private final class Delegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private var loads: [Int: Load] = [:]

        func add(_ l: Load, for t: URLSessionTask) {
            lock.lock(); defer { lock.unlock() }
            loads[t.taskIdentifier] = l
        }

        private func load(_ t: URLSessionTask, remove: Bool = false) -> Load? {
            lock.lock(); defer { lock.unlock() }
            return remove ? loads.removeValue(forKey: t.taskIdentifier) : loads[t.taskIdentifier]
        }

        /// The relay never redirects. A redirect would take a signed call to another host.
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            completionHandler(load(dataTask)?.receive(response) == true ? .allow : .cancel)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            load(dataTask)?.receive(data)
        }

        #if canImport(Darwin)
        /// Comes before didCompleteWithError.
        func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
            let sends = metrics.transactionMetrics.filter { $0.resourceFetchType == .networkLoad && $0.requestEndDate != nil }
            if sends.count > 1 { load(task)?.markResent() }
        }
        #endif

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            load(task, remove: true)?.complete(error)
        }
    }
}
