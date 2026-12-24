import Foundation

/// Every download of the app: one queue, one folder, one background downloader. It exists before any
/// core does, because iOS reports finished transfers to a relaunched app at once.
final class Downloads: SystemTransferObserver, @unchecked Sendable {
    static let shared: Downloads? = DownloadFiles.live().map { files in
        let queue = DispatchQueue(label: "dev.verdeai.core.downloads", qos: .utility)
        return Downloads(files: files, system: BackgroundTransfers(root: files.root, queue: queue), queue: queue, finishedAlone: { host, record in
            DownloadNotice.post(DownloadNotice(hostID: host, downloadID: record.id, name: (record.path as NSString).lastPathComponent, failure: nil))
        })
    }

    let files: DownloadFiles
    let system: SystemTransfers
    let queue: DispatchQueue
    private let configuration: () -> URLSessionConfiguration
    private let finishedAlone: (String, DownloadRecord) -> Void
    private let lock = NSLock()
    private var executors: [String: DownloadExecutor] = [:]

    /// `finishedAlone`: a download became complete while no core ran (see `DownloadExecutor`).
    init(files: DownloadFiles, system: SystemTransfers, queue: DispatchQueue,
         configuration: @escaping () -> URLSessionConfiguration = { SessionOperation.configuration() },
         finishedAlone: @escaping (String, DownloadRecord) -> Void) {
        self.files = files; self.system = system; self.queue = queue
        self.configuration = configuration; self.finishedAlone = finishedAlone
        system.observer = self
    }

