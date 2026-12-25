import CryptoKit
import Foundation
import OSLog

/// Names one transfer across launches: iOS numbers tasks per background session.
struct SystemTaskID: Codable, Hashable {
    var session: String
    var task: Int
}

/// Why no transfer was created; another attempt may do better.
enum SystemTransferRefusal: Error {
    /// The host's previous session is still closing.
    case closing
    /// The request holds the access token, which iOS would keep for as long as the transfer waits.
    case accessToken
}

/// iOS's background downloader, as the executor uses it. Tests replace it.
protocol SystemTransfers: AnyObject {
    var observer: SystemTransferObserver? { get set }
    /// Reconnects to the transfers of earlier launches. Call at every launch, before it returns.
    func restore()
    /// `handleEventsForBackgroundURLSession`. `completion` runs on the main queue, once.
    func wake(_ identifier: String, completion: @escaping () -> Void)
    /// Creates a transfer without starting it, so that its ID can be saved first.
    func create(_ request: URLRequest, host: String, tls: Tls) throws -> SystemTaskID
    func resume(_ id: SystemTaskID)
    func cancel(_ id: SystemTaskID)
    /// The transfers iOS still has for a host, from any earlier launch.
    func running(host: String, _ done: @escaping (Set<SystemTaskID>) -> Void)
    /// The host is gone or has another key: ends everything that trusts it.
    func forget(host: String)
}

/// What a transfer reports, on the downloads queue. Reports of a relaunched app arrive before any core exists.
protocol SystemTransferObserver: AnyObject {
    func transfer(_ id: SystemTaskID, host: String, received: Int64, response: HTTPURLResponse?)
    /// `file` is deleted by iOS when this returns.
    func transfer(_ id: SystemTaskID, host: String, finished file: URL, response: HTTPURLResponse?)
    func transfer(_ id: SystemTaskID, host: String, ended failure: TransportFailure?, response: HTTPURLResponse?)
}

/// Which transfer was which, to compare with a gateway's or proxy's log. Numbers and error codes only: never
/// a URL, file name, host, header or error text.
///
///     xcrun simctl spawn booted log stream --style compact \
///         --predicate 'subsystem == "dev.verdeai.app" AND category == "downloads"'
enum DownloadLog {
    private static let logger = Logger(subsystem: "dev.verdeai.app", category: "downloads")

    static func created(_ id: SystemTaskID, start: Int64, end: Int64) {
        let line = createdLine(id, start: start, end: end)
        logger.notice("\(line, privacy: .public)")
    }
    static func ended(_ id: SystemTaskID, received: Int64, status: Int?, error: Error?) {
        let line = endedLine(id, received: received, status: status, error: error)
        logger.notice("\(line, privacy: .public)")
    }

    static func createdLine(_ id: SystemTaskID, start: Int64, end: Int64) -> String {
        "slice created \(name(id)) range=\(start)-\(end)"
    }
    static func endedLine(_ id: SystemTaskID, received: Int64, status: Int?, error: Error?) -> String {
        var line = "slice ended \(name(id)) received=\(received) status=\(status ?? 0)"
        guard let error = error as NSError? else { return line + " error=none" }
        line += " error=\(error.domain) \(error.code)"
        // CFNetwork's own code, such as -2104 for a request that waited too long.
        if let below = error.userInfo["_kCFStreamErrorCodeKey"] as? Int { line += " below=\(below)" }
        return line
    }
    /// A session's name is a digest; its end is enough to tell two apart.
    private static func name(_ id: SystemTaskID) -> String { "session=\(id.session.suffix(8)) task=\(id.task)" }
}

