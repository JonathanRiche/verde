import XCTest
@testable import VerdeApp

/// iOS's background downloader as a script: the test decides what each transfer brings.
private final class FakeTransfers: SystemTransfers {
    weak var observer: SystemTransferObserver?
    var requests: [SystemTaskID: URLRequest] = [:]
    var resumed: [SystemTaskID] = []
    var cancelled: [SystemTaskID] = []
    var alive: Set<SystemTaskID> = []
    var forgotten: [String] = []
    private var next = 1

    func restore() {}
    func wake(_ identifier: String, completion: @escaping () -> Void) { completion() }
    func create(_ request: URLRequest, host: String, tls: Tls) throws -> SystemTaskID {
        let id = SystemTaskID(session: "fake", task: next)
        next += 1
        requests[id] = request
        alive.insert(id)
        return id
    }
    func resume(_ id: SystemTaskID) { resumed.append(id) }
    func cancel(_ id: SystemTaskID) { cancelled.append(id); alive.remove(id) }
    func running(host: String, _ done: @escaping (Set<SystemTaskID>) -> Void) { done(alive) }
    func forget(host: String) { forgotten.append(host); alive = [] }
}

/// Answers `app` requests from memory: a response, its chunks, then an end, an error or silence.
private final class ScriptedHost: URLProtocol {
    enum End { case complete, drop, silence }
    struct Reply {
        var status = 200
        var headers: [String: String] = [:]
        var chunks: [Data] = []
        var end = End.complete
    }
    private static let lock = NSLock()
    private static var script: [Reply] = []
    private static var seen: [URLRequest] = []
    static func play(_ replies: [Reply]) { lock.lock(); script = replies; seen = []; lock.unlock() }
    static var requests: [URLRequest] { lock.lock(); defer { lock.unlock() }; return seen }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lock.lock()
        Self.seen.append(request)
        let reply = Self.script.isEmpty ? nil : Self.script.removeFirst()
        Self.lock.unlock()
        guard let reply, let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: reply.headers) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost)); return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        for chunk in reply.chunks { client?.urlProtocol(self, didLoad: chunk) }
        switch reply.end {
        case .complete: client?.urlProtocolDidFinishLoading(self)
        case .drop: client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
        case .silence: break
        }
    }
    override func stopLoading() {}
}

/// One host's executor with its folder, and the test in the core's place.
private final class Rig {
    static let origin = "https://bridge.invalid"
    let root: URL
    let files: DownloadFiles
    let system = FakeTransfers()
    let downloads: Downloads
    let log = EventLog()
    let core = NSObject()
    var executor: DownloadExecutor { downloads.executor("host") }

    init(root: URL? = nil) {
        let folder = root ?? FileManager.default.temporaryDirectory.appendingPathComponent("verde-download-tests-" + UUID().uuidString, isDirectory: true)
        self.root = folder
        files = DownloadFiles(root: folder)
        downloads = Downloads(files: files, system: system, queue: DispatchQueue(label: "downloads.fixture")) {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [ScriptedHost.self]
            return config
        }
    }

    func add(_ id: String = "d1", transport: DownloadTransport = .system, created: Date = Date()) throws {
        try files.create("host", DownloadRecord(id: id, path: "/w/file.bin", transport: transport, created: created))
    }
    /// Runs everything queued so far.
    func flush() { downloads.queue.sync {} }
    func send(_ effect: Effect, from core: NSObject? = nil) {
        executor.execute(effect, owner: ObjectIdentifier(core ?? self.core)) { [log] in log.append($0) }
        flush()
    }
    func fetch(_ attempt: String, _ transport: DownloadTransport = .system, offset: Int64 = 0, attach: Bool = false,
               headers: [Header] = [], idle: UInt32 = 5000, url: String = Rig.origin + "/api/file?path=x", from core: NSObject? = nil) {
        send(.download_fetch(EffectDownloadFetch(effect_id: attempt, generation: "1", download_id: "d1", transport: transport, attach: attach,
            url: attach ? "" : url, headers: headers, offset: offset, end: nil, idle_timeout_ms: idle,
            tls: Tls(origin: Rig.origin, spki_sha256: String(repeating: "a", count: 64)))), from: core)
    }
    func write(_ attempt: String, offset: Int64 = 0, total: Int64, validator: String? = "\"v1\"") {
        send(.download_write(EffectDownloadWrite(effect_id: "w-" + attempt, generation: "1", request_id: attempt, download_id: "d1",
            offset: offset, truncate: true, total: total, validator: validator, progress_interval_ms: 0)))
    }
    func stop(_ attempt: String) { send(.download_stop(EffectDownloadStop(effect_id: "s-" + attempt, generation: "1", request_id: attempt))) }
    func delete() { send(.download_delete(EffectDownloadDelete(effect_id: "x", generation: "1", download_id: "d1"))) }

