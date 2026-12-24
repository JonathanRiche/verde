import Foundation

/// Every download of the app: one queue, one folder, one background downloader. It exists before any
/// core does, because iOS reports finished transfers to a relaunched app at once.
final class Downloads: SystemTransferObserver, @unchecked Sendable {
    static let shared: Downloads? = DownloadFiles.live().map { files in
        let queue = DispatchQueue(label: "dev.verdeai.core.downloads", qos: .utility)
        return Downloads(files: files, system: BackgroundTransfers(root: files.root, queue: queue), queue: queue)
    }

    let files: DownloadFiles
    let system: SystemTransfers
    let queue: DispatchQueue
    private let configuration: () -> URLSessionConfiguration
    private let lock = NSLock()
    private var executors: [String: DownloadExecutor] = [:]

    init(files: DownloadFiles, system: SystemTransfers, queue: DispatchQueue,
         configuration: @escaping () -> URLSessionConfiguration = { SessionOperation.configuration() }) {
        self.files = files; self.system = system; self.queue = queue; self.configuration = configuration
        system.observer = self
    }

    func executor(_ host: String) -> DownloadExecutor {
        lock.lock(); defer { lock.unlock() }
        if let existing = executors[host] { return existing }
        let executor = DownloadExecutor(host: host, files: files, system: system, queue: queue, configuration: configuration)
        executors[host] = executor
        return executor
    }

    func transfer(_ id: SystemTaskID, host: String, received: Int64, response: HTTPURLResponse?) {
        executor(host).progressed(id, received: received, response: response)
    }
    func transfer(_ id: SystemTaskID, host: String, finished file: URL, response: HTTPURLResponse?) {
        executor(host).finished(id, file: file, response: response)
    }
    func transfer(_ id: SystemTaskID, host: String, ended failure: TransportFailure?, response: HTTPURLResponse?) {
        executor(host).ended(id, failure: failure, response: response)
    }
}

/// Carries out one host's download effects (core-api.md §13). It moves bytes and reports facts; whether
/// to resume, retry or give up is the core's decision alone. Everything runs on the downloads queue.
///
/// iOS's transfers outlive this object's attempts: when the core goes away, an attempt is only unbound,
/// and what its transfer brings is recorded until a new core attaches to it.
final class DownloadExecutor: @unchecked Sendable {
    /// One `system` attempt: a core's `effect_id` bound to a transfer of iOS.
    private final class Attempt {
        let effect: EffectDownloadFetch
        let owner: ObjectIdentifier
        let emit: (Event) -> Void
        let task: SystemTaskID
        /// The headers the core judged, to compare the finished transfer with.
        var reported: SystemTask.Result?
        var permission: EffectDownloadWrite?
        var progressAt: TimeInterval = 0
        init(_ effect: EffectDownloadFetch, _ owner: ObjectIdentifier, _ task: SystemTaskID, _ emit: @escaping (Event) -> Void) {
            self.effect = effect; self.owner = owner; self.task = task; self.emit = emit
        }
    }

    private let host: String
    private let files: DownloadFiles
    private let system: SystemTransfers
    private let queue: DispatchQueue
    private let configuration: () -> URLSessionConfiguration
    private var apps: [String: (owner: ObjectIdentifier, transfer: AppTransfer)] = [:]
    private var attempts: [String: Attempt] = [:]
    /// Which download each of iOS's transfers belongs to; read from the records once.
    private var known: [SystemTaskID: String]?
    /// Transfers whose bytes couldn't be kept.
    private var unsaved: Set<SystemTaskID> = []

    init(host: String, files: DownloadFiles, system: SystemTransfers, queue: DispatchQueue,
         configuration: @escaping () -> URLSessionConfiguration) {
        self.host = host; self.files = files; self.system = system; self.queue = queue; self.configuration = configuration
    }

    // MARK: Effects

    func execute(_ effect: Effect, owner: ObjectIdentifier, emit: @escaping (Event) -> Void) {
        queue.async {
            switch effect {
            case .download_fetch(let e): self.fetch(e, owner, emit)
            case .download_write(let e): self.write(e)
            case .download_stop(let e): self.stop(e.request_id)
            case .download_delete(let e): self.delete(e.download_id)
            default: break
            }
        }
    }

