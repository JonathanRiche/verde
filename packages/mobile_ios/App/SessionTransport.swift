import Foundation
import Security
import CryptoKit

/// HTTP connections are reused only for an immutable origin/pin pair. Probes
/// and sockets retain their own sessions. No cookies, cache or redirects.
final class SessionTransport: CoreTransport {
    private let queue = DispatchQueue(label: "dev.verdeai.core.transport")
    private lazy var pool = HTTPConnectionPool(queue: queue)
    private var operations: [String: SessionOperation] = [:]
    private let files = FileBuffer()
    /// Shared by every connection the app opens to this host; nil in tests that download nothing.
    private let downloads: DownloadExecutor?
    init(downloads: DownloadExecutor? = nil) { self.downloads = downloads }
    func willShutdown() { downloads?.release(ObjectIdentifier(self)) }
    func takeFile(_ id: String) -> FileBytes? { files.take(id) }
    func discardFile(_ id: String) {
        files.discard(id)
        queue.async { Array(self.operations.values).filter { $0.ownsFile(id) }.forEach { $0.cancel() } }
    }

    func execute(_ effect: Effect, emit: @escaping (Event) -> Void) {
        switch effect {
        case .download_fetch, .download_write, .download_stop, .download_delete:
            // Their own queue: writing a file must not hold up chats.
            if let downloads { downloads.execute(effect, owner: ObjectIdentifier(self), emit: emit) }
            else if case .download_fetch(let e) = effect {
                emit(.download_done(EventDownloadDone(now_ms: 0, wall_time_ms: 0, effect_id: e.effect_id, position: 0,
                                                      error: TransportFailure(kind: .resource, code: .unavailable))))
            }
            return
        default: break
        }
        queue.async {
            switch effect {
            case .file_fetch(let e): self.start(id: e.effect_id, effect: effect, emit: emit)
            case .http_request(let e): self.start(id: e.effect_id, effect: effect, emit: emit)
            case .tls_probe(let e):
                // Evict idle/half-open pooled sockets before reconnecting (parity with Android).
                self.pool.close()
                self.start(id: e.effect_id, effect: effect, emit: emit)
            case .ws_open(let e): self.start(id: e.effect_id, effect: effect, emit: emit)
            case .http_cancel(let e): self.operations[e.request_id]?.cancel()
            case .ws_close(let e): self.operations[e.socket_id]?.close(code: e.code)
            case .ws_send(let e):
                if let socket = self.operations[e.socket_id] { socket.send(e.text) }
                else {
                    emit(.ws_closed(EventWsClosed(now_ms: 0, wall_time_ms: 0, socket_id: e.socket_id,
                        generation: e.generation, code: nil, clean: false,
                        error: TransportFailure(kind: .network, code: .unavailable))))
                }
            default:
                // Never fatal: an effect this build can't run is refused where it has a
                // completion (so the core settles its intent) and dropped otherwise.
                if let refusal = Self.refusal(effect) { emit(refusal) }
            }
        }
    }

    static func refusal(_ effect: Effect) -> Event? { nil }
    private func start(id: String, effect: Effect, emit: @escaping (Event) -> Void) {
        let operation = SessionOperation(effect: effect, queue: queue, pool: pool, emit: emit, fileReceived: { [files] id, bytes in files.put(id, bytes) }) { [weak self] in
            self?.operations.removeValue(forKey: id)
        }
        operations[id] = operation
        operation.start()
    }
    func stop() {
        downloads?.release(ObjectIdentifier(self))
        queue.async {
            let active = Array(self.operations.values)
            active.forEach { $0.cancel() }
            self.pool.close()
            self.files.clear()
        }
    }
}

/// Owned by one transport and used only on its serial queue. A trust change
/// cancels old tasks as well as discarding idle connections.
final class HTTPConnectionPool {
    private let queue: DispatchQueue
    private var current: PinnedHTTPSession?
    init(queue: DispatchQueue) { self.queue = queue }
    func connection(origin: String, pin: String) -> PinnedHTTPSession {
        if let current, current.origin == origin, current.pin == pin { return current }
        close()
        let connection = PinnedHTTPSession(origin: origin, pin: pin, queue: queue)
        current = connection
        return connection
    }
    func close() { current?.close(); current = nil }
    deinit { close() }
}