/// Background URLSessions, one per host, address and TLS pin.
///
/// The transfer runs in iOS's own process, but each new TLS connection still asks this app's delegate
/// whether to trust the server; iOS resumes or relaunches verde for that. The pin therefore has to be
/// on disk, readable while locked, before any host is loaded. Without it every challenge is refused.
///
/// A connection that iOS reuses brings no new challenge, so bytes count only once this session's pin
/// was really checked (`checked`); otherwise the file is thrown away as a TLS failure.
///
/// Background sessions always follow redirects and never ask. The delegate refuses any other TLS server,
/// and a response from another origin is thrown away. It can't stop a redirect to plain HTTP that App
/// Transport Security allows; see docs/files-security.md.
final class BackgroundTransfers: SystemTransfers, @unchecked Sendable {
    struct Policy: Codable, Equatable {
        var host: String
        var origin: String
        var pin: String
        /// This session has seen the pinned key at least once.
        var checked = false
    }

    /// A wish, which nothing may rely on. iOS has opened three connections in spite of it, and over
    /// HTTP/2, which Tailscale's HTTPS addresses offer, it may ask for every slice at once, in any order.
    /// That is safe: each slice has its own place in the file, and the gateway decides which one it sends.
    static let connections = 1

    /// How long a transfer may receive nothing: another wish. A slice waits for the ones before it, so more
    /// is better, up to the hour its pass is valid. But iOS may drop a waiting request much sooner; the
    /// simulator does after about 65 seconds. It then sent the request again by itself, under the same
    /// task number, and verde heard nothing of it. Should iOS end the task with `NSURLErrorTimedOut`
    /// instead, the core asks for the slice again and doesn't hold it against the download
    /// (core-api.md §13).
    static let silence: TimeInterval = 65 * 60

    let queue: DispatchQueue
    weak var observer: SystemTransferObserver?
    private let folder: URL
    private var sessions: [String: PinnedBackgroundSession] = [:]
    /// Forgotten sessions until iOS has let go of them: two of one identifier must never exist.
    private var closing: [String: PinnedBackgroundSession] = [:]
    /// iOS's "you may suspend me again" callbacks, by session.
    private var wakeups: [String: () -> Void] = [:]
    private let configuration: (String) -> URLSessionConfiguration
    private let settling: TimeInterval

    /// `settling`: how long a live core gets after iOS's last report to accept bytes and ask for more.
    init(root: URL, queue: DispatchQueue, settling: TimeInterval = 2,
         configuration: @escaping (String) -> URLSessionConfiguration = { BackgroundTransfers.configuration($0) }) {
        folder = root.appendingPathComponent(".sessions", isDirectory: true)
        self.queue = queue; self.settling = settling; self.configuration = configuration
    }