    private func fetch(_ effect: EffectDownloadFetch, _ owner: ObjectIdentifier, _ emit: @escaping (Event) -> Void) {
        // An attempt of a core that was replaced must not write next to this one.
        for old in apps.values where old.transfer.effect.download_id == effect.download_id { old.transfer.abandon() }
        guard files.record(host, effect.download_id) != nil else {
            return done(effect, emit, TransportFailure(kind: .resource, code: .unavailable))
        }
        if effect.transport == .app {
            let transfer = AppTransfer(effect: effect, host: host, files: files, queue: queue, configuration: configuration(), emit: emit) { [weak self] in
                self?.apps[effect.effect_id] = nil
            }
            apps[effect.effect_id] = (owner, transfer)
            transfer.start()
        } else if effect.attach {
            attach(effect, owner, emit)
        } else {
            create(effect, owner, emit)
        }
    }

    private func create(_ effect: EffectDownloadFetch, _ owner: ObjectIdentifier, _ emit: @escaping (Event) -> Void) {
        guard let request = AppTransfer.request(effect) else { return done(effect, emit, TransportFailure(kind: .tls, code: .certificate)) }
        // The same bytes are never fetched twice at once.
        for task in files.record(host, effect.download_id)?.tasks ?? [] where task.offset == effect.offset { discard(task, of: effect.download_id) }
        do {
            let id = try system.create(request, host: host, tls: effect.tls)
            do {
                // Saved before it starts, so that a relaunch knows whose bytes arrive.
                guard try files.update(host, effect.download_id, { $0.tasks.append(SystemTask(id: id, offset: effect.offset, end: effect.end)) }) else {
                    throw CocoaError(.fileNoSuchFile)
                }
            } catch { system.cancel(id); throw error }
            remember(id, effect.download_id)
            attempts[effect.effect_id] = Attempt(effect, owner, id, emit)
            system.resume(id)
        } catch { done(effect, emit, TransportFailure(kind: .resource, code: .unavailable)) }
    }

    private func attach(_ effect: EffectDownloadFetch, _ owner: ObjectIdentifier, _ emit: @escaping (Event) -> Void) {
        guard let task = files.record(host, effect.download_id)?.tasks.first(where: { $0.offset == effect.offset }) else {
            return done(effect, emit, TransportFailure(kind: .cancelled, code: .cancelled))
        }
        let attempt = Attempt(effect, owner, task.id, emit)
        attempts[effect.effect_id] = attempt
        if let result = task.result { settle(attempt, result) }
    }

    private func write(_ permission: EffectDownloadWrite) {
        if let app = apps[permission.request_id] { return app.transfer.write(permission) }
        guard let attempt = attempts[permission.request_id], attempt.permission == nil else { return }
        do {
            // Cuts the file and names its new version now: if the transfer fails later, bytes of the
            // old version must not be taken for the new one.
            try files.open(host, permission).close()
        } catch {
            return end(attempt, error is DownloadFiles.Gap ? TransportFailure(kind: .network, code: .unknown) : TransportFailure(kind: .resource, code: .unavailable))
        }
        attempt.permission = permission
        if let result = task(of: attempt)?.result { settle(attempt, result) }
    }

    private func stop(_ id: String) {
        if let app = apps[id] { return app.transfer.stop() }
        if let attempt = attempts[id] { end(attempt, TransportFailure(kind: .cancelled, code: .cancelled)) }
    }

    private func delete(_ download: String) {
        for app in apps.values where app.transfer.effect.download_id == download { app.transfer.abandon() }
        attempts = attempts.filter { $0.value.effect.download_id != download }
        for task in files.record(host, download)?.tasks ?? [] { discard(task, of: download) }
        files.delete(host, download)
    }

    /// `owner`'s core is gone. Its own connections end; iOS's transfers go on without it.
    func release(_ owner: ObjectIdentifier) {
        queue.async {
            for app in self.apps.values where app.owner == owner { app.transfer.abandon() }
            self.attempts = self.attempts.filter { $0.value.owner != owner }
        }
    }

    /// The host is gone or no longer trusted: nothing of it stays on the phone.
    func forget() {
        queue.async {
            for app in self.apps.values { app.transfer.abandon() }
            self.attempts = [:]
            self.known = [:]
            self.unsaved = []
            self.system.forget(host: self.host)
            self.files.deleteAll(self.host)
        }
    }

    // MARK: Relaunch

    /// Saved downloads with what the core needs to continue each. Ends transfers no download wants and
    /// deletes downloads nobody came back to.
    func restore(now: Date = Date()) async -> [(DownloadRecord, DownloadResume?)] {
        await withCheckedContinuation { continuation in
            queue.async {
                self.system.running(host: self.host) { running in
                    continuation.resume(returning: self.restore(running, now: now))
                }
            }
        }
    }