/// URLSession owns its delegate. Explicit close breaks that ownership and
/// removes task routing; completing one request never closes another request.
final class PinnedHTTPSession: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    let origin: String
    let pin: String
    private(set) var closed = false
    private var operations: [Int: SessionOperation] = [:]
    private(set) var session: URLSession!
    init(origin: String, pin: String, queue: DispatchQueue) {
        self.origin = origin; self.pin = pin
        super.init()
        let config = SessionOperation.configuration()
        // Match the core's correlation limit. Foundation's default six HTTP/1
        // connections let parked tails starve sends and terminal input.
        config.httpMaximumConnectionsPerHost = 256
        // Each operation enforces its own total deadline. A parked RPC must
        // not shorten other requests sharing this session.
        config.timeoutIntervalForResource = 24 * 60 * 60
        let delegates = OperationQueue()
        delegates.maxConcurrentOperationCount = 1
        delegates.underlyingQueue = queue
        session = URLSession(configuration: config, delegate: self, delegateQueue: delegates)
    }
    func attach(_ operation: SessionOperation, task: URLSessionTask) { operations[task.taskIdentifier] = operation }
    func detach(_ task: URLSessionTask) { operations.removeValue(forKey: task.taskIdentifier) }
    func close() {
        guard !closed else { return }
        closed = true
        Array(operations.values).forEach { $0.cancel() }
        operations.removeAll()
        session.invalidateAndCancel()
    }
    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        authenticate(challenge, completionHandler)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        authenticate(challenge, completionHandler)
    }
    private func authenticate(_ challenge: URLAuthenticationChallenge,
                              _ complete: (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        guard !closed, space.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = space.serverTrust, space.host == URL(string: origin)?.host,
              space.port == (URL(string: origin)?.port ?? 443), !pin.isEmpty else {
            complete(.cancelAuthenticationChallenge, nil)
            reject(TransportFailure(kind: .tls, code: .certificate)); return
        }
        let (trusted, observed) = TLSPolicy.inspect(trust, host: space.host)
        if let failure = TLSPolicy.failure(systemTrusted: trusted, observed: observed, expected: pin) {
            complete(.cancelAuthenticationChallenge, nil); reject(failure)
        } else { complete(.useCredential, URLCredential(trust: trust)) }
    }
    private func reject(_ failure: TransportFailure) {
        Array(operations.values).forEach { $0.rejectTLS(failure) }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let operation = operations[dataTask.taskIdentifier] else { completionHandler(.cancel); return }
        operation.urlSession(session, dataTask: dataTask, didReceive: response, completionHandler: completionHandler)
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        operations[dataTask.taskIdentifier]?.urlSession(session, dataTask: dataTask, didReceive: data)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        operations[task.taskIdentifier]?.urlSession(session, task: task, didCompleteWithError: error)
    }
}

/// Why a server-trust challenge was refused.
struct TLSRefusal: Error { let failure: TransportFailure }

enum TLSPolicy {
    /// The credential that lets request bytes leave: the pinned origin itself, system trust and the pin.
    /// Anything that can't be checked is refused.
    static func answer(_ challenge: URLAuthenticationChallenge, origin: String, pin: String) -> Result<URLCredential, TLSRefusal> {
        let space = challenge.protectionSpace, base = URL(string: origin)
        guard !pin.isEmpty, space.authenticationMethod == NSURLAuthenticationMethodServerTrust, let trust = space.serverTrust,
              let host = base?.host, space.host == host, space.port == (base?.port ?? 443) else {
            return .failure(TLSRefusal(failure: TransportFailure(kind: .tls, code: .certificate)))
        }
        let (trusted, observed) = inspect(trust, host: space.host)
        if let refused = failure(systemTrusted: trusted, observed: observed, expected: pin) { return .failure(TLSRefusal(failure: refused)) }
        return .success(URLCredential(trust: trust))
    }