    func response(_ status: Int, _ headers: [String: String]) -> HTTPURLResponse {
        HTTPURLResponse(url: URL(string: Rig.origin + "/api/file")!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
    }
    func full(_ length: Int, tag: String = "\"v1\"") -> HTTPURLResponse { response(200, ["Content-Length": String(length), "ETag": tag]) }
    func part(_ first: Int, _ last: Int, of total: Int) -> HTTPURLResponse {
        response(206, ["Content-Length": String(last + 1 - first), "Content-Range": "bytes \(first)-\(last)/\(total)", "ETag": "\"v1\""])
    }
    /// iOS delivers a transfer's file, then its end.
    func deliver(_ task: SystemTaskID, _ body: Data, _ response: HTTPURLResponse) throws {
        let temporary = root.appendingPathComponent("ios-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try body.write(to: temporary)
        downloads.queue.sync {
            downloads.transfer(task, host: "host", finished: temporary, response: response)
            try? FileManager.default.removeItem(at: temporary)
            downloads.transfer(task, host: "host", ended: nil, response: response)
        }
    }
    func progress(_ task: SystemTaskID, _ received: Int64, _ response: HTTPURLResponse) {
        downloads.queue.sync { downloads.transfer(task, host: "host", received: received, response: response) }
    }
    func fail(_ task: SystemTaskID, _ failure: TransportFailure) {
        downloads.queue.sync { downloads.transfer(task, host: "host", ended: failure, response: nil) }
    }

    var saved: Data { files.part("host", "d1").flatMap { try? Data(contentsOf: $0) } ?? Data() }
    /// Everything of this download still on disk.
    var leftovers: [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("host").path)) ?? []).sorted()
    }
    var responses: [EventDownloadResponse] { log.all.compactMap { if case .download_response(let e) = $0 { return e }; return nil } }
    var positions: [Int64] { log.all.compactMap { if case .download_progress(let e) = $0 { return e.position }; return nil } }
    var ends: [EventDownloadDone] { log.all.compactMap { if case .download_done(let e) = $0 { return e }; return nil } }
}

@MainActor
final class DownloadTests: XCTestCase {
    private var rigs: [Rig] = []
    private func makeRig(root: URL? = nil) -> Rig {
        let rig = Rig(root: root)
        rigs.append(rig)
        return rig
    }
    override func tearDown() async throws {
        for rig in rigs { try? FileManager.default.removeItem(at: rig.root) }
        rigs = []
    }

    // MARK: verde's own connection

    func testDropMidBodyKeepsBytesAndTheNextAttemptContinues() async throws {
        let rig = makeRig()
        try rig.add(transport: .app)
        ScriptedHost.play([
            .init(headers: ["Content-Length": "6", "ETag": "\"v1\""], chunks: [Data("abc".utf8)], end: .drop),
            .init(status: 206, headers: ["Content-Length": "3", "Content-Range": "bytes 3-5/6", "ETag": "\"v1\""], chunks: [Data("def".utf8)]),
        ])
        rig.fetch("a", .app)
        try await waitUntil("response") { rig.responses.count == 1 }
        XCTAssertEqual(rig.saved, Data(), "nothing is written before the core allows it")
        rig.write("a", total: 6)
        try await waitUntil("drop") { rig.ends.count == 1 }
        XCTAssertEqual(rig.ends[0].error?.kind, .network)
        // URLSession may drop bytes it buffered when the connection fails; what is reported must be on disk.
        let kept = rig.ends[0].position
        XCTAssertEqual(Int64(rig.saved.count), kept)
        try Data("abc".utf8).write(to: XCTUnwrap(rig.files.part("host", "d1")))

        rig.fetch("b", .app, offset: 3, headers: [Header(name: "Range", value: "bytes=3-"), Header(name: "If-Range", value: "\"v1\"")])
        try await waitUntil("second response") { rig.responses.count == 2 }
        rig.write("b", offset: 3, total: 6)
        try await waitUntil("end") { rig.ends.count == 2 }
        XCTAssertNil(rig.ends[1].error)
        XCTAssertEqual(rig.ends[1].position, 6)
        XCTAssertEqual(rig.saved, Data("abcdef".utf8))
        XCTAssertEqual(ScriptedHost.requests.last?.value(forHTTPHeaderField: "Range"), "bytes=3-")
        XCTAssertEqual(rig.files.record("host", "d1")?.validator, "\"v1\"")
    }