    private func restore(_ running: Set<SystemTaskID>, now: Date) -> [(DownloadRecord, DownloadResume?)] {
        var wanted: Set<SystemTaskID> = []
        var restored: [(DownloadRecord, DownloadResume?)] = []
        for saved in files.records(host) {
            let length = files.length(host, saved.id)
            var record = saved
            record.tasks = saved.tasks.filter { $0.offset <= length && (running.contains($0.id) || $0.result != nil) }
            // The core follows one transfer per download.
            if record.tasks.count > 1 { record.tasks.removeFirst(record.tasks.count - 1) }
            for task in saved.tasks where !record.tasks.contains(where: { $0.id == task.id }) { discard(task, of: saved.id) }
            if record.tasks.isEmpty, now.timeIntervalSince(record.created) > DownloadFiles.keep {
                files.delete(host, record.id); continue
            }
            for task in record.tasks { remember(task.id, record.id); wanted.insert(task.id) }
            let task = record.tasks.first
            let resume = task == nil && length == 0 ? nil
                : DownloadResume(received: task?.offset ?? length, total: record.total, validator: record.validator, attach: task != nil)
            restored.append((record, resume))
        }
        for id in running.subtracting(wanted) { system.cancel(id) }
        return restored
    }

    // MARK: iOS's transfers

    private func remember(_ id: SystemTaskID, _ download: String) {
        _ = self.download(of: id)
        known?[id] = download
    }

    private func download(of id: SystemTaskID) -> String? {
        if known == nil {
            var all: [SystemTaskID: String] = [:]
            for record in files.records(host) { for task in record.tasks { all[task.id] = record.id } }
            known = all
        }
        return known?[id]
    }

    private func task(of attempt: Attempt) -> SystemTask? {
        files.record(host, attempt.effect.download_id)?.tasks.first { $0.id == attempt.task }
    }

    /// Ends a transfer and drops its bytes. Later reports about it find no download.
    private func discard(_ task: SystemTask, of download: String) {
        system.cancel(task.id)
        known?[task.id] = nil
        unsaved.remove(task.id)
        files.dropBody(host, download, offset: task.offset)
        _ = try? files.update(host, download) { $0.tasks.removeAll { $0.id == task.id } }
    }

    func progressed(_ id: SystemTaskID, received: Int64, response: HTTPURLResponse?) {
        guard download(of: id) != nil, let attempt = attempts.values.first(where: { $0.task == id }) else { return }
        if attempt.reported == nil, let response {
            let result = SystemTask.Result(response)
            // Not the answer to verde's own request, but to one with which iOS continued it: only the
            // finished file can show whether it is whole.
            guard result.answers(offset: attempt.effect.offset) else { return }
            report(attempt, result)
        }
        guard let permission = attempt.permission else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard now - attempt.progressAt >= Double(permission.progress_interval_ms) / 1000 else { return }
        attempt.progressAt = now
        attempt.emit(.download_progress(EventDownloadProgress(now_ms: 0, wall_time_ms: 0, effect_id: attempt.effect.effect_id,
                                                              position: permission.offset + received)))
    }

    /// The file has to be moved before this returns.
    func finished(_ id: SystemTaskID, file: URL, response: HTTPURLResponse?) {
        guard let download = download(of: id), let response, response.statusCode == 200 || response.statusCode == 206,
              let task = files.record(host, download)?.tasks.first(where: { $0.id == id }) else { return }
        do { try files.adopt(host, download, offset: task.offset, from: file) } catch { unsaved.insert(id) }
    }

    func ended(_ id: SystemTaskID, failure: TransportFailure?, response: HTTPURLResponse?) {
        guard let download = download(of: id), let task = files.record(host, download)?.tasks.first(where: { $0.id == id }) else { return }
        var result = SystemTask.Result(response)
        result.failure = failure
        if unsaved.remove(id) != nil { result.failure = TransportFailure(kind: .resource, code: .unavailable) }
        else if failure == nil, response == nil { result.failure = TransportFailure(kind: .network, code: .unknown) }
        else if failure == nil, result.isFile {
            if let whole = result.whole(from: task.offset, length: files.bodyLength(host, download, offset: task.offset)) { result = whole }
            else { result.failure = TransportFailure(kind: .network, code: .unknown) }
        }
        if result.failure != nil { files.dropBody(host, download, offset: task.offset) }
        // Saved before anything is reported: a relaunch continues from here.
        _ = try? files.update(host, download) { record in
            if let index = record.tasks.firstIndex(where: { $0.id == id }) { record.tasks[index].result = result }
        }
        if let attempt = attempts.values.first(where: { $0.task == id }) { settle(attempt, result) }
    }

