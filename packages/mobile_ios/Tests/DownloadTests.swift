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
    /// `held`: silent until the test drops the connection.
    enum End { case complete, held }
    struct Reply {
        var status = 200
        /// A type of its own, so that URLSession doesn't hold back bytes to guess one.
        var headers: [String: String] = [:]
        var chunks: [Data] = []
        var end = End.complete
    }
    private static let lock = NSLock()
    private static var script: [Reply] = []
    private static var seen: [URLRequest] = []
    private static var waiting: ScriptedHost?
    private var thread: Thread?
    static func play(_ replies: [Reply]) { lock.lock(); script = replies; seen = []; lock.unlock() }
    /// Breaks the connection held open last, on the thread URLSession gave it.
    static func drop() {
        lock.lock(); let held = waiting; waiting = nil; lock.unlock()
        guard let held, let thread = held.thread else { return XCTFail("nothing is held open") }
        held.perform(#selector(ScriptedHost.breakOff), on: thread, with: nil, waitUntilDone: false)
    }
    @objc private func breakOff() { client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost)) }
    static var requests: [URLRequest] { lock.lock(); defer { lock.unlock() }; return seen }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lock.lock()
        Self.seen.append(request)
        let reply = Self.script.isEmpty ? nil : Self.script.removeFirst()
        Self.lock.unlock()
        guard let reply, let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: reply.headers.merging(["Content-Type": "application/octet-stream"]) { sent, _ in sent }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost)); return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        for chunk in reply.chunks { client?.urlProtocol(self, didLoad: chunk) }
        switch reply.end {
        case .complete: client?.urlProtocolDidFinishLoading(self)
        case .held: thread = Thread.current; Self.lock.lock(); Self.waiting = self; Self.lock.unlock()
        }
    }
    override func stopLoading() { Self.lock.lock(); if Self.waiting === self { Self.waiting = nil }; Self.lock.unlock() }
}

/// One host's executor with its folder, and the test in the core's place.
private final class Rig {
    static let origin = "https://bridge.invalid"
    static let tag = "\"v1\""
    let root: URL
    let files: DownloadFiles
    let system = FakeTransfers()
    let downloads: Downloads
    let log = EventLog()
    /// Downloads completed while no core ran.
    private(set) var alone: [String] = []
    let core = NSObject()
    var executor: DownloadExecutor { downloads.executor("host") }

    init(root: URL? = nil) {
        let folder = root ?? FileManager.default.temporaryDirectory.appendingPathComponent("verde-download-tests-" + UUID().uuidString, isDirectory: true)
        self.root = folder
        files = DownloadFiles(root: folder)
        var report: (String) -> Void = { _ in }
        downloads = Downloads(files: files, system: system, queue: DispatchQueue(label: "downloads.fixture"), configuration: {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [ScriptedHost.self]
            return config
        }, finishedAlone: { _, record in report(record.id) })
        report = { [weak self] in self?.alone.append($0) }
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
    /// The rest of the file over verde's own connection.
    func fetch(_ attempt: String, offset: Int64 = 0, headers: [Header] = [], idle: UInt32 = 5000) {
        send(.download_fetch(EffectDownloadFetch(effect_id: attempt, generation: "1", download_id: "d1", transport: .app, attach: false,
            url: Rig.origin + "/api/file?path=x", headers: headers, offset: offset, end: nil, total: nil, validator: nil, idle_timeout_ms: idle,
            tls: Tls(origin: Rig.origin, spki_sha256: String(repeating: "a", count: 64)))))
    }
    /// One slice of the six-byte file "abcdef"; returns iOS's transfer.
    @discardableResult
    func slice(_ attempt: String, _ start: Int64, _ end: Int64, attach: Bool = false, tag: String = Rig.tag,
               url: String = Rig.origin + "/api/file?path=x", idle: UInt32 = 5000, from core: NSObject? = nil) -> SystemTaskID? {
        let before = system.resumed.count
        send(.download_fetch(EffectDownloadFetch(effect_id: attempt, generation: "1", download_id: "d1", transport: .system, attach: attach,
            url: attach ? "" : url, headers: attach ? [] : [Header(name: "X-Verde-File-Pass", value: "secret-pass")],
            offset: start, end: end, total: 6, validator: tag, idle_timeout_ms: idle,
            tls: Tls(origin: Rig.origin, spki_sha256: String(repeating: "a", count: 64)))), from: core)
        return system.resumed.count > before ? system.resumed.last : nil
    }
    func write(_ attempt: String, offset: Int64 = 0, total: Int64 = 6, validator: String? = Rig.tag, truncate: Bool = false) {
        send(.download_write(EffectDownloadWrite(effect_id: "w-" + attempt, generation: "1", request_id: attempt, download_id: "d1",
            offset: offset, truncate: truncate, total: total, validator: validator, progress_interval_ms: 0)))
    }
    func stop(_ attempt: String) { send(.download_stop(EffectDownloadStop(effect_id: "s-" + attempt, generation: "1", request_id: attempt))) }
    func delete(restart: Bool) { send(.download_delete(EffectDownloadDelete(effect_id: "x", generation: "1", download_id: "d1", restart: restart))) }

    func response(_ status: Int, _ headers: [String: String]) -> HTTPURLResponse {
        HTTPURLResponse(url: URL(string: Rig.origin + "/api/file")!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
    }
    /// The gateway's answer for one slice.
    func answer(_ start: Int, _ end: Int, tag: String = Rig.tag) -> HTTPURLResponse {
        response(200, ["Content-Length": String(end - start), "X-Verde-Slice": "\(start)-\(end)/6", "X-Verde-File-ETag": tag, "Set-Cookie": "no=1"])
    }
    /// iOS delivers a transfer's file, then its end.
    func deliver(_ task: SystemTaskID, _ body: String, _ response: HTTPURLResponse) throws {
        let temporary = root.appendingPathComponent("ios-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data(body.utf8).write(to: temporary)
        downloads.queue.sync {
            downloads.transfer(task, host: "host", finished: temporary, response: response)
            try? FileManager.default.removeItem(at: temporary)
            downloads.transfer(task, host: "host", ended: nil, response: response)
        }
        system.alive.remove(task)
    }
    func progress(_ task: SystemTaskID, _ received: Int64, _ response: HTTPURLResponse) {
        downloads.queue.sync { downloads.transfer(task, host: "host", received: received, response: response) }
    }
    func fail(_ task: SystemTaskID, _ failure: TransportFailure) {
        downloads.queue.sync { downloads.transfer(task, host: "host", ended: failure, response: nil) }
    }

    var record: DownloadRecord? { files.record("host", "d1") }
    /// First bytes of the slices the record calls saved.
    var savedSlices: [Int64] { record?.saved.map(\.start) ?? [] }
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
            .init(headers: ["Content-Length": "6", "ETag": "\"v1\""], chunks: [Data("abc".utf8)], end: .held),
            .init(status: 206, headers: ["Content-Length": "3", "Content-Range": "bytes 3-5/6", "ETag": "\"v1\""], chunks: [Data("def".utf8)]),
        ])
        rig.fetch("a")
        try await waitUntil("response") { rig.responses.count == 1 }
        XCTAssertEqual(rig.saved, Data(), "nothing is written before the core allows it")
        rig.write("a", truncate: true)
        try await waitUntil("three bytes on disk") { rig.saved.count == 3 }
        ScriptedHost.drop()
        try await waitUntil("drop") { rig.ends.count == 1 }
        XCTAssertEqual(rig.ends[0].error?.kind, .network)
        XCTAssertEqual(rig.ends[0].position, 3)
        XCTAssertEqual(rig.saved, Data("abc".utf8))

        rig.fetch("b", offset: 3, headers: [Header(name: "Range", value: "bytes=3-"), Header(name: "If-Range", value: "\"v1\"")])
        try await waitUntil("second response") { rig.responses.count == 2 }
        rig.write("b", offset: 3, truncate: true)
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
        ScriptedHost.play([.init(headers: ["Content-Length": "6"], chunks: [Data("abc".utf8)], end: .held)])
        rig.fetch("a", idle: 2000)
        try await waitUntil("response") { rig.responses.count == 1 }
        rig.write("a", truncate: true)
        try await waitUntil("timeout", timeout: 10) { rig.ends.count == 1 }
        XCTAssertEqual(rig.ends[0].error?.kind, .timeout)
        XCTAssertEqual(rig.ends[0].position, Int64(rig.saved.count))
    }