    static func identifier(host: String, tls: Tls) -> String {
        let digest = SHA256.hash(data: Data([host, tls.origin, tls.spki_sha256].joined(separator: "\n").utf8))
        return "dev.verdeai.app.downloads." + digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    static func configuration(_ identifier: String) -> URLSessionConfiguration {
        let config = URLSessionConfiguration.background(withIdentifier: identifier)
        config.sessionSendsLaunchEvents = true
        // The user is waiting for this file; without this iOS may hold it for Wi-Fi and power.
        config.isDiscretionary = false
        config.httpMaximumConnectionsPerHost = connections
        config.timeoutIntervalForRequest = silence
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return config
    }

    // MARK: Policies

    private func file(_ identifier: String) -> URL { folder.appendingPathComponent(identifier + ".json", isDirectory: false) }

    fileprivate func save(_ policy: Policy, _ identifier: String) throws {
        try DownloadFiles.prepare(folder.deletingLastPathComponent())
        try DownloadFiles.prepare(folder)
        try JSONEncoder().encode(policy).write(to: file(identifier), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    private func saved(_ identifier: String) -> Policy? {
        guard let data = try? Data(contentsOf: file(identifier)), let policy = try? JSONDecoder().decode(Policy.self, from: data),
              Self.identifier(host: policy.host, tls: Tls(origin: policy.origin, spki_sha256: policy.pin)) == identifier else { return nil }
        return policy
    }

    // MARK: Launch

    func restore() {
        queue.async {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: self.folder.path)) ?? []
            for name in names where name.hasSuffix(".json") { _ = self.session(String(name.dropLast(5))) }
        }
    }

    func wake(_ identifier: String, completion: @escaping () -> Void) {
        queue.async {
            self.release(identifier)
            self.wakeups[identifier] = completion
            // A session of a host that was just removed has nothing to say.
            guard self.session(identifier) != nil else { return self.release(identifier) }
            // Never hold the app awake if iOS has nothing to report after all.
            self.queue.asyncAfter(deadline: .now() + 20) { self.release(identifier) }
        }
    }

    /// Every event was delivered.
    fileprivate func drained(_ identifier: String) {
        queue.asyncAfter(deadline: .now() + settling) { self.release(identifier) }
    }

    fileprivate func closed(_ session: PinnedBackgroundSession) {
        if closing[session.identifier] === session { closing[session.identifier] = nil }
        if sessions[session.identifier] === session { sessions[session.identifier] = nil }
    }

    private func release(_ identifier: String) {
        guard let completion = wakeups.removeValue(forKey: identifier) else { return }
        DispatchQueue.main.async(execute: completion)
    }

    /// The live session, or nil while an earlier one of this name still closes. Used on `queue`.
    func session(_ identifier: String) -> PinnedBackgroundSession? {
        if let existing = sessions[identifier] { return existing }
        guard closing[identifier] == nil else { return nil }
        let session = PinnedBackgroundSession(identifier, policy: saved(identifier), owner: self, configuration: configuration(identifier))
        sessions[identifier] = session
        return session
    }

    // MARK: SystemTransfers

    func create(_ request: URLRequest, host: String, tls: Tls) throws -> SystemTaskID {
        guard request.value(forHTTPHeaderField: "Authorization") == nil else { throw SystemTransferRefusal.accessToken }
        let identifier = Self.identifier(host: host, tls: tls)
        guard let session = session(identifier) else { throw SystemTransferRefusal.closing }
        if session.policy == nil {
            // Saved before the first byte can move: a relaunch must be able to check the same pin.
            let policy = saved(identifier) ?? Policy(host: host, origin: tls.origin, pin: tls.spki_sha256)
            try save(policy, identifier)
            session.policy = policy
        }
        let task = session.session.downloadTask(with: request)
        session.add(task)
        return SystemTaskID(session: identifier, task: task.taskIdentifier)
    }

    func resume(_ id: SystemTaskID) { sessions[id.session]?.tasks[id.task]?.resume() }

    func cancel(_ id: SystemTaskID) {
        guard let session = sessions[id.session] else { return }
        if let task = session.tasks.removeValue(forKey: id.task) { task.cancel(); return }
        session.session.getAllTasks { tasks in tasks.first { $0.taskIdentifier == id.task }?.cancel() }
    }

    func running(host: String, _ done: @escaping (Set<SystemTaskID>) -> Void) {
        let mine = sessions.filter { $0.value.policy?.host == host }
        guard !mine.isEmpty else { done([]); return }
        let count = Count(mine.count)
        for (identifier, session) in mine {
            session.session.getAllTasks { [queue] tasks in
                queue.async {
                    // Also one that has just ended: its last report may still be on the way.
                    for task in tasks where task.state != .canceling {
                        session.tasks[task.taskIdentifier] = task
                        count.found.insert(SystemTaskID(session: identifier, task: task.taskIdentifier))
                    }
                    count.left -= 1
                    if count.left == 0 { done(count.found) }
                }
            }
        }
    }

    /// Collects the sessions' answers on the downloads queue.
    private final class Count: @unchecked Sendable {
        var left: Int
        var found: Set<SystemTaskID> = []
        init(_ left: Int) { self.left = left }
    }

    func forget(host: String) {
        for (identifier, session) in sessions where session.policy?.host == host {
            // From here on it trusts nobody and its reports count for nothing.
            session.policy = nil
            try? FileManager.default.removeItem(at: file(identifier))
            sessions[identifier] = nil
            closing[identifier] = session
            session.session.invalidateAndCancel()
            release(identifier)
        }
    }
}

/// URLSession keeps its delegate; `forget` breaks that by invalidating the session.
final class PinnedBackgroundSession: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    let identifier: String
    var policy: BackgroundTransfers.Policy?
    fileprivate(set) var tasks: [Int: URLSessionTask] = [:]
    private weak var owner: BackgroundTransfers?
    private(set) var session: URLSession!
    /// Set by a refused challenge until a good one: explains the tasks it ends. iOS doesn't say which
    /// those are, so it holds for every task there was at the time.
    private var rejection: TransportFailure? { didSet { newer = [] } }
    /// Tasks created after that refusal. What ends them has its own cause.
    private var newer: Set<Int> = []
    private var refused: [Int: TransportFailure] = [:]