    static func failure(systemTrusted: Bool, observed: String?, expected: String?) -> TransportFailure? {
        guard systemTrusted, observed != nil else { return TransportFailure(kind: .tls, code: .certificate) }
        if let expected, observed != expected { return TransportFailure(kind: .tls, code: .pin_mismatch) }
        return nil
    }

    static func endpoint(_ raw: String, origin: String, websocket: Bool) -> URL? {
        guard let url = URL(string: raw), let base = URL(string: origin),
              url.scheme == (websocket ? "wss" : "https"), base.scheme == "https",
              url.host != nil, url.host == base.host, (url.port ?? 443) == (base.port ?? 443),
              url.user == nil, url.password == nil, url.fragment == nil,
              base.user == nil, base.password == nil, base.query == nil, base.fragment == nil,
              base.path.isEmpty || base.path == "/" else { return nil }
        return url
    }

    static func inspect(_ trust: SecTrust, host: String) -> (Bool, String?) {
        // Explicit SSL policy validates the hostname as well as the chain.
        guard SecTrustSetPolicies(trust, SecPolicyCreateSSL(true, host as CFString)) == errSecSuccess,
              SecTrustEvaluateWithError(trust, nil),
              let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              let leaf = chain.first,
              let spki = spki(certificate: SecCertificateCopyData(leaf) as Data) else { return (false, nil) }
        // K-07 persists and compares canonical lowercase SHA-256 hex.
        let hash = SHA256.hash(data: spki).map { String(format: "%02x", $0) }.joined()
        return (true, hash)
    }

    // Extract the complete DER SubjectPublicKeyInfo, including algorithm and
    // parameters. SecKeyCopyExternalRepresentation alone is NOT an SPKI hash.
    static func spki(certificate: Data) -> Data? {
        let bytes = [UInt8](certificate)
        func item(_ offset: Int, limit: Int) -> (tag: UInt8, body: Int, end: Int)? {
            guard offset >= 0, offset + 2 <= limit, limit <= bytes.count else { return nil }
            var cursor = offset + 2
            var length = Int(bytes[offset + 1])
            if length & 0x80 != 0 {
                let count = length & 0x7f
                guard count > 0, count <= 4, cursor + count <= limit else { return nil }
                length = 0
                for _ in 0..<count { length = (length << 8) | Int(bytes[cursor]); cursor += 1 }
            }
            guard length <= limit - cursor else { return nil }
            return (bytes[offset], cursor, cursor + length)
        }
        guard let root = item(0, limit: bytes.count), root.tag == 0x30, root.end == bytes.count,
              let tbs = item(root.body, limit: root.end), tbs.tag == 0x30 else { return nil }
        var cursor = tbs.body
        if let version = item(cursor, limit: tbs.end), version.tag == 0xa0 { cursor = version.end }
        // serialNumber, signature, issuer, validity, subject
        for _ in 0..<5 {
            guard let field = item(cursor, limit: tbs.end) else { return nil }
            cursor = field.end
        }
        guard let key = item(cursor, limit: tbs.end), key.tag == 0x30 else { return nil }
        return Data(bytes[cursor..<key.end])
    }
}

struct HTTPStream {
    let response: (HTTPURLResponse) -> Void
    let data: (Data) -> Void
    let complete: (Error?) -> Void
}

final class SessionOperation: NSObject, URLSessionDataDelegate, URLSessionWebSocketDelegate, @unchecked Sendable {
    private let effect: Effect
    private let stream: HTTPStream?
    private let fileIntent: String?
    private let streamFile: Bool
    private var spoolURL: URL?
    private var spool: FileHandle?
    private var spoolSize: Int64 = 0
    private let fileReceived: (String, FileBytes) -> Void
    private let queue: DispatchQueue
    private let emit: (Event) -> Void
    private let ended: () -> Void
    private let pool: HTTPConnectionPool?
    private var connection: PinnedHTTPSession?
    private var deadline: DispatchWorkItem?
    private var session: URLSession?
    private(set) var task: URLSessionTask?
    private var finished = false
    private var failure: TransportFailure?
    private var body = Data()
    private var response: HTTPURLResponse?
    private var pendingSends: [String] = []
    private var sending = false
    private var openedAt: TimeInterval?

