import Foundation

/// One `app` download attempt: verde's own pinned connection, while verde is open. It asks for the
/// whole range once, waits for the core before writing, and has no total time limit, only
/// `idle_timeout_ms` without a byte. Used only on the downloads queue.
final class AppTransfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    let effect: EffectDownloadFetch
    private let host: String
    private let files: DownloadFiles
    private let queue: DispatchQueue
    private let configuration: URLSessionConfiguration
    private let emit: (Event) -> Void
    private let ended: () -> Void
    private var session: URLSession?
    private var allow: ((URLSession.ResponseDisposition) -> Void)?
    private var handle: FileHandle?
    private var position: Int64 = 0
    private var progressInterval: TimeInterval = 0.25
    private var reportedAt: TimeInterval = 0
    private var lastArrival: TimeInterval = 0
    private var watchdog: DispatchWorkItem?
    private var rejection: TransportFailure?
    private var finished = false

    init(effect: EffectDownloadFetch, host: String, files: DownloadFiles, queue: DispatchQueue,
         configuration: URLSessionConfiguration = SessionOperation.configuration(),
         emit: @escaping (Event) -> Void, ended: @escaping () -> Void) {
        self.effect = effect; self.host = host; self.files = files; self.queue = queue
        self.configuration = configuration; self.emit = emit; self.ended = ended
    }

    private static var uptime: TimeInterval { ProcessInfo.processInfo.systemUptime }
    private var idle: TimeInterval { Double(effect.idle_timeout_ms) / 1000 }

    func start() {
        guard let request = Self.request(effect) else { finish(TransportFailure(kind: .tls, code: .certificate)); return }
        configuration.timeoutIntervalForRequest = idle
        configuration.timeoutIntervalForResource = 7 * 24 * 60 * 60
        let delegates = OperationQueue()
        delegates.maxConcurrentOperationCount = 1
        delegates.underlyingQueue = queue
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: delegates)
        self.session = session
        lastArrival = Self.uptime
        watch(after: idle)
        session.dataTask(with: request).resume()
    }

    /// The attempt's request with exactly the core's headers, or nil when it leaves the pinned origin.
    static func request(_ effect: EffectDownloadFetch) -> URLRequest? {
        guard !effect.tls.spki_sha256.isEmpty,
              let url = TLSPolicy.endpoint(effect.url, origin: effect.tls.origin, websocket: false) else { return nil }
        // A slice may wait its turn far longer than a live connection may be silent.
        let silence = effect.transport == .system ? BackgroundTransfers.silence : Double(effect.idle_timeout_ms) / 1000
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: silence)
        request.httpShouldHandleCookies = false
        for header in effect.headers { request.addValue(header.value, forHTTPHeaderField: header.name) }
        return request
    }

    /// URLSession's request timeout covers a silent connection too; this also ends one that only trickles
    /// non-body traffic, and one that is held up before the headers.
    private func watch(after delay: TimeInterval) {
        let item = DispatchWorkItem { [weak self] in
            guard let self, !self.finished else { return }
            let left = self.idle - (Self.uptime - self.lastArrival)
            if left <= 0 { self.finish(TransportFailure(kind: .timeout, code: .timeout)) } else { self.watch(after: left) }
        }
        watchdog = item
        queue.asyncAfter(deadline: .now() + max(delay, 0.01), execute: item)
    }

    /// The core accepted the response: its body goes to the partial file from `offset` on.
    func write(_ permission: EffectDownloadWrite) {
        guard !finished, let allow else { return }
        self.allow = nil
        do {
            handle = try files.open(host, permission)
            position = permission.offset
            progressInterval = Double(permission.progress_interval_ms) / 1000
            reportedAt = Self.uptime
            allow(.allow)
        } catch {
            allow(.cancel)
            finish(error is DownloadFiles.Gap ? TransportFailure(kind: .network, code: .unknown) : TransportFailure(kind: .resource, code: .unavailable))
        }
    }

    /// `download_stop`: keeps the bytes and lets go of the file before reporting.
    func stop() { finish(TransportFailure(kind: .cancelled, code: .cancelled)) }

    /// `download_delete`, or a newer attempt took over: ends without a report.
    func abandon() { finish(nil, report: false) }

    private func finish(_ failure: TransportFailure?, report: Bool = true) {
        guard !finished else { return }
        finished = true
        watchdog?.cancel(); watchdog = nil
        allow?(.cancel); allow = nil
        try? handle?.close(); handle = nil
        session?.invalidateAndCancel(); session = nil
        ended()
        guard report else { return }
        emit(.download_done(EventDownloadDone(now_ms: 0, wall_time_ms: 0, effect_id: effect.effect_id,
                                              position: files.length(host, effect.download_id), error: failure)))
    }

    // MARK: URLSession

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        switch TLSPolicy.answer(challenge, origin: effect.tls.origin, pin: effect.tls.spki_sha256) {
        case .success(let credential): completionHandler(.useCredential, credential)
        case .failure(let refused):
            rejection = refused.failure
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard !finished, allow == nil, handle == nil, let http = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            finish(TransportFailure(kind: .network, code: .unknown)); return
        }
        lastArrival = Self.uptime
        // Held until the core answers, so nothing is written before `download_write`.
        allow = completionHandler
        emit(.download_response(EventDownloadResponse(now_ms: 0, wall_time_ms: 0, effect_id: effect.effect_id,
                                                      status: UInt16(clamping: http.statusCode), headers: downloadHeaders(http))))
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !finished, let handle else { return }
        do { try handle.write(contentsOf: data) }
        catch { finish(TransportFailure(kind: .resource, code: .unavailable)); return }
        position += Int64(data.count)
        lastArrival = Self.uptime
        guard lastArrival - reportedAt >= progressInterval else { return }
        reportedAt = lastArrival
        emit(.download_progress(EventDownloadProgress(now_ms: 0, wall_time_ms: 0, effect_id: effect.effect_id, position: position)))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        finish(rejection ?? error.map(downloadFailure))
    }
}