    func testStallEndsAsTimeout() async throws {
        let rig = makeRig()
        try rig.add(transport: .app)
        ScriptedHost.play([.init(headers: ["Content-Length": "6"], chunks: [Data("abc".utf8)], end: .silence)])
        rig.fetch("a", .app, idle: 300)
        try await waitUntil("response") { rig.responses.count == 1 }
        rig.write("a", total: 6)
        try await waitUntil("timeout") { rig.ends.count == 1 }
        XCTAssertEqual(rig.ends[0].error?.kind, .timeout)
        XCTAssertEqual(rig.ends[0].position, Int64(rig.saved.count))
    }

    func testFullResponseToARangeRequestReplacesTheOldVersion() async throws {
        let rig = makeRig()
        try rig.add(transport: .app)
        try Data("old-old".utf8).write(to: XCTUnwrap(rig.files.part("host", "d1")))
        ScriptedHost.play([.init(headers: ["Content-Length": "3", "ETag": "\"v2\""], chunks: [Data("new".utf8)])])
        rig.fetch("a", .app, offset: 7)
        try await waitUntil("response") { rig.responses.count == 1 }
        rig.write("a", total: 3, validator: "\"v2\"")
        try await waitUntil("end") { rig.ends.count == 1 }
        XCTAssertEqual(rig.saved, Data("new".utf8))
        XCTAssertEqual(rig.files.record("host", "d1")?.validator, "\"v2\"")
    }

    func testRefusedStatusWritesNothing() async throws {
        let rig = makeRig()
        try rig.add(transport: .app)
        ScriptedHost.play([.init(status: 401, headers: ["Content-Length": "6"], chunks: [Data("denied".utf8)])])
        rig.fetch("a", .app)
        try await waitUntil("response") { rig.responses.count == 1 }
        XCTAssertEqual(rig.responses[0].status, 401)
        rig.stop("a")
        XCTAssertEqual(rig.ends.map { $0.error?.kind }, [.cancelled])
        XCTAssertEqual(rig.saved, Data())
    }

    func testCancelDeletesEverythingAndReportsNothing() async throws {
        let rig = makeRig()
        try rig.add(transport: .app)
        ScriptedHost.play([.init(headers: ["Content-Length": "6"], chunks: [Data("abc".utf8)], end: .silence)])
        rig.fetch("a", .app)
        try await waitUntil("response") { rig.responses.count == 1 }
        rig.write("a", total: 6)
        rig.delete()
        XCTAssertTrue(rig.ends.isEmpty)
        XCTAssertEqual(rig.leftovers, [])
    }

    func testRequestNeverLeavesThePinnedOrigin() throws {
        let rig = makeRig()
        try rig.add()
        rig.fetch("a", url: "https://elsewhere.invalid/api/file")
        XCTAssertEqual(rig.ends.map { $0.error?.kind }, [.tls])
        XCTAssertTrue(rig.system.requests.isEmpty)
    }

    // MARK: iOS's downloader

    func testSystemTransferReportsProgressAndJoinsAtTheEnd() throws {
        let rig = makeRig()
        try rig.add()
        rig.fetch("a", headers: [Header(name: "X-Pass", value: "p")])
        let task = try XCTUnwrap(rig.system.resumed.first)
        XCTAssertEqual(rig.system.requests[task]?.value(forHTTPHeaderField: "X-Pass"), "p")
        XCTAssertEqual(rig.files.record("host", "d1")?.tasks.map(\.id), [task])
        rig.progress(task, 2, rig.full(6))
        XCTAssertEqual(rig.responses.map(\.status), [200])
        rig.write("a", total: 6)
        rig.progress(task, 4, rig.full(6))
        XCTAssertEqual(rig.positions, [4])
        XCTAssertEqual(rig.saved, Data())
        try rig.deliver(task, Data("abcdef".utf8), rig.full(6))
        XCTAssertEqual(rig.ends.map(\.position), [6])
        XCTAssertNil(rig.ends[0].error)
        XCTAssertEqual(rig.saved, Data("abcdef".utf8))
        XCTAssertEqual(rig.leftovers, ["d1.json", "d1.part"])
        // The pass is a secret and never reaches the disk.
        let record = try String(contentsOf: rig.root.appendingPathComponent("host/d1.json"), encoding: .utf8)
        XCTAssertFalse(record.contains("X-Pass"))
        XCTAssertFalse(record.contains("bridge.invalid"))
    }