    init(_ identifier: String, policy: BackgroundTransfers.Policy?, owner: BackgroundTransfers, configuration: URLSessionConfiguration) {
        self.identifier = identifier; self.policy = policy; self.owner = owner
        super.init()
        let delegates = OperationQueue()
        delegates.maxConcurrentOperationCount = 1
        delegates.underlyingQueue = owner.queue
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: delegates)
    }

    fileprivate func add(_ task: URLSessionTask) {
        tasks[task.taskIdentifier] = task
        if rejection != nil { newer.insert(task.taskIdentifier) }
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard var policy else {
            rejection = TransportFailure(kind: .tls, code: .certificate)
            completionHandler(.cancelAuthenticationChallenge, nil); return
        }
        switch TLSPolicy.answer(challenge, origin: policy.origin, pin: policy.pin) {
        case .failure(let refusal):
            rejection = refusal.failure
            completionHandler(.cancelAuthenticationChallenge, nil)
        case .success(let credential):
            rejection = nil
            if !policy.checked {
                policy.checked = true
                self.policy = policy
                try? owner?.save(policy, identifier)
            }
            completionHandler(.useCredential, credential)
        }
    }

    /// Why a response can't be trusted, or nil.
    func distrust(_ response: URLResponse?) -> TransportFailure? {
        guard let policy, policy.checked else { return TransportFailure(kind: .tls, code: .certificate) }
        guard let url = response?.url, TLSPolicy.endpoint(url.absoluteString, origin: policy.origin, websocket: false) != nil else {
            return TransportFailure(kind: .tls, code: .hostname)
        }
        return nil
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard let policy, distrust(downloadTask.response) == nil else { return }
        owner?.observer?.transfer(id(downloadTask), host: policy.host, received: totalBytesWritten, response: downloadTask.response as? HTTPURLResponse)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let policy else { return }
        if let failure = distrust(downloadTask.response) { refused[downloadTask.taskIdentifier] = failure; return }
        owner?.observer?.transfer(id(downloadTask), host: policy.host, finished: location, response: downloadTask.response as? HTTPURLResponse)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        DownloadLog.ended(id(task), received: task.countOfBytesReceived, status: (task.response as? HTTPURLResponse)?.statusCode, error: error)
        tasks[task.taskIdentifier] = nil
        let isNewer = newer.remove(task.taskIdentifier) != nil
        let refusal = refused.removeValue(forKey: task.taskIdentifier)
        guard let policy else { return }
        let failure = refusal ?? error.map { isNewer ? downloadFailure($0) : explain($0) }
        owner?.observer?.transfer(id(task), host: policy.host, ended: failure, response: failure?.kind == .tls ? nil : task.response as? HTTPURLResponse)
    }

    /// A refused challenge ends its tasks as "cancelled"; any other error has its own cause.
    private func explain(_ error: Error) -> TransportFailure {
        let code = (error as NSError).code
        if let rejection, [NSURLErrorCancelled, NSURLErrorUserCancelledAuthentication, NSURLErrorSecureConnectionFailed].contains(code) { return rejection }
        return downloadFailure(error)
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) { owner?.drained(identifier) }

    func urlSession(_ session: URLSession, didBecomeInvalidWithError error: Error?) { owner?.closed(self) }

    private func id(_ task: URLSessionTask) -> SystemTaskID { SystemTaskID(session: identifier, task: task.taskIdentifier) }
}