    private func report(_ attempt: Attempt, _ result: SystemTask.Result) {
        guard let status = result.status else { return }
        attempt.reported = result
        attempt.emit(.download_response(EventDownloadResponse(now_ms: 0, wall_time_ms: 0, effect_id: attempt.effect.effect_id,
                                                              status: status, headers: result.headers)))
    }

    /// The transfer is over: report what the core hasn't heard, and join the bytes once it allows that.
    private func settle(_ attempt: Attempt, _ result: SystemTask.Result) {
        if let failure = result.failure { return end(attempt, failure) }
        guard let reported = attempt.reported else { return report(attempt, result) }
        // Refused or not judged yet: `download_write` or `download_stop` is on its way.
        guard let permission = attempt.permission else { return }
        guard result.agrees(with: reported), let offset = task(of: attempt)?.offset else {
            return end(attempt, TransportFailure(kind: .network, code: .unknown))
        }
        do {
            try files.join(host, permission, bodyAt: offset)
            end(attempt, nil)
        } catch { end(attempt, TransportFailure(kind: .resource, code: .unavailable)) }
    }

    private func end(_ attempt: Attempt, _ failure: TransportFailure?) {
        attempts[attempt.effect.effect_id] = nil
        if let task = task(of: attempt) { discard(task, of: attempt.effect.download_id) }
        done(attempt.effect, attempt.emit, failure)
    }

    private func done(_ effect: EffectDownloadFetch, _ emit: (Event) -> Void, _ failure: TransportFailure?) {
        emit(.download_done(EventDownloadDone(now_ms: 0, wall_time_ms: 0, effect_id: effect.effect_id,
                                              position: files.length(host, effect.download_id), error: failure)))
    }
}

/// Judges whether a finished transfer's file is what its response promised.
///
/// iOS retries a broken background transfer by itself and may continue it with a range request of its
/// own. The response it then shows is that last one, while the file holds all parts. Such a file is
/// accepted only if every length adds up; otherwise it is thrown away and the core asks again.
extension SystemTask.Result {
    init(_ response: HTTPURLResponse?) {
        self.init(status: response.map { UInt16(clamping: $0.statusCode) }, headers: response.map(downloadHeaders) ?? [])
    }

    /// The response carries bytes of the file, not an error page.
    var isFile: Bool { status == 200 || status == 206 }

    func header(_ name: String) -> String? {
        headers.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value.trimmingCharacters(in: .whitespaces)
    }

    /// `bytes first-last/total`.
    private var range: (first: Int64, last: Int64, total: Int64)? {
        guard let value = header("Content-Range"), value.hasPrefix("bytes ") else { return nil }
        let numbers = value.dropFirst(6).split(whereSeparator: { $0 == "-" || $0 == "/" }).map { Int64($0) }
        guard numbers.count == 3, let first = numbers[0], let last = numbers[1], let total = numbers[2],
              first >= 0, last >= first, total > last else { return nil }
        return (first, last, total)
    }

    /// Whether a request for the file from `offset` on gets such a response.
    func answers(offset: Int64) -> Bool { status != 206 || (offset > 0 && range?.first == offset) }

    /// This response as the answer to the transfer's own request, which began at `offset`; nil when
    /// `length` bytes can't be exactly that.
    func whole(from offset: Int64, length: Int64?) -> SystemTask.Result? {
        guard let length else { return nil }
        if status == 200 {
            // Without a length there is nothing to check; the core refuses such a response itself.
            guard let promised = header("Content-Length").flatMap({ Int64($0) }) else { return self }
            return promised == length ? self : nil
        }
        guard let range, range.first >= offset, range.last + 1 - offset == length else { return nil }
        if range.first == offset, offset > 0 { return self }
        // iOS continued by itself: name the whole span instead of its last part.
        var result = self
        result.headers.removeAll { ["content-range", "content-length"].contains($0.name.lowercased()) }
        result.headers.append(Header(name: "Content-Length", value: String(length)))
        if offset > 0 {
            result.headers.append(Header(name: "Content-Range", value: "bytes \(offset)-\(range.last)/\(range.total)"))
        } else {
            // Only a complete file answers a request without a range.
            guard range.last + 1 == range.total else { return nil }
            result.status = 200
        }
        return result
    }

    /// Whether this is still the response the core accepted: same span, size and version.
    func agrees(with reported: SystemTask.Result) -> Bool {
        status == reported.status && ["Content-Range", "Content-Length", "ETag", "Last-Modified"].allSatisfy { header($0) == reported.header($0) }
    }
}