    func testFileIOSContinuedByItselfCountsOnlyWhenWhole() throws {
        for (body, whole) in [("abcdef", true), ("def", false)] {
            let rig = makeRig()
            try rig.add()
            rig.fetch("a")
            let task = try XCTUnwrap(rig.system.resumed.first)
            rig.progress(task, 2, rig.full(6))
            rig.write("a", total: 6)
            // iOS shows its own last range request; the file should hold all six bytes.
            try rig.deliver(task, Data(body.utf8), rig.part(3, 5, of: 6))
            XCTAssertEqual(rig.ends.count, 1)
            XCTAssertEqual(rig.ends[0].error == nil, whole)
            XCTAssertEqual(rig.ends[0].position, whole ? 6 : 0)
            XCTAssertEqual(rig.saved, whole ? Data("abcdef".utf8) : Data())
            XCTAssertEqual(rig.leftovers, ["d1.json", "d1.part"], "a damaged body is deleted")
        }
    }

    func testChangedVersionBehindIOSRetryIsThrownAway() throws {
        let rig = makeRig()
        try rig.add()
        rig.fetch("a")
        let task = try XCTUnwrap(rig.system.resumed.first)
        rig.progress(task, 2, rig.full(6))
        rig.write("a", total: 6)
        try rig.deliver(task, Data("ABCDEF".utf8), rig.full(6, tag: "\"v2\""))
        XCTAssertEqual(rig.ends.map { $0.error?.kind }, [.network])
        XCTAssertEqual(rig.saved, Data())
    }

    func testFailedTransferKeepsEarlierBytes() throws {
        let rig = makeRig()
        try rig.add()
        try Data("abc".utf8).write(to: XCTUnwrap(rig.files.part("host", "d1")))
        rig.fetch("a", offset: 3)
        let task = try XCTUnwrap(rig.system.resumed.first)
        rig.progress(task, 1, rig.part(3, 5, of: 6))
        rig.write("a", offset: 3, total: 6)
        rig.fail(task, TransportFailure(kind: .network, code: .reset))
        XCTAssertEqual(rig.ends.map(\.position), [3])
        XCTAssertEqual(rig.saved, Data("abc".utf8))
        XCTAssertEqual(rig.files.record("host", "d1")?.tasks.count, 0)
    }

    func testRelaunchAttachesToARunningTransfer() async throws {
        let before = makeRig()
        try before.add()
        before.fetch("a")
        let task = try XCTUnwrap(before.system.resumed.first)

        let after = makeRig(root: before.root)
        after.system.alive = [task, SystemTaskID(session: "fake", task: 99)]
        let restored = await after.executor.restore()
        XCTAssertEqual(restored.count, 1)
        XCTAssertEqual(restored[0].1?.attach, true)
        XCTAssertEqual(restored[0].1?.received, 0)
        XCTAssertEqual(after.system.cancelled, [SystemTaskID(session: "fake", task: 99)], "a transfer no download knows is ended")
        after.fetch("b", attach: true)
        XCTAssertTrue(after.system.requests.isEmpty)
        after.progress(task, 3, after.full(6))
        after.write("b", total: 6)
        try after.deliver(task, Data("abcdef".utf8), after.full(6))
        XCTAssertNil(try XCTUnwrap(after.ends.first).error)
        XCTAssertEqual(after.saved, Data("abcdef".utf8))
    }

    func testTransferThatFinishedWithoutACoreIsKeptForTheNextOne() async throws {
        let before = makeRig()
        try before.add()
        before.fetch("a")
        let task = try XCTUnwrap(before.system.resumed.first)

        // iOS relaunches verde, reports, and verde ends again before any core exists.
        let woken = makeRig(root: before.root)
        try woken.deliver(task, Data("abcdef".utf8), woken.full(6))
        XCTAssertTrue(woken.log.all.isEmpty)

        let opened = makeRig(root: before.root)
        let restored = await opened.executor.restore()
        XCTAssertEqual(restored.first?.1?.attach, true)
        opened.fetch("b", attach: true)
        XCTAssertEqual(opened.responses.map(\.status), [200])
        opened.write("b", total: 6)
        XCTAssertEqual(opened.ends.map(\.position), [6])
        XCTAssertEqual(opened.saved, Data("abcdef".utf8))
    }