    func executor(_ host: String) -> DownloadExecutor {
        lock.lock(); defer { lock.unlock() }
        if let existing = executors[host] { return existing }
        let executor = DownloadExecutor(host: host, files: files, system: system, queue: queue,
                                        configuration: configuration, finishedAlone: finishedAlone)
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
/// An `app` download is one stream. A `system` download is cut into slices, each a transfer of iOS.
/// Those outlive this object's attempts: when the core goes away an attempt is only unbound, and what
/// its transfer brings is recorded until a new core attaches to it.
///
/// One thing happens without a core. iOS may relaunch verde in the background just to report slices, and
/// hosts load only with verde's window. Until this process has a core for the host, a slice that is
/// exactly what the record asked for is saved at once, so that the user hears when the file is complete.
/// Anything else waits for the core.
final class DownloadExecutor: @unchecked Sendable {
    /// One `system` attempt: a core's `effect_id` bound to a transfer of iOS.
    private final class Attempt {
        let effect: EffectDownloadFetch
        let owner: ObjectIdentifier
        let emit: (Event) -> Void
        let task: SystemTaskID
        /// The response the core judged, to compare the finished transfer with.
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
    private let finishedAlone: (String, DownloadRecord) -> Void
    private var apps: [String: (owner: ObjectIdentifier, transfer: AppTransfer)] = [:]
    private var attempts: [String: Attempt] = [:]
    /// Which download each of iOS's transfers belongs to; read from the records once.
    private var known: [SystemTaskID: String]?
    /// Transfers whose bytes couldn't be kept.
    private var unsaved: Set<SystemTaskID> = []
    /// This process has had a core for the host; from then on it judges every response.
    private var hasCore = false

    init(host: String, files: DownloadFiles, system: SystemTransfers, queue: DispatchQueue,
         configuration: @escaping () -> URLSessionConfiguration, finishedAlone: @escaping (String, DownloadRecord) -> Void) {
        self.host = host; self.files = files; self.system = system; self.queue = queue
        self.configuration = configuration; self.finishedAlone = finishedAlone
    }

    // MARK: Effects

    func execute(_ effect: Effect, owner: ObjectIdentifier, emit: @escaping (Event) -> Void) {
        queue.async {
            self.hasCore = true
            switch effect {
            case .download_fetch(let e): self.fetch(e, owner, emit)
            case .download_write(let e): self.write(e)
            case .download_stop(let e): self.stop(e.request_id)
            case .download_delete(let e): self.delete(e.download_id, keepsRecord: e.restart)
            default: break
            }
        }
    }

    private func fetch(_ effect: EffectDownloadFetch, _ owner: ObjectIdentifier, _ emit: @escaping (Event) -> Void) {
        // An attempt of a core that was replaced must not write next to this one.
        for old in apps.values where old.transfer.effect.download_id == effect.download_id { old.transfer.abandon() }
        unbind { $0.download_id == effect.download_id && $0.offset == effect.offset }
        guard let record = files.record(host, effect.download_id) else {
            return done(effect, emit, TransportFailure(kind: .resource, code: .unavailable))
        }
        if record.transport != effect.transport {
            _ = try? files.update(host, record.id) { $0.transport = effect.transport }
        }
        if effect.transport == .app {
            let transfer = AppTransfer(effect: effect, host: host, files: files, queue: queue, configuration: configuration(), emit: emit) { [weak self] in
                self?.apps[effect.effect_id] = nil
            }
            apps[effect.effect_id] = (owner, transfer)
            transfer.start()
        } else if effect.attach {
            attach(effect, record, owner, emit)
        } else {
            create(effect, record, owner, emit)
        }
    }

    private func create(_ effect: EffectDownloadFetch, _ record: DownloadRecord, _ owner: ObjectIdentifier, _ emit: @escaping (Event) -> Void) {
        guard let request = AppTransfer.request(effect) else { return done(effect, emit, TransportFailure(kind: .tls, code: .certificate)) }
        guard let end = effect.end, let total = effect.total, let validator = effect.validator else {
            return done(effect, emit, TransportFailure(kind: .network, code: .unknown))
        }
        if record.validator != nil || !record.saved.isEmpty, record.total != total || record.validator != validator {
            // Slices of another version must never count for this one, nor their bytes stay behind it.
            for task in record.tasks { discard(task, of: record.id) }
            files.reset(host, record.id)
        }
        // The same slice is never fetched twice at once.
        for task in record.tasks where task.offset == effect.offset { discard(task, of: record.id) }
        do {
            let id = try system.create(request, host: host, tls: effect.tls)
            do {
                // Saved before it starts, so that a relaunch knows whose bytes arrive.
                let saved = try files.update(host, record.id) {
                    $0.total = total
                    $0.validator = validator
                    // In case iOS counts its tasks from the start again after a relaunch.
                    $0.tasks.removeAll { $0.id == id }
                    $0.tasks.append(SystemTask(id: id, offset: effect.offset, end: end))
                }
                guard saved else { throw CocoaError(.fileNoSuchFile) }
            } catch { system.cancel(id); throw error }
            remember(id, record.id)
            attempts[effect.effect_id] = Attempt(effect, owner, id, emit)
            system.resume(id)
            DownloadLog.created(id, start: effect.offset, end: end)
        } catch {
            let transient = error is SystemTransferRefusal
            done(effect, emit, transient ? TransportFailure(kind: .network, code: .unknown) : TransportFailure(kind: .resource, code: .unavailable))
        }
    }

    private func attach(_ effect: EffectDownloadFetch, _ record: DownloadRecord, _ owner: ObjectIdentifier, _ emit: @escaping (Event) -> Void) {
        guard let task = record.tasks.first(where: { $0.offset == effect.offset && $0.end == effect.end }), downloadID(of: task.id) == record.id else {
            return done(effect, emit, TransportFailure(kind: .cancelled, code: .cancelled))
        }
        let attempt = Attempt(effect, owner, task.id, emit)
        attempts[effect.effect_id] = attempt
        if let result = task.result { settle(attempt, result) }
    }

    private func write(_ permission: EffectDownloadWrite) {
        if let app = apps[permission.request_id] { return app.transfer.write(permission) }
        guard let attempt = attempts[permission.request_id], attempt.permission == nil else { return }
        attempt.permission = permission
        if let result = savedTask(of: attempt)?.result { settle(attempt, result) }
    }

    private func stop(_ id: String) {
        if let app = apps[id] { return app.transfer.stop() }
        if let attempt = attempts[id] { fail(attempt, TransportFailure(kind: .cancelled, code: .cancelled)) }
    }

    private func delete(_ download: String, keepsRecord: Bool) {
        for app in apps.values where app.transfer.effect.download_id == download { app.transfer.abandon() }
        unbind { $0.download_id == download }
        for task in files.record(host, download)?.tasks ?? [] { discard(task, of: download) }
        if keepsRecord { files.reset(host, download) } else { files.delete(host, download) }
    }

    /// Lets go of attempts without a report; their transfers go on.
    private func unbind(_ matching: (EffectDownloadFetch) -> Bool) {
        attempts = attempts.filter { !matching($0.value.effect) }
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
    ///
    /// iOS may already have dropped a finished transfer from its list while the report about it is still
    /// on its way. If a slice seems lost, this waits once for `patience` and looks again.
    func restore(now: Date = Date(), patience: TimeInterval = 2) async -> [(DownloadRecord, DownloadResume?)] {
        await withCheckedContinuation { continuation in
            queue.async {
                self.hasCore = true
                self.system.running(host: self.host) { running in
                    let lost = self.files.records(self.host).contains { record in record.tasks.contains { !self.isAlive($0, running) } }
                    guard lost, patience > 0 else { return continuation.resume(returning: self.restore(running, now: now)) }
                    self.queue.asyncAfter(deadline: .now() + patience) {
                        self.system.running(host: self.host) { continuation.resume(returning: self.restore($0, now: now)) }
                    }
                }
            }
        }
    }

    /// iOS has it, its result waits here, or this process started it after `running` was listed.
    private func isAlive(_ task: SystemTask, _ running: Set<SystemTaskID>) -> Bool {
        task.result != nil || running.contains(task.id) || attempts.values.contains { $0.task == task.id }
    }

    private func restore(_ running: Set<SystemTaskID>, now: Date) -> [(DownloadRecord, DownloadResume?)] {
        var wanted: Set<SystemTaskID> = []
        var restored: [(DownloadRecord, DownloadResume?)] = []
        for saved in files.records(host, now: now) {
            var record = saved
            record.tasks = saved.tasks.filter { saved.transport == .system && isAlive($0, running) }
            for task in saved.tasks where !record.tasks.contains(where: { $0.id == task.id }) { discard(task, of: saved.id) }
            if record.tasks.isEmpty, now.timeIntervalSince(record.created) > DownloadFiles.keep {
                files.delete(host, record.id); continue
            }
            for task in record.tasks {
                remember(task.id, record.id)
                wanted.insert(task.id)
                // Does nothing, unless verde ended between creating the transfer and starting it.
                if task.result == nil { system.resume(task.id) }
            }
            restored.append((record, resume(record)))
        }
        for id in running.subtracting(wanted) { system.cancel(id) }
        return restored
    }

    /// What the core continues from, or nil to start over.
    private func resume(_ record: DownloadRecord) -> DownloadResume? {
        if record.transport == .app {
            let length = files.length(host, record.id)
            return length == 0 ? nil : DownloadResume(received: length, total: record.total, validator: record.validator)
        }
        if record.saved.isEmpty && record.tasks.isEmpty {
            // Bytes of a slice that was never recorded as saved.
            files.reset(host, record.id)
            return nil
        }
        return DownloadResume(total: record.total, validator: record.validator, saved: record.saved, attached: record.tasks.map(\.span))
    }

    // MARK: iOS's transfers

    private func remember(_ id: SystemTaskID, _ download: String) {
        _ = downloadID(of: id)
        known?[id] = download
    }

    private func downloadID(of id: SystemTaskID) -> String? {
        if known == nil {
            var all: [SystemTaskID: String] = [:]
            for record in files.records(host) { for task in record.tasks { all[task.id] = record.id } }
            known = all
        }
        return known?[id]
    }

    private func savedTask(of attempt: Attempt) -> SystemTask? {
        files.record(host, attempt.effect.download_id)?.tasks.first { $0.id == attempt.task && $0.offset == attempt.effect.offset }
    }

    /// Ends a transfer and drops its bytes. Later reports about it find no download.
    private func discard(_ task: SystemTask, of download: String) {
        system.cancel(task.id)
        known?[task.id] = nil
        unsaved.remove(task.id)
        files.dropBody(host, download, offset: task.offset)
        _ = try? files.update(host, download) { $0.tasks.removeAll { $0.id == task.id } }
    }

    /// Joins a finished slice. A crash in between can lose it, but never claims one that isn't there.
    private func keep(_ task: SystemTask, of download: String) throws {
        try files.join(host, download, task)
        let saved = try files.update(host, download) {
            $0.saved.removeAll { $0.start == task.offset }
            $0.saved.append(task.span)
            $0.tasks.removeAll { $0.id == task.id }
        }
        guard saved else { throw CocoaError(.fileNoSuchFile) }
        known?[task.id] = nil
        files.dropBody(host, download, offset: task.offset)
    }

    func progressed(_ id: SystemTaskID, received: Int64, response: HTTPURLResponse?) {
        guard downloadID(of: id) != nil, let attempt = attempts.values.first(where: { $0.task == id }) else { return }
        if attempt.reported == nil, let response { report(attempt, SystemTask.Result(response)) }
        guard let permission = attempt.permission else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard now - attempt.progressAt >= Double(permission.progress_interval_ms) / 1000 else { return }
        attempt.progressAt = now
        attempt.emit(.download_progress(EventDownloadProgress(now_ms: 0, wall_time_ms: 0, effect_id: attempt.effect.effect_id,
                                                              position: attempt.effect.offset + received)))
    }

    /// The file has to be moved before this returns.
    func finished(_ id: SystemTaskID, file: URL, response: HTTPURLResponse?) {
        guard response?.statusCode == 200, let download = downloadID(of: id),
              let task = files.record(host, download)?.tasks.first(where: { $0.id == id }) else { return }
        do { try files.adopt(host, download, offset: task.offset, from: file) } catch { unsaved.insert(id) }
    }

    func ended(_ id: SystemTaskID, failure: TransportFailure?, response: HTTPURLResponse?) {
        guard let download = downloadID(of: id), let task = files.record(host, download)?.tasks.first(where: { $0.id == id }) else { return }
        var result = SystemTask.Result(response)
        result.failure = failure
        if unsaved.remove(id) != nil { result.failure = TransportFailure(kind: .resource, code: .unavailable) }
        else if failure == nil, response == nil { result.failure = TransportFailure(kind: .network, code: .unknown) }
        // Saved before anything is reported: a relaunch, or `download_write`, continues from here.
        let recorded = (try? files.update(host, download) { record in
            if let index = record.tasks.firstIndex(where: { $0.id == id }) { record.tasks[index].result = result }
        }) == true
        if !recorded { result.failure = TransportFailure(kind: .resource, code: .unavailable) }
        if result.failure != nil { files.dropBody(host, download, offset: task.offset) }
        if let attempt = attempts.values.first(where: { $0.task == id }) { settle(attempt, result) }
        else if !recorded { discard(task, of: download) }
        else if !hasCore { joinAlone(download) }
    }

    private func report(_ attempt: Attempt, _ result: SystemTask.Result) {
        guard let status = result.status else { return }
        attempt.reported = result
        attempt.emit(.download_response(EventDownloadResponse(now_ms: 0, wall_time_ms: 0, effect_id: attempt.effect.effect_id,
                                                              status: status, headers: result.headers)))
    }

    /// The transfer is over: report what the core hasn't heard, and join the slice once it allows that.
    private func settle(_ attempt: Attempt, _ result: SystemTask.Result) {
        if let failure = result.failure { return fail(attempt, failure) }
        guard let reported = attempt.reported else { return report(attempt, result) }
        // Refused or not judged yet: `download_write` or `download_stop` is on its way.
        guard attempt.permission != nil else { return }
        // iOS may repeat a broken transfer by itself. What it ends with must still be the response the core
        // accepted, and the file exactly as long as the slice; otherwise the bytes are thrown away.
        guard let task = savedTask(of: attempt), result.agrees(with: reported),
              files.bodyLength(host, attempt.effect.download_id, offset: task.offset) == task.end - task.offset else {
            return fail(attempt, TransportFailure(kind: .network, code: .unknown))
        }
        do { try keep(task, of: attempt.effect.download_id) }
        catch { return fail(attempt, TransportFailure(kind: .resource, code: .unavailable)) }
        attempts[attempt.effect.effect_id] = nil
        done(attempt.effect, attempt.emit, nil)
    }

    private func joinAlone(_ download: String) {
        for task in files.record(host, download)?.tasks ?? [] {
            guard let record = files.record(host, download), let result = task.result, result.isSlice(task, of: record) else { continue }
            // If this fails, the core finds the result and decides.
            try? keep(task, of: download)
        }
        if let record = files.record(host, download), record.isWhole { finishedAlone(host, record) }
    }

    private func fail(_ attempt: Attempt, _ failure: TransportFailure) {
        attempts[attempt.effect.effect_id] = nil
        if let task = savedTask(of: attempt) { discard(task, of: attempt.effect.download_id) }
        done(attempt.effect, attempt.emit, failure)
    }

    private func done(_ effect: EffectDownloadFetch, _ emit: (Event) -> Void, _ failure: TransportFailure?) {
        let position: Int64
        if effect.transport == .app { position = files.length(host, effect.download_id) }
        else { position = failure == nil ? effect.end ?? effect.offset : effect.offset }
        emit(.download_done(EventDownloadDone(now_ms: 0, wall_time_ms: 0, effect_id: effect.effect_id, position: position, error: failure)))
    }
}

extension SystemTask.Result {
    init(_ response: HTTPURLResponse?) {
        self.init(status: response.map { UInt16(clamping: $0.statusCode) }, headers: response.map(downloadHeaders) ?? [])
    }

    func header(_ name: String) -> String? {
        headers.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value.trimmingCharacters(in: .whitespaces)
    }

    /// Whether this is still the response the core accepted: same slice, size and version.
    func agrees(with reported: SystemTask.Result) -> Bool {
        status == reported.status && ["Content-Length", "X-Verde-Slice", "X-Verde-File-ETag"].allSatisfy { header($0) == reported.header($0) }
    }

    /// Whether this is a complete answer for exactly `task`, of the version `record` names: what the core
    /// checks before it allows a write. Only for slices that arrive while no core runs.
    func isSlice(_ task: SystemTask, of record: DownloadRecord) -> Bool {
        guard failure == nil, status == 200, let total = record.total, let validator = record.validator else { return false }
        return header("X-Verde-Slice") == "\(task.offset)-\(task.end)/\(total)" && header("X-Verde-File-ETag") == validator
            && header("Content-Length") == String(task.end - task.offset)
            && (header("Content-Encoding") ?? "identity").lowercased() == "identity"
    }
}