    func testFullResponseToARangeRequestReplacesTheOldVersion() async throws {
        let rig = makeRig()
        try rig.add(transport: .app)
        try Data("old-old".utf8).write(to: XCTUnwrap(rig.files.part("host", "d1")))
        ScriptedHost.play([.init(headers: ["Content-Length": "3", "ETag": "\"v2\""], chunks: [Data("new".utf8)])])
        rig.fetch("a", offset: 7)
        try await waitUntil("response") { rig.responses.count == 1 }
        rig.write("a", total: 3, validator: "\"v2\"", truncate: true)
        try await waitUntil("end") { rig.ends.count == 1 }
        XCTAssertEqual(rig.saved, Data("new".utf8))
        XCTAssertEqual(rig.files.record("host", "d1")?.validator, "\"v2\"")
    }

    func testRefusedStatusWritesNothing() async throws {
        let rig = makeRig()
        try rig.add(transport: .app)
        ScriptedHost.play([.init(status: 401, headers: ["Content-Length": "6"], chunks: [Data("denied".utf8)])])
        rig.fetch("a")
        try await waitUntil("response") { rig.responses.count == 1 }
        XCTAssertEqual(rig.responses[0].status, 401)
        rig.stop("a")
        XCTAssertEqual(rig.ends.map { $0.error?.kind }, [.cancelled])
        XCTAssertEqual(rig.saved, Data())
    }

    func testCancelDeletesEverythingAndReportsNothing() async throws {
        let rig = makeRig()
        try rig.add(transport: .app)
        ScriptedHost.play([.init(headers: ["Content-Length": "6"], chunks: [Data("abc".utf8)], end: .held)])
        rig.fetch("a")
        try await waitUntil("response") { rig.responses.count == 1 }
        rig.write("a", truncate: true)
        rig.delete(restart: false)
        XCTAssertTrue(rig.ends.isEmpty)
        XCTAssertEqual(rig.leftovers, [])
    }