    func testAttachToAVanishedTransferReportsCancelled() async throws {
        let before = makeRig()
        try before.add()
        before.fetch("a")
        let after = makeRig(root: before.root)
        let restored = await after.executor.restore()
        XCTAssertNil(try XCTUnwrap(restored.first).1, "nothing was saved and nothing runs")
        after.fetch("b", attach: true)
        XCTAssertEqual(after.ends.map { $0.error?.kind }, [.cancelled])
    }

    func testStoppedCoreLeavesIOSTransferRunning() throws {
        let rig = makeRig()
        try rig.add()
        rig.fetch("a")
        let task = try XCTUnwrap(rig.system.resumed.first)
        rig.executor.release(ObjectIdentifier(rig.core))
        rig.stop("a")
        XCTAssertTrue(rig.system.cancelled.isEmpty)
        try rig.deliver(task, Data("abcdef".utf8), rig.full(6))
        XCTAssertTrue(rig.log.all.isEmpty)
        rig.fetch("b", attach: true, from: NSObject())
        XCTAssertEqual(rig.responses.map(\.effect_id), ["b"])
    }

    func testStopKeepsBytesAndIgnoresLateReports() throws {
        let rig = makeRig()
        try rig.add()
        rig.fetch("a")
        let task = try XCTUnwrap(rig.system.resumed.first)
        rig.progress(task, 2, rig.full(6))
        rig.stop("a")
        XCTAssertEqual(rig.ends.map { $0.error?.kind }, [.cancelled])
        XCTAssertEqual(rig.system.cancelled, [task])
        try rig.deliver(task, Data("abcdef".utf8), rig.full(6))
        XCTAssertEqual(rig.ends.count, 1)
        XCTAssertEqual(rig.leftovers, ["d1.json"])
    }

    // MARK: Files

    func testForgottenHostAndOldDownloadsLeaveNothing() async throws {
        let rig = makeRig()
        try rig.add("old", created: Date().addingTimeInterval(-DownloadFiles.keep - 60))
        try rig.add("d1")
        try Data("x".utf8).write(to: rig.root.appendingPathComponent("host/orphan.part"))
        let restored = await rig.executor.restore()
        XCTAssertEqual(restored.map(\.0.id), ["d1"])
        XCTAssertEqual(rig.leftovers, ["d1.json"])
        rig.executor.forget()
        rig.flush()
        XCTAssertEqual(rig.system.forgotten, ["host"])
        XCTAssertEqual(rig.files.hosts(), [])
    }

    func testRecordNamesCannotLeaveTheFolder() {
        let rig = makeRig()
        for id in ["../x", "a/b", "", ".", "a.b"] { XCTAssertNil(rig.files.part("host", id), id) }
        XCTAssertNil(rig.files.part("../host", "d1"))
    }

    func testFilesAreWritableWhileThePhoneIsLocked() {
        XCTAssertEqual(DownloadFiles.protection, .completeUntilFirstUserAuthentication)
    }

    // MARK: Pinning in the background