/// The headers the core judges a response by (core-api.md §13); no other is passed on or saved.
func downloadHeaders(_ response: HTTPURLResponse) -> [Header] {
    ["Content-Length", "Content-Range", "Content-Encoding", "ETag", "Last-Modified", "X-Verde-Slice", "X-Verde-File-ETag"]
        .compactMap { name in response.value(forHTTPHeaderField: name).map { Header(name: name, value: $0) } }
}

/// Like other requests, except where a download must not be given up for good: a handshake cut off by a
/// bad link is a lost connection (a refused certificate or pin is reported by the challenge itself),
/// and failed writes mean the phone's storage.
func downloadFailure(_ error: Error) -> TransportFailure {
    if isStorageError(error as NSError) { return TransportFailure(kind: .resource, code: .unavailable) }
    switch (error as NSError).code {
    case NSURLErrorSecureConnectionFailed: return TransportFailure(kind: .network, code: .reset)
    case NSURLErrorCannotCreateFile, NSURLErrorCannotOpenFile, NSURLErrorCannotCloseFile, NSURLErrorCannotWriteToFile,
         NSURLErrorCannotRemoveFile, NSURLErrorCannotMoveFile:
        return TransportFailure(kind: .resource, code: .unavailable)
    default: return SessionOperation.map(error)
    }
}

/// The phone's storage is full or refuses writes; URLSession may wrap that in an error of its own.
private func isStorageError(_ error: NSError) -> Bool {
    switch error.domain {
    case NSPOSIXErrorDomain where [ENOSPC, EDQUOT, EROFS].contains(Int32(truncatingIfNeeded: error.code)): return true
    case NSCocoaErrorDomain where [NSFileWriteOutOfSpaceError, NSFileWriteVolumeReadOnlyError, NSFileWriteNoPermissionError].contains(error.code): return true
    default: return (error.userInfo[NSUnderlyingErrorKey] as? NSError).map(isStorageError) ?? false
    }
}