    func testAFullPhoneIsNotALostConnection() {
        let full = NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))
        XCTAssertEqual(downloadFailure(full).kind, .resource)
        XCTAssertEqual(downloadFailure(NSError(domain: NSURLErrorDomain, code: NSURLErrorUnknown, userInfo: [NSUnderlyingErrorKey: full])).kind, .resource)
        XCTAssertEqual(downloadFailure(NSError(domain: NSPOSIXErrorDomain, code: Int(ECONNRESET))).kind, .network)
        XCTAssertEqual(downloadFailure(URLError(.networkConnectionLost)).kind, .network)
    }

    // MARK: iOS's downloader

    func testSlicesJoinInAnyOrder() throws {
        let rig = makeRig()
        try rig.add()
        let first = try XCTUnwrap(rig.slice("a", 0, 3)), last = try XCTUnwrap(rig.slice("b", 3, 6))
        XCTAssertEqual(rig.record?.tasks.map(\.offset), [0, 3])
        XCTAssertEqual(rig.record?.total, 6)
        XCTAssertEqual(rig.record?.validator, Rig.tag)

        rig.progress(last, 1, rig.answer(3, 6))
        XCTAssertEqual(rig.responses.map(\.effect_id), ["b"])
        rig.write("b", offset: 3)
        rig.progress(last, 2, rig.answer(3, 6))
        XCTAssertEqual(rig.positions, [5], "a place in the file, not in the slice")
        XCTAssertEqual(rig.saved, Data())
        try rig.deliver(last, "def", rig.answer(3, 6))
        XCTAssertEqual(rig.ends.map(\.position), [6])
        XCTAssertEqual(rig.savedSlices, [3])
        XCTAssertEqual(rig.saved, Data([0, 0, 0]) + Data("def".utf8))

        try rig.deliver(first, "abc", rig.answer(0, 3))
        XCTAssertEqual(rig.responses.map(\.effect_id), ["b", "a"])
        rig.write("a")
        XCTAssertEqual(rig.ends.map(\.position), [6, 3])
        XCTAssertTrue(rig.ends.allSatisfy { $0.error == nil })
        XCTAssertEqual(rig.saved, Data("abcdef".utf8))
        XCTAssertEqual(rig.record?.isWhole, true)
        XCTAssertEqual(rig.record?.tasks.count, 0)
        XCTAssertEqual(rig.leftovers, ["d1.json", "d1.part"])
        XCTAssertEqual(rig.alone, [], "the core says when it is finished")
    }

    func testSliceWaitingForItsTurnIsNeitherStalledNorFailed() async throws {
        let rig = makeRig()
        try rig.add()
        let first = try XCTUnwrap(rig.slice("a", 0, 3, idle: 50)), waiting = try XCTUnwrap(rig.slice("b", 3, 6, idle: 50))
        rig.progress(first, 1, rig.answer(0, 3))
        rig.write("a")
        // Far past the core's limit for a live connection.
        try await Task.sleep(for: .milliseconds(300))
        rig.flush()
        XCTAssertTrue(rig.ends.isEmpty)
        XCTAssertTrue(rig.system.cancelled.isEmpty)
        XCTAssertEqual(rig.responses.map(\.effect_id), ["a"])
        try rig.deliver(first, "abc", rig.answer(0, 3))
        try rig.deliver(waiting, "def", rig.answer(3, 6))
        rig.write("b", offset: 3)
        XCTAssertEqual(rig.saved, Data("abcdef".utf8))

        // verde asks iOS to wait as long as a pass is valid, though it may not (see the next tests). The
        // limit for a whole transfer stays days.
        XCTAssertGreaterThan(try XCTUnwrap(rig.system.requests[waiting]).timeoutInterval, 60 * 60)
        let config = BackgroundTransfers.configuration("dev.verdeai.app.tests.never-started")
        XCTAssertGreaterThan(config.timeoutIntervalForRequest, 60 * 60)
        XCTAssertGreaterThan(config.timeoutIntervalForResource, 24 * 60 * 60)
    }

    /// The simulator drops the request of a slice that gets nothing after about 65 seconds. It was seen to
    /// send it again by itself, without a word to verde. This is the protection in case iOS ends the task
    /// instead, which could happen far more often than the core allows real failures. Which failures count
    /// is the core's business (downloads_test.zig); here every report must be a timeout that leaves the
    /// rest alone, and the file must be whole in the end.
    func testSlicesGivenUpWhileWaitingAreFetchedAgainNextToASlowOne() throws {
        let rig = makeRig()
        try rig.add()
        let slow = try XCTUnwrap(rig.slice("slow", 0, 2))
        rig.progress(slow, 1, rig.answer(0, 2))
        rig.write("slow")
        for round in 0..<8 {
            for (name, start) in [("b", Int64(2)), ("c", Int64(4))] {
                let task = try XCTUnwrap(rig.slice("\(name)\(round)", start, start + 2))
                rig.fail(task, TransportFailure(kind: .timeout, code: .timeout))
            }
            XCTAssertEqual(rig.record?.tasks.map(\.offset), [0], "nothing of a given-up slice stays behind")
        }
        XCTAssertEqual(rig.ends.count, 16)
        XCTAssertTrue(rig.ends.allSatisfy { $0.error?.kind == .timeout && $0.position > 0 })
        XCTAssertFalse(rig.system.cancelled.contains(slow))

        // Two that arrive at the same time have their own places.
        let last = try XCTUnwrap(rig.slice("d", 4, 6)), middle = try XCTUnwrap(rig.slice("e", 2, 4))
        rig.progress(last, 1, rig.answer(4, 6))
        rig.write("d", offset: 4)
        try rig.deliver(last, "ef", rig.answer(4, 6))
        try rig.deliver(slow, "ab", rig.answer(0, 2))
        rig.progress(middle, 1, rig.answer(2, 4))
        rig.write("e", offset: 2)
        try rig.deliver(middle, "cd", rig.answer(2, 4))
        XCTAssertEqual(rig.saved, Data("abcdef".utf8))
        XCTAssertEqual(rig.record?.isWhole, true)
    }

    func testSlicesGivenUpWhileVerdeWasSuspendedOrGoneAreNotLost() async throws {
        let before = makeRig()
        try before.add()
        let first = try XCTUnwrap(before.slice("a", 0, 2)), second = try XCTUnwrap(before.slice("b", 2, 4)), third = try XCTUnwrap(before.slice("c", 4, 6))
        // Suspended: the core is still there and hears everything when iOS wakes verde.
        before.fail(second, TransportFailure(kind: .timeout, code: .timeout))
        XCTAssertEqual(before.ends.map(\.effect_id), ["b"])
        let again = try XCTUnwrap(before.slice("b2", 2, 4))

        // iOS ended the process and starts it again only to report. Nobody can ask for a slice yet.
        let woken = makeRig(root: before.root)
        woken.fail(again, TransportFailure(kind: .timeout, code: .timeout))
        woken.fail(third, TransportFailure(kind: .timeout, code: .timeout))
        try woken.deliver(first, "ab", woken.answer(0, 2))
        XCTAssertEqual(woken.savedSlices, [0])
        XCTAssertTrue(woken.system.resumed.isEmpty)
        XCTAssertEqual(woken.alone, [])

        // Opened: the core hears both timeouts and asks again.
        let opened = makeRig(root: before.root)
        let restored = await opened.executor.restore(patience: 0)
        XCTAssertEqual(restored.first?.1?.saved.map(\.start), [0])
        XCTAssertEqual(restored.first?.1?.attached.map(\.start).sorted(), [2, 4])
        opened.slice("d", 2, 4, attach: true)
        opened.slice("e", 4, 6, attach: true)
        XCTAssertEqual(opened.ends.map { $0.error?.kind }, [.timeout, .timeout])
        XCTAssertEqual(opened.ends.map(\.position), [2, 4])
        for (name, start, body) in [("f", Int64(4), "ef"), ("g", Int64(2), "cd")] {
            let task = try XCTUnwrap(opened.slice(name, start, start + 2))
            try opened.deliver(task, body, opened.answer(Int(start), Int(start) + 2))
            opened.write(name, offset: start)
        }
        XCTAssertEqual(opened.saved, Data("abcdef".utf8))
        XCTAssertEqual(opened.record?.isWhole, true)
    }

    func testOneSliceFailsAlone() throws {
        let rig = makeRig()
        try rig.add()
        let first = try XCTUnwrap(rig.slice("a", 0, 3)), last = try XCTUnwrap(rig.slice("b", 3, 6))
        rig.progress(last, 1, rig.answer(3, 6))
        rig.write("b", offset: 3)
        rig.fail(last, TransportFailure(kind: .network, code: .reset))
        XCTAssertEqual(rig.ends.map(\.position), [3], "nothing of a partial slice is kept")
        XCTAssertEqual(rig.record?.tasks.map(\.offset), [0])
        try rig.deliver(first, "abc", rig.answer(0, 3))
        rig.write("a")
        XCTAssertEqual(rig.savedSlices, [0])

        let again = try XCTUnwrap(rig.slice("c", 3, 6))
        XCTAssertNotEqual(again, last)
        try rig.deliver(again, "def", rig.answer(3, 6))
        rig.write("c", offset: 3)
        XCTAssertEqual(rig.saved, Data("abcdef".utf8))
        XCTAssertEqual(rig.record?.isWhole, true)
    }

    func testChangedFileStartsOverUnderTheSameRecord() throws {
        let rig = makeRig()
        try rig.add()
        let first = try XCTUnwrap(rig.slice("a", 0, 3)), last = try XCTUnwrap(rig.slice("b", 3, 6))
        try rig.deliver(first, "abc", rig.answer(0, 3))
        rig.write("a")
        rig.delete(restart: true)
        XCTAssertEqual(rig.system.cancelled.last, last)
        XCTAssertEqual(rig.leftovers, ["d1.json"])
        XCTAssertEqual(rig.record?.path, "/w/file.bin")
        XCTAssertEqual(rig.savedSlices, [])
        XCTAssertNil(rig.record?.validator)

        let fresh = try XCTUnwrap(rig.slice("c", 0, 6, tag: "\"v2\""))
        try rig.deliver(last, "def", rig.answer(3, 6))
        try rig.deliver(fresh, "ABCDEF", rig.answer(0, 6, tag: "\"v2\""))
        rig.write("c", validator: "\"v2\"")
        XCTAssertEqual(rig.saved, Data("ABCDEF".utf8), "a late slice of the old version changes nothing")
        XCTAssertEqual(rig.ends.count, 2)

        rig.delete(restart: false)
        XCTAssertEqual(rig.leftovers, [])
    }

    func testSlicesOfAnOldVersionNeverCountForANewOne() throws {
        let rig = makeRig()
        // As if emptying the record had failed when the file changed.
        try rig.files.create("host", DownloadRecord(id: "d1", path: "/w/file.bin", transport: .system, created: Date(), total: 9,
                                                    validator: "\"v0\"", saved: [DownloadSpan(start: 0, end: 3)]))
        try Data("old-bytes".utf8).write(to: XCTUnwrap(rig.files.part("host", "d1")))
        let last = try XCTUnwrap(rig.slice("a", 3, 6))
        XCTAssertEqual(rig.savedSlices, [])
        XCTAssertEqual(rig.leftovers, ["d1.json"])
        XCTAssertEqual(rig.record?.total, 6)
        XCTAssertEqual(rig.record?.validator, Rig.tag)
        try rig.deliver(last, "def", rig.answer(3, 6))
        rig.write("a", offset: 3)
        XCTAssertEqual(rig.savedSlices, [3])
        XCTAssertEqual(rig.record?.isWhole, false, "the first slice is still missing")
        XCTAssertEqual(rig.saved.count, 6, "nothing of the longer old file is left")
    }

    func testResultThatCannotBeRecordedStillEndsTheAttempt() throws {
        let rig = makeRig()
        try rig.add()
        let task = try XCTUnwrap(rig.slice("a", 0, 6))
        rig.progress(task, 1, rig.answer(0, 6))
        // A record that can't be replaced, as on a full phone.
        let folder = rig.root.appendingPathComponent("host").path
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder) }
        rig.downloads.queue.sync { rig.downloads.transfer(task, host: "host", ended: nil, response: rig.answer(0, 6)) }
        XCTAssertEqual(rig.ends.map { $0.error?.kind }, [.resource])
        XCTAssertEqual(rig.ends.map(\.position), [0])
    }

    func testRelaunchWithSavedAndRunningSlices() async throws {
        let before = makeRig()
        try before.add()
        let first = try XCTUnwrap(before.slice("a", 0, 2)), second = try XCTUnwrap(before.slice("b", 2, 4))
        _ = before.slice("c", 4, 6)
        try before.deliver(first, "ab", before.answer(0, 2))
        before.write("a")

        let after = makeRig(root: before.root)
        let stranger = SystemTaskID(session: "fake", task: 99)
        after.system.alive = [second, stranger]
        let restored = await after.executor.restore(patience: 0)
        let resume = try XCTUnwrap(restored.first?.1)
        XCTAssertEqual(resume.saved.map(\.start), [0])
        XCTAssertEqual(resume.attached.map(\.start), [2], "iOS no longer has the third")
        XCTAssertEqual(resume.total, 6)
        XCTAssertEqual(resume.validator, Rig.tag)
        XCTAssertTrue(after.system.cancelled.contains(stranger), "a transfer no download knows is ended")
        XCTAssertFalse(after.system.cancelled.contains(second))
        XCTAssertEqual(after.system.resumed, [second], "it may never have been started")

        XCTAssertNil(after.slice("d", 2, 4, attach: true), "attaching creates no transfer")
        after.progress(second, 1, after.answer(2, 4))
        after.write("d", offset: 2)
        try after.deliver(second, "cd", after.answer(2, 4))
        let third = try XCTUnwrap(after.slice("e", 4, 6))
        try after.deliver(third, "ef", after.answer(4, 6))
        after.write("e", offset: 4)
        XCTAssertEqual(after.saved, Data("abcdef".utf8))
    }

    func testRestoreWaitsForAReportStillOnItsWay() async throws {
        let before = makeRig()
        try before.add()
        let task = try XCTUnwrap(before.slice("a", 0, 6))
        let after = makeRig(root: before.root)
        // iOS no longer lists the transfer, and its end is reported a moment later.
        after.downloads.queue.asyncAfter(deadline: .now() + 0.1) { [answer = after.answer(0, 6)] in
            let file = after.root.appendingPathComponent("ios-late")
            try? Data("abcdef".utf8).write(to: file)
            after.downloads.transfer(task, host: "host", finished: file, response: answer)
            after.downloads.transfer(task, host: "host", ended: nil, response: answer)
        }
        let restored = await after.executor.restore(patience: 1)
        XCTAssertEqual(restored.first?.1?.attached.map(\.end), [6])
        after.slice("b", 0, 6, attach: true)
        XCTAssertEqual(after.responses.map(\.status), [200])
        after.write("b")
        XCTAssertEqual(after.saved, Data("abcdef".utf8))
    }

    func testRestoreLeavesATransferThatJustBegan() async throws {
        let rig = makeRig()
        try rig.add()
        let task = try XCTUnwrap(rig.slice("a", 0, 6))
        // Listed before the transfer was created.
        rig.system.alive = []
        _ = await rig.executor.restore(patience: 0)
        XCTAssertTrue(rig.system.cancelled.isEmpty)
        try rig.deliver(task, "abcdef", rig.answer(0, 6))
        rig.write("a")
        XCTAssertEqual(rig.ends.map(\.position), [6])
    }

    func testSlicesThatArriveWithoutACoreFinishTheFile() async throws {
        let before = makeRig()
        try before.add()
        let first = try XCTUnwrap(before.slice("a", 0, 3)), last = try XCTUnwrap(before.slice("b", 3, 6))

        // iOS relaunches verde only to report; no host is loaded.
        let woken = makeRig(root: before.root)
        try woken.deliver(last, "def", woken.answer(3, 6))
        XCTAssertEqual(woken.alone, [])
        try woken.deliver(first, "abc", woken.answer(0, 3))
        XCTAssertEqual(woken.alone, ["d1"])
        XCTAssertEqual(woken.saved, Data("abcdef".utf8))
        XCTAssertTrue(woken.log.all.isEmpty)

        let opened = makeRig(root: before.root)
        let restored = await opened.executor.restore(patience: 0)
        XCTAssertEqual(restored.first?.1?.saved.count, 2)
        XCTAssertEqual(restored.first?.1?.attached.count, 0)
    }

    func testWithoutACoreOnlyTheExactSliceIsSaved() async throws {
        let before = makeRig()
        try before.add()
        let changed = try XCTUnwrap(before.slice("a", 0, 3)), refused = try XCTUnwrap(before.slice("b", 3, 6))
        let woken = makeRig(root: before.root)
        try woken.deliver(changed, "ABC", woken.answer(0, 3, tag: "\"v2\""))
        try woken.deliver(refused, "denied", woken.response(401, ["Content-Length": "6"]))
        XCTAssertEqual(woken.savedSlices, [])
        XCTAssertEqual(woken.alone, [])

        // The core sees both answers and decides.
        let restored = await woken.executor.restore(patience: 0)
        XCTAssertEqual(restored.first?.1?.attached.count, 2)
        woken.slice("c", 0, 3, attach: true)
        woken.slice("d", 3, 6, attach: true)
        XCTAssertEqual(woken.responses.map(\.status), [200, 401])
        woken.stop("d")
        XCTAssertEqual(woken.ends.map { $0.error?.kind }, [.cancelled])
        XCTAssertEqual(woken.ends.map(\.position), [3])
        // Under a core, nothing is saved past it any more.
        XCTAssertEqual(woken.savedSlices, [])
    }

    func testDamagedSliceIsThrownAway() throws {
        // Too short, though the headers promise all of it; or another answer than the one the core accepted.
        for (body, tag) in [("ab", Rig.tag), ("abc", "\"v2\"")] {
            let rig = makeRig()
            try rig.add()
            let task = try XCTUnwrap(rig.slice("a", 0, 3))
            rig.progress(task, 1, rig.answer(0, 3))
            rig.write("a")
            try rig.deliver(task, body, rig.answer(0, 3, tag: tag))
            XCTAssertEqual(rig.ends.map { $0.error?.kind }, [.network])
            XCTAssertEqual(rig.ends.map(\.position), [0])
            XCTAssertEqual(rig.savedSlices, [])
            XCTAssertEqual(rig.leftovers, ["d1.json"])
        }
    }

    func testPartialContentIsNeverSaved() throws {
        let rig = makeRig()
        try rig.add()
        let task = try XCTUnwrap(rig.slice("a", 0, 3))
        try rig.deliver(task, "abc", rig.response(206, ["Content-Length": "3", "Content-Range": "bytes 0-2/6"]))
        XCTAssertEqual(rig.responses.map(\.status), [206])
        XCTAssertEqual(rig.leftovers, ["d1.json"], "its bytes were never taken over")
        rig.stop("a")
        XCTAssertEqual(rig.leftovers, ["d1.json"])
    }

    func testNewCoreTakesOverARunningSlice() throws {
        let rig = makeRig()
        try rig.add()
        let task = try XCTUnwrap(rig.slice("a", 0, 6))
        // The old core was never released; its attempt must not swallow the result.
        rig.slice("b", 0, 6, attach: true, from: NSObject())
        try rig.deliver(task, "abcdef", rig.answer(0, 6))
        XCTAssertEqual(rig.responses.map(\.effect_id), ["b"])
        rig.write("b")
        XCTAssertEqual(rig.ends.map(\.effect_id), ["b"])
    }

    func testStoppedCoreLeavesIOSTransferRunning() throws {
        let rig = makeRig()
        try rig.add()
        let task = try XCTUnwrap(rig.slice("a", 0, 6))
        rig.executor.release(ObjectIdentifier(rig.core))
        rig.stop("a")
        XCTAssertTrue(rig.system.cancelled.isEmpty)
        try rig.deliver(task, "abcdef", rig.answer(0, 6))
        XCTAssertTrue(rig.log.all.isEmpty)
        rig.slice("b", 0, 6, attach: true, from: NSObject())
        XCTAssertEqual(rig.responses.map(\.effect_id), ["b"])
    }

    func testAttachToAVanishedTransferReportsCancelled() throws {
        let rig = makeRig()
        try rig.add()
        rig.slice("a", 3, 6, attach: true)
        XCTAssertEqual(rig.ends.map { $0.error?.kind }, [.cancelled])
        XCTAssertEqual(rig.ends.map(\.position), [3])
    }

    func testStopIgnoresLateReports() throws {
        let rig = makeRig()
        try rig.add()
        let task = try XCTUnwrap(rig.slice("a", 0, 6))
        rig.progress(task, 2, rig.answer(0, 6))
        rig.stop("a")
        XCTAssertEqual(rig.system.cancelled, [task])
        try rig.deliver(task, "abcdef", rig.answer(0, 6))
        XCTAssertEqual(rig.ends.map { $0.error?.kind }, [.cancelled])
        XCTAssertEqual(rig.leftovers, ["d1.json"])
    }

    func testFallbackToTheAppIsRecorded() async throws {
        let rig = makeRig()
        try rig.add()
        ScriptedHost.play([.init(headers: ["Content-Length": "6", "ETag": Rig.tag], chunks: [Data("abcdef".utf8)])])
        rig.fetch("a")
        XCTAssertEqual(rig.record?.transport, .app)
        try await waitUntil("response") { rig.responses.count == 1 }
        rig.write("a", truncate: true)
        try await waitUntil("end") { rig.ends.count == 1 }
        let restored = await rig.executor.restore(patience: 0)
        XCTAssertEqual(restored.first?.0.transport, .app)
        XCTAssertEqual(restored.first?.1?.received, 6)
    }

    func testRecordHoldsNoSecretsAndOnlyTheHeadersTheCoreNeeds() throws {
        let rig = makeRig()
        try rig.add()
        let task = try XCTUnwrap(rig.slice("a", 0, 6))
        XCTAssertEqual(rig.system.requests[task]?.value(forHTTPHeaderField: "X-Verde-File-Pass"), "secret-pass")
        try rig.deliver(task, "abcdef", rig.answer(0, 6))
        let text = try String(contentsOf: rig.root.appendingPathComponent("host/d1.json"), encoding: .utf8)
        for secret in ["secret-pass", "bridge.invalid", "Set-Cookie"] { XCTAssertFalse(text.contains(secret), secret) }
        XCTAssertTrue(text.contains("X-Verde-Slice"))
    }

    func testRequestNeverLeavesThePinnedOrigin() throws {
        let rig = makeRig()
        try rig.add()
        rig.slice("a", 0, 6, url: "https://elsewhere.invalid/api/file")
        XCTAssertEqual(rig.ends.map { $0.error?.kind }, [.tls])
        XCTAssertTrue(rig.system.requests.isEmpty)
    }

    // MARK: Files

    func testForgottenHostAndOldDownloadsLeaveNothing() async throws {
        let rig = makeRig()
        try rig.add("old", created: Date().addingTimeInterval(-DownloadFiles.keep - 60))
        try rig.add("d1")
        try Data("x".utf8).write(to: rig.root.appendingPathComponent("host/orphan.part"))
        let restored = await rig.executor.restore(patience: 0)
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

    func testUnreadableRecordKeepsItsBytesUntilTheyExpire() throws {
        let rig = makeRig()
        try rig.add()
        try Data("{".utf8).write(to: rig.root.appendingPathComponent("host/d1.json"))
        try Data("abc".utf8).write(to: XCTUnwrap(rig.files.part("host", "d1")))
        XCTAssertEqual(rig.files.records("host").count, 0)
        XCTAssertEqual(rig.leftovers, ["d1.json", "d1.part"])
        _ = rig.files.records("host", now: Date().addingTimeInterval(DownloadFiles.keep + 60))
        XCTAssertEqual(rig.leftovers, [])
    }

    func testRecordWithoutLaterFieldsStaysReadable() throws {
        let text = #"{"id":"d1","path":"/w/a","transport":"system","created":0}"#
        let record = try JSONDecoder().decode(DownloadRecord.self, from: Data(text.utf8))
        XCTAssertEqual(record.saved.count, 0)
        XCTAssertFalse(record.isWhole)
    }

    // MARK: Background sessions

    /// Ordinary sessions under the background ones' names: the tests register nothing with iOS.
    private func makeTransfers(_ queue: DispatchQueue) -> (BackgroundTransfers, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("verde-session-tests-" + UUID().uuidString, isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return (BackgroundTransfers(root: root, queue: queue, settling: 0.05, configuration: { _ in .ephemeral }), root)
    }
    private let tls = Tls(origin: Rig.origin, spki_sha256: "a")

    func testWakeCallsBackOnceAfterTheLastReport() async throws {
        let queue = DispatchQueue(label: "wake.fixture")
        let (transfers, _) = makeTransfers(queue)
        var calls = 0, onMain = false
        transfers.wake("woken") { calls += 1; onMain = Thread.isMainThread }
        let session = try XCTUnwrap(queue.sync { transfers.session("woken") })
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(calls, 0, "iOS may suspend verde only after its reports")
        queue.sync { session.urlSessionDidFinishEvents(forBackgroundURLSession: session.session) }
        try await waitUntil("completion") { calls == 1 }
        XCTAssertTrue(onMain)
        queue.sync { session.urlSessionDidFinishEvents(forBackgroundURLSession: session.session) }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(calls, 1)
        session.session.invalidateAndCancel()
    }

    func testAccessTokenNeverReachesIOSDownloader() throws {
        let queue = DispatchQueue(label: "token.fixture")
        let (transfers, _) = makeTransfers(queue)
        var request = URLRequest(url: try XCTUnwrap(URL(string: Rig.origin)))
        request.addValue("Bearer t", forHTTPHeaderField: "authorization")
        XCTAssertThrowsError(try queue.sync { try transfers.create(request, host: "host", tls: tls) }) {
            XCTAssertEqual($0 as? SystemTransferRefusal, .accessToken)
        }
    }

    /// What a real session tells the core when iOS gives a waiting slice up, or a handshake breaks.
    func testSessionReportsGiveUpsAndDropsAsRetryable() throws {
        final class Observer: SystemTransferObserver {
            var ends: [TransportFailure?] = []
            func transfer(_ id: SystemTaskID, host: String, received: Int64, response: HTTPURLResponse?) {}
            func transfer(_ id: SystemTaskID, host: String, finished file: URL, response: HTTPURLResponse?) {}
            func transfer(_ id: SystemTaskID, host: String, ended failure: TransportFailure?, response: HTTPURLResponse?) { ends.append(failure) }
        }
        let queue = DispatchQueue(label: "give-up.fixture")
        let (transfers, _) = makeTransfers(queue)
        let observer = Observer()
        transfers.observer = observer
        let request = URLRequest(url: try XCTUnwrap(URL(string: Rig.origin)))
        // In one go on the queue: the tasks never start, so only the test reports.
        try queue.sync {
            for code in [URLError.timedOut, .secureConnectionFailed, .networkConnectionLost] {
                let id = try transfers.create(request, host: "host", tls: tls)
                let session = try XCTUnwrap(transfers.session(id.session))
                let task = session.session.downloadTask(with: request)
                session.urlSession(session.session, task: task, didCompleteWithError: URLError(code))
            }
            transfers.forget(host: "host")
        }
        XCTAssertEqual(observer.ends.map { $0?.kind }, [.timeout, .network, .network])
    }

    func testLogNamesATransferButNothingPrivate() throws {
        let id = SystemTaskID(session: "dev.verdeai.app.downloads.00112233445566778899aabbccddeeff", task: 7)
        XCTAssertEqual(DownloadLog.createdLine(id, start: 8_388_608, end: 16_777_216),
                       "slice created session=ccddeeff task=7 range=8388608-16777216")
        let url = try XCTUnwrap(URL(string: "https://bridge.invalid/api/file?path=/w/secret.pdf"))
        let error = NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut, userInfo: [
            NSURLErrorFailingURLErrorKey: url, NSLocalizedDescriptionKey: "bridge.invalid took too long", "_kCFStreamErrorCodeKey": -2104,
        ])
        XCTAssertEqual(DownloadLog.endedLine(id, received: 0, status: nil, error: error),
                       "slice ended session=ccddeeff task=7 received=0 status=0 error=NSURLErrorDomain -1001 below=-2104")
        XCTAssertEqual(DownloadLog.endedLine(id, received: 8_388_608, status: 200, error: nil),
                       "slice ended session=ccddeeff task=7 received=8388608 status=200 error=none")
    }

    func testForgottenSessionTrustsNobodyAndItsNameIsFreeOnlyOnceClosed() async throws {
        let queue = DispatchQueue(label: "forget.fixture")
        let (transfers, root) = makeTransfers(queue)
        let request = URLRequest(url: try XCTUnwrap(URL(string: Rig.origin)))
        let id = try queue.sync { try transfers.create(request, host: "host", tls: tls) }
        let policy = root.appendingPathComponent(".sessions/\(id.session).json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: policy.path))
        // On the queue in one go: the session can't report its end in between.
        try queue.sync {
            let session = try XCTUnwrap(transfers.session(id.session))
            transfers.forget(host: "host")
            XCTAssertNil(session.policy)
            XCTAssertThrowsError(try transfers.create(request, host: "host", tls: tls)) {
                XCTAssertEqual($0 as? SystemTransferRefusal, .closing)
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: policy.path))
        try await waitUntil("closed") { queue.sync { transfers.session(id.session) } != nil }
        XCTAssertNoThrow(try queue.sync { try transfers.create(request, host: "host", tls: tls) })
        queue.sync { transfers.forget(host: "host") }
    }

    func testResponsesCountOnlyWithACheckedPinFromThePinnedOrigin() throws {
        let queue = DispatchQueue(label: "background.fixture")
        let (transfers, _) = makeTransfers(queue)
        func response(_ url: String) throws -> HTTPURLResponse? {
            HTTPURLResponse(url: try XCTUnwrap(URL(string: url)), statusCode: 200, httpVersion: nil, headerFields: nil)
        }
        let session = try XCTUnwrap(queue.sync { transfers.session("fixture") })
        defer { session.session.invalidateAndCancel() }
        XCTAssertEqual(session.distrust(try response(Rig.origin + "/x"))?.kind, .tls, "no saved pin")
        var policy = BackgroundTransfers.Policy(host: "host", origin: Rig.origin, pin: "a")
        session.policy = policy
        XCTAssertEqual(session.distrust(try response(Rig.origin + "/x"))?.kind, .tls, "the pin was never checked")
        policy.checked = true
        session.policy = policy
        XCTAssertNil(session.distrust(try response(Rig.origin + "/x")))
        for other in ["https://elsewhere.invalid/x", "http://bridge.invalid/x"] {
            XCTAssertEqual(session.distrust(try response(other))?.kind, .tls, other)
        }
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

    func testOpenScreenIsKnownWhetherOrNotItIsWatched() {
        let center = DownloadCenter(nil) { _ in }
        center.opened("host", "/w/a.bin"); center.opened("host", "/w/a.bin")
        center.closed("host", "/w/a.bin")
        XCTAssertTrue(center.isOpen("host", "/w/a.bin"), "one of two screens is left")
        XCTAssertFalse(center.isOpen("other", "/w/a.bin"))
        center.closed("host", "/w/a.bin")
        XCTAssertFalse(center.isOpen("host", "/w/a.bin"))

        let target = DownloadTarget(hostID: "host", downloadID: "d1")
        XCTAssertEqual(center.path(target, view: DownloadsView(items: [item(.failed)])), "/w/a.bin")
        XCTAssertNil(center.path(target, view: DownloadsView(items: [item(.cancelled)])))
        XCTAssertNil(center.path(target, view: nil))
    }

    func testCurrentIgnoresCancelledAndOtherFiles() {
        XCTAssertNil(DownloadCenter.current(DownloadsView(items: [item(.cancelled)]), path: "/w/a.bin"))
        XCTAssertNil(DownloadCenter.current(DownloadsView(items: [item(.downloading)]), path: "/w/b.bin"))
        XCTAssertEqual(DownloadCenter.current(DownloadsView(items: [item(.downloading)]), path: "/w/a.bin")?.download_id, "d1")
    }
}