    func testBackgroundSessionFailsClosedWithoutACheckedPin() throws {
        let queue = DispatchQueue(label: "background.fixture")
        let owner = BackgroundTransfers(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString), queue: queue)
        let url = try XCTUnwrap(URL(string: "https://bridge.invalid/api/file"))
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)
        var policy = BackgroundTransfers.Policy(host: "host", origin: "https://bridge.invalid", pin: "a")

        // An ordinary configuration: the test must not register a session with iOS.
        let session = PinnedBackgroundSession("fixture", policy: nil, owner: owner, configuration: .ephemeral)
        defer { session.session.invalidateAndCancel() }
        XCTAssertEqual(session.distrust(response)?.kind, .tls, "no saved pin")
        session.policy = policy
        XCTAssertEqual(session.distrust(response)?.kind, .tls, "the pin was never checked")
        policy.checked = true
        session.policy = policy
        XCTAssertNil(session.distrust(response))
        let other = try HTTPURLResponse(url: XCTUnwrap(URL(string: "https://elsewhere.invalid/x")), statusCode: 200, httpVersion: nil, headerFields: nil)
        XCTAssertEqual(session.distrust(other)?.kind, .tls, "a redirect to another server")

        // A challenge that isn't about this server's certificate gets nothing.
        let space = URLProtectionSpace(host: "bridge.invalid", port: 443, protocol: "https", realm: nil, authenticationMethod: NSURLAuthenticationMethodHTTPBasic)
        let challenge = URLAuthenticationChallenge(protectionSpace: space, proposedCredential: nil, previousFailureCount: 0,
                                                   failureResponse: nil, error: nil, sender: IgnoringSender())
        var answer: URLSession.AuthChallengeDisposition?
        session.urlSession(session.session, didReceive: challenge) { disposition, credential in
            answer = disposition
            XCTAssertNil(credential)
        }
        XCTAssertEqual(answer, .cancelAuthenticationChallenge)
    }

    // MARK: Screen

    private func item(_ state: DownloadState, waiting: DownloadWaiting? = nil, transport: DownloadTransport = .system,
                      resume: Bool = false, error: LocalError? = nil) -> Download {
        Download(download_id: "d1", path: "/w/a.bin", state: state, received: 12 * 1024 * 1024, total: 94 * 1024 * 1024,
                 transport: transport, waiting_for: waiting, can_resume: resume, error: error)
    }

    func testStatusSaysAmountReasonAndWhatRetryDoes() {
        XCTAssertEqual(downloadStatusText(item(.downloading)), "Downloading · 12 MB of 94 MB · 12%")
        XCTAssertEqual(downloadStatusText(item(.reconnecting, waiting: .network)), "Waiting for a network connection · 12 MB of 94 MB · 12%")
        XCTAssertEqual(downloadStatusText(item(.waiting, waiting: .app)), "Paused until verde is open · 12 MB of 94 MB · 12%")
        let lost = LocalError(domain: "download", code: "connection_lost", message: "The connection was lost.", retryable: true)
        let failed = item(.failed, resume: true, error: lost)
        XCTAssertEqual(downloadStatusText(failed), "The connection was lost.")
        XCTAssertEqual(downloadDetailText(failed), "12 MB of 94 MB · 12% is saved. Retry continues from there.")
        XCTAssertNil(downloadDetailText(item(.failed, error: lost)))
        XCTAssertNotNil(downloadDetailText(item(.downloading, transport: .app)))
        XCTAssertNil(downloadDetailText(item(.downloading)))
        XCTAssertEqual(downloadAmount(5, nil), "5 B")
    }

    func testNoticeOnlyWhenNobodyIsLookingAndWithoutANameUnderAppLock() {
        var notices: [DownloadNotice] = []
        let center = DownloadCenter(nil) { notices.append($0) }
        func show(_ state: DownloadState) { center.changed("host", DownloadsView(items: [item(state)])) }
        show(.downloading); show(.finished)
        XCTAssertEqual(notices.map(\.name), ["a.bin"])
        show(.finished)
        XCTAssertEqual(notices.count, 1)
        center.watch("host", "/w/a.bin")
        show(.downloading); show(.finished)
        XCTAssertEqual(notices.count, 1, "the open screen shows it")
        center.unwatch("host", "/w/a.bin")
        show(.downloading); show(.failed)
        XCTAssertEqual(notices.count, 2)
        XCTAssertFalse(notices[0].content(hidden: true).body.contains("a.bin"))
        XCTAssertEqual(DownloadTarget.parse(notices[0].content(hidden: false).userInfo), DownloadTarget(hostID: "host", downloadID: "d1"))
    }

    func testCurrentIgnoresCancelledAndOtherFiles() {
        XCTAssertNil(DownloadCenter.current(DownloadsView(items: [item(.cancelled)]), path: "/w/a.bin"))
        XCTAssertNil(DownloadCenter.current(DownloadsView(items: [item(.downloading)]), path: "/w/b.bin"))
        XCTAssertEqual(DownloadCenter.current(DownloadsView(items: [item(.downloading)]), path: "/w/a.bin")?.download_id, "d1")
    }
}

private final class IgnoringSender: NSObject, URLAuthenticationChallengeSender {
    func use(_ credential: URLCredential, for challenge: URLAuthenticationChallenge) {}
    func continueWithoutCredential(for challenge: URLAuthenticationChallenge) {}
    func cancel(_ challenge: URLAuthenticationChallenge) {}
}