    init(effect: Effect, queue: DispatchQueue, pool: HTTPConnectionPool? = nil, emit: @escaping (Event) -> Void, fileReceived: @escaping (String, FileBytes) -> Void = { _, _ in }, stream: HTTPStream? = nil, ended: @escaping () -> Void) {
        if case .file_fetch(let e) = effect {
            self.effect = .http_request(EffectHttpRequest(effect_id: e.effect_id, generation: e.generation, method: "GET", url: e.url, headers: e.headers, body_base64: nil, timeout_ms: e.timeout_ms, max_response_bytes: e.max_response_bytes == 0 ? UInt32.max : min(e.max_response_bytes, 32 * 1024 * 1024), tls: e.tls))
            fileIntent = e.intent_id
            streamFile = e.max_response_bytes == 0
        } else { self.effect = effect; fileIntent = nil; streamFile = false }
        self.stream = stream
        self.fileReceived = fileReceived
        self.queue = queue; self.pool = pool; self.emit = emit; self.ended = ended
    }
    private var policy: (origin: String, pin: String?) {
        switch effect {
        case .http_request(let e): return (e.tls.origin, e.tls.spki_sha256)
        case .ws_open(let e): return (e.tls.origin, e.tls.spki_sha256)
        case .tls_probe(let e): return (e.origin, nil)
        default: preconditionFailure("session_effect_required")
        }
    }
    static func configuration(for effect: Effect? = nil) -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 30
        switch effect {
        case .http_request(let e):
            // Parked RPCs carry longer core deadlines than interactive requests.
            config.timeoutIntervalForRequest = Double(e.timeout_ms) / 1000
            config.timeoutIntervalForResource = Double(e.timeout_ms) / 1000
        case .ws_open:
            // Resource timeout is the total socket lifetime, including time spent
            // receiving messages. Auth renewal/backgrounding owns its closure;
            // the short request timeout still bounds connection establishment.
            config.timeoutIntervalForResource = 24 * 60 * 60
        default: break
        }
        return config
    }
    func start(resume: Bool = true) {
        let config = Self.configuration(for: effect)
        let delegates = OperationQueue()
        delegates.maxConcurrentOperationCount = 1
        delegates.underlyingQueue = queue
        if case .http_request = effect, let pool {
            connection = pool.connection(origin: policy.origin, pin: policy.pin ?? "")
        }
        let session = connection?.session ?? URLSession(configuration: config, delegate: self, delegateQueue: delegates)
        self.session = session
        switch effect {
        case .http_request(let e):
            guard let url = TLSPolicy.endpoint(e.url, origin: e.tls.origin, websocket: false),
                  !e.tls.spki_sha256.isEmpty else { fail(.tls, .certificate); return }
            var request = URLRequest(url: url)
            request.httpMethod = e.method
            request.timeoutInterval = Double(e.timeout_ms) / 1000
            request.httpShouldHandleCookies = false
            for header in e.headers { request.addValue(header.value, forHTTPHeaderField: header.name) }
            if let encoded = e.body_base64 {
                guard let data = Data(base64Encoded: encoded) else { fail(.resource, .resource); return }
                request.httpBody = data
            }
            task = session.dataTask(with: request)
        case .ws_open(let e):
            guard let url = TLSPolicy.endpoint(e.url, origin: e.tls.origin, websocket: true),
                  !e.tls.spki_sha256.isEmpty else { fail(.tls, .certificate); return }
            let socket = session.webSocketTask(with: url, protocols: e.protocols)
            socket.maximumMessageSize = Int(e.max_message_bytes)
            task = socket
        case .tls_probe(let e):
            guard let url = TLSPolicy.endpoint(e.origin, origin: e.origin, websocket: false) else {
                fail(.tls, .certificate); return
            }
            // Cancel at the server-trust challenge: never send an HTTP request.
            var request = URLRequest(url: url)
            request.httpMethod = "HEAD"
            task = session.dataTask(with: request)
        default: return
        }
        if let task, let connection { connection.attach(self, task: task) }
        if resume {
            if case .http_request(let e) = effect {
                let deadline = DispatchWorkItem { [weak self] in self?.fail(.timeout, .timeout) }
                self.deadline = deadline
                queue.asyncAfter(deadline: .now() + Double(e.timeout_ms) / 1000, execute: deadline)
            }
            task?.resume()
        }
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        authenticate(challenge, completionHandler)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        authenticate(challenge, completionHandler)
    }
    private func authenticate(_ challenge: URLAuthenticationChallenge,
                              _ complete: (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard !finished, challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust,
              challenge.protectionSpace.host == URL(string: policy.origin)?.host,
              challenge.protectionSpace.port == (URL(string: policy.origin)?.port ?? 443) else {
            failure = TransportFailure(kind: .tls, code: .certificate)
            complete(.cancelAuthenticationChallenge, nil)
            return
        }
        let (trusted, pin) = TLSPolicy.inspect(trust, host: challenge.protectionSpace.host)
        if case .tls_probe(let e) = effect {
            complete(.cancelAuthenticationChallenge, nil)
            emit(.tls_peer(EventTlsPeer(now_ms: 0, wall_time_ms: 0, effect_id: e.effect_id,
                generation: e.generation, origin: e.origin, spki_sha256: pin ?? "", system_trusted: trusted)))
            finish()
        } else if let error = TLSPolicy.failure(systemTrusted: trusted, observed: pin, expected: policy.pin) {
            failure = error
            complete(.cancelAuthenticationChallenge, nil)
        } else {
            // The only path permitting request bytes: system trust AND pin match.
            complete(.useCredential, URLCredential(trust: trust))
        }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard case .http_request(let e) = effect, let http = response as? HTTPURLResponse else {
            completionHandler(.cancel); fail(.tls, .certificate); return
        }
        self.response = http
        if let stream { stream.response(http); completionHandler(.allow); return }
        // Without ranges a video could only be downloaded whole: refuse, so nothing large is pulled
        // for a preview. The viewer still offers Download.
        if streamFile, http.statusCode == 200, e.headers.contains(where: { $0.name.lowercased() == "range" }), RangeAudio.isVideo(e.url) {
            completionHandler(.cancel); fail(.resource, .resource); return
        }
        if !streamFile && response.expectedContentLength > Int64(e.max_response_bytes) {
            completionHandler(.cancel); fail(.resource, .resource)
        } else { completionHandler(.allow) }
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !finished, case .http_request(let e) = effect else { return }
        if let stream { stream.data(data); return }
        if streamFile {
            guard let response, (200..<300).contains(response.statusCode) else { return }
            do {
                if spool == nil {
                    let url = FileManager.default.temporaryDirectory.appendingPathComponent("verde-download-" + UUID().uuidString)
                    guard FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.protectionKey: FileProtectionType.complete]) else { throw CocoaError(.fileWriteUnknown) }
                    spoolURL = url
                    spool = try FileHandle(forWritingTo: url)
                }
                try spool?.write(contentsOf: data)
                spoolSize += Int64(data.count)
            } catch { fail(.resource, .unavailable) }
            return
        }
        guard data.count <= Int(e.max_response_bytes) - body.count else { fail(.resource, .resource); return }
        body.append(data)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard !finished else { return }
        if let error { failure = failure ?? Self.map(error) }
        if let stream {
            stream.complete(failure == nil ? nil : NSError(domain: "VerdePreview", code: 1))
            finish(); return
        }
        switch effect {
        case .http_request(let e):
            if let fileIntent, failure == nil, let response, (200..<300).contains(response.statusCode) {
                let probe = e.headers.contains { $0.name.lowercased() == "range" && $0.value == "bytes=0-0" }
                let range = response.value(forHTTPHeaderField: "Content-Range") ?? ""
                let total = range.hasPrefix("bytes 0-0/") ? Int64(range.dropFirst("bytes 0-0/".count)) : nil
                if probe, response.statusCode == 206, response.value(forHTTPHeaderField: "Accept-Ranges")?.lowercased() == "bytes", let total {
                    let audio = RangeAudio(request: e, length: total, mime: response.mimeType ?? "audio/mpeg", validator: response.value(forHTTPHeaderField: "ETag") ?? response.value(forHTTPHeaderField: "Last-Modified"))
                    fileReceived(fileIntent, FileBytes(audio: audio, size: total, mime: response.mimeType))
                } else if let url = spoolURL {
                    try? spool?.close(); spool = nil; spoolURL = nil
                    fileReceived(fileIntent, FileBytes(url: url, size: spoolSize, mime: response.mimeType))
                } else {
                    let bytes = FileBytes(data: body, mime: response.mimeType)
                    bytes.previewAccess = PreviewAccess(request: e)
                    fileReceived(fileIntent, bytes)
                }
            }
            let headers = response?.allHeaderFields.map { Header(name: String(describing: $0.key), value: String(describing: $0.value)) } ?? []
            emit(.http_response(EventHttpResponse(now_ms: 0, wall_time_ms: 0,
                effect_id: e.effect_id, generation: e.generation,
                status: failure == nil ? response.map { UInt16($0.statusCode) } : nil,
                headers: failure == nil && fileIntent == nil ? headers : [], body_base64: failure == nil && fileIntent == nil ? body.base64EncodedString() : nil, error: failure)))
        case .tls_probe(let e):
            emit(.tls_peer(EventTlsPeer(now_ms: 0, wall_time_ms: 0, effect_id: e.effect_id,
                generation: e.generation, origin: e.origin, spki_sha256: "", system_trusted: false, error: failure)))
        case .ws_open:
            pool?.close()
            emitClosed(code: nil, clean: false, error: failure ?? TransportFailure(kind: .network, code: .unknown))
        default: break
        }
        finish()
    }
    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
        guard !finished, case .ws_open(let e) = effect else { return }
        guard let selected = `protocol`, e.protocols.contains(selected), selected == "verde.v1" else {
            fail(.network, .unknown); return
        }
        openedAt = ProcessInfo.processInfo.systemUptime
        CoreDiagnostics.socket(open: true, ageMilliseconds: 0, code: nil, clean: true)
        emit(.ws_open(EventWsOpen(now_ms: 0, wall_time_ms: 0, socket_id: e.effect_id,
            generation: e.generation, protocol: selected)))
        receive()
    }
    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                    didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        guard !finished else { return }
        emitClosed(code: UInt16(exactly: closeCode.rawValue), clean: true, error: nil)
        finish()
    }
    private func receive() {
        guard !finished, let socket = task as? URLSessionWebSocketTask else { return }
        socket.receive { result in
            self.queue.async {
                guard !self.finished, case .ws_open(let e) = self.effect else { return }
                switch result {
                case .success(.string(let text)) where text.utf8.count <= Int(e.max_message_bytes):
                    self.emit(.ws_message(EventWsMessage(now_ms: 0, wall_time_ms: 0,
                        socket_id: e.effect_id, generation: e.generation, text: text)))
                    self.receive()
                case .success: self.fail(.resource, .resource)
                case .failure(let error):
                    let mapped = Self.map(error)
                    self.fail(mapped.kind, mapped.code)
                }
            }
        }
    }
    func send(_ text: String) { pendingSends.append(text); sendNext() }
    private func sendNext() {
        guard !finished, !sending, !pendingSends.isEmpty, let socket = task as? URLSessionWebSocketTask else { return }
        sending = true
        socket.send(.string(pendingSends.removeFirst())) { error in
            self.queue.async {
                self.sending = false
                if let error { let mapped = Self.map(error); self.fail(mapped.kind, mapped.code) }
                else { self.sendNext() }
            }
        }
    }
    func ownsFile(_ id: String) -> Bool { fileIntent == id }
    func cancel() { fail(.cancelled, .cancelled) }
    func rejectTLS(_ failure: TransportFailure) { fail(failure.kind, failure.code) }
    func close(code: UInt16) {
        guard !finished else { return }
        (task as? URLSessionWebSocketTask)?.cancel(with: .init(rawValue: Int(code)) ?? .normalClosure, reason: nil)
        emitClosed(code: code, clean: true, error: nil)
        finish()
    }
    private func emitClosed(code: UInt16?, clean: Bool, error: TransportFailure?) {
        guard case .ws_open(let e) = effect else { return }
        CoreDiagnostics.socket(open: false, ageMilliseconds: Int((ProcessInfo.processInfo.systemUptime - (openedAt ?? ProcessInfo.processInfo.systemUptime)) * 1000), code: code, clean: clean)
        emit(.ws_closed(EventWsClosed(now_ms: 0, wall_time_ms: 0, socket_id: e.effect_id,
            generation: e.generation, code: code, clean: clean, error: error)))
    }
    private func fail(_ kind: TransportFailureKind, _ code: TransportFailureCode) {
        guard !finished else { return }
        // The first reason stays: our own refusal of a certificate must not turn into the error iOS,
        // the deadline or a cancellation reports after it.
        failure = failure ?? TransportFailure(kind: kind, code: code)
        // Complete locally even if Foundation never delivers another callback.
        if let session, let task { urlSession(session, task: task, didCompleteWithError: nil) }
        else {
            if let stream { stream.complete(NSError(domain: "VerdePreview", code: 1)); finish(); return }
            switch effect {
            case .http_request(let e):
                emit(.http_response(EventHttpResponse(now_ms: 0, wall_time_ms: 0, effect_id: e.effect_id,
                    generation: e.generation, status: nil, headers: [], body_base64: nil, error: failure)))
            case .ws_open: emitClosed(code: nil, clean: false, error: failure)
            case .tls_probe(let e):
                emit(.tls_peer(EventTlsPeer(now_ms: 0, wall_time_ms: 0, effect_id: e.effect_id,
                    generation: e.generation, origin: e.origin, spki_sha256: "", system_trusted: false, error: failure)))
            default: break
            }
            finish()
        }
    }
    private func finish() {
        try? spool?.close(); spool = nil
        if let url = spoolURL { try? FileManager.default.removeItem(at: url); spoolURL = nil }
        guard !finished else { return }
        finished = true
        deadline?.cancel(); deadline = nil
        if let task { connection?.detach(task) }
        task?.cancel()
        if connection == nil { session?.invalidateAndCancel() }
        connection = nil
        session = nil
        task = nil
        pendingSends.removeAll()
        body.removeAll()
        ended()
    }
    static func map(_ error: Error) -> TransportFailure {
        switch (error as NSError).code {
        case NSURLErrorCancelled: return TransportFailure(kind: .cancelled, code: .cancelled)
        case NSURLErrorTimedOut: return TransportFailure(kind: .timeout, code: .timeout)
        case NSURLErrorNotConnectedToInternet, NSURLErrorNetworkConnectionLost: return TransportFailure(kind: .network, code: .offline)
        case NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed: return TransportFailure(kind: .network, code: .dns)
        case NSURLErrorCannotConnectToHost: return TransportFailure(kind: .network, code: .refused)
        // iOS also reports this when a connection breaks during the handshake, before any certificate
        // was seen. A certificate verde refuses never gets here: `failure` already holds that refusal.
        case NSURLErrorSecureConnectionFailed: return TransportFailure(kind: .network, code: .reset)
        // `.tls` is final for the core (no retry), so only a certificate iOS judged belongs here.
        case NSURLErrorServerCertificateUntrusted, NSURLErrorServerCertificateHasBadDate,
             NSURLErrorServerCertificateHasUnknownRoot, NSURLErrorServerCertificateNotYetValid: return TransportFailure(kind: .tls, code: .certificate)
        default: return TransportFailure(kind: .network, code: .unknown)
        }
    }
}
