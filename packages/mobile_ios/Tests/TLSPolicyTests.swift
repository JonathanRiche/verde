import XCTest
import Security
@testable import VerdeApp

private final class TrustSpace: URLProtectionSpace, @unchecked Sendable {
    let fixtureTrust: SecTrust
    init(_ trust: SecTrust) {
        fixtureTrust = trust
        super.init(host: "bridge.invalid", port: 443, protocol: "https", realm: nil,
                   authenticationMethod: NSURLAuthenticationMethodServerTrust)
    }
    required init?(coder: NSCoder) { fatalError("fixture_only") }
    override var serverTrust: SecTrust? { fixtureTrust }
}
private final class ChallengeSender: NSObject, URLAuthenticationChallengeSender {
    func use(_ credential: URLCredential, for challenge: URLAuthenticationChallenge) {}
    func continueWithoutCredential(for challenge: URLAuthenticationChallenge) {}
    func cancel(_ challenge: URLAuthenticationChallenge) {}
}

final class TLSPolicyTests: XCTestCase {
    private let pin = "33a787738602fb97cb4867456d8d808f7a1c874218d115af68884bd52869ff0e"

    private func trust(anchored: Bool) throws -> SecTrust {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "bridge", withExtension: "cer"))
        let data = try Data(contentsOf: url)
        let cert = try XCTUnwrap(SecCertificateCreateWithData(nil, data as CFData))
        let rootURL = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "root", withExtension: "cer"))
        let root = try XCTUnwrap(SecCertificateCreateWithData(nil, try Data(contentsOf: rootURL) as CFData))
        var trust: SecTrust?
        XCTAssertEqual(SecTrustCreateWithCertificates([cert, root] as CFArray, SecPolicyCreateSSL(true, "bridge.invalid" as CFString), &trust), errSecSuccess)
        let result = try XCTUnwrap(trust)
        // A fixed date inside the fixture validity avoids clock-dependent tests.
        SecTrustSetVerifyDate(result, Date(timeIntervalSince1970: 1_800_000_000) as CFDate)
        SecTrustSetNetworkFetchAllowed(result, false)
        if anchored { SecTrustSetAnchorCertificates(result, [root] as CFArray) }
        return result
    }

    func testDERSPKIAndSystemTrust() async throws {
        let fixture = try trust(anchored: true)
        var error: CFError?
        XCTAssertTrue(SecTrustEvaluateWithError(fixture, &error), String(describing: error))
        let inspected = TLSPolicy.inspect(fixture, host: "bridge.invalid")
        XCTAssertTrue(inspected.0); XCTAssertEqual(inspected.1, pin)
        XCTAssertFalse(TLSPolicy.inspect(try trust(anchored: false), host: "bridge.invalid").0)
        XCTAssertFalse(TLSPolicy.inspect(try trust(anchored: true), host: "other.invalid").0)
        XCTAssertNil(TLSPolicy.spki(certificate: Data([0x30, 0x84, 0xff, 0xff, 0xff, 0xff])))
    }

    func testDelegateRejectsMismatchAndUntrustedPinBeforeAuthorizingRequest() async throws {
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        for (anchored, expected, allowed) in [(true, pin, true), (true, String(repeating: "0", count: 64), false), (true, "M6eHc4YC-5fLSGdFbY2Aj3och0IY0RWvaIhL1Shp_w4", false), (false, pin, false)] {
            let effect = Effect.http_request(EffectHttpRequest(effect_id: "http", generation: "1", method: "POST",
                url: "https://bridge.invalid/api/rpc", headers: [], body_base64: "c2VjcmV0", timeout_ms: 1000,
                max_response_bytes: 256, tls: Tls(origin: "https://bridge.invalid", spki_sha256: expected)))
            let operation = SessionOperation(effect: effect, queue: DispatchQueue(label: "tls.fixture"), emit: { _ in }, ended: {})
            let challenge = URLAuthenticationChallenge(protectionSpace: TrustSpace(try trust(anchored: anchored)),
                proposedCredential: nil, previousFailureCount: 0, failureResponse: nil, error: nil, sender: ChallengeSender())
            var completed = false
            operation.urlSession(session, didReceive: challenge) { disposition, credential in
                completed = true
                XCTAssertEqual(disposition, allowed ? .useCredential : .cancelAuthenticationChallenge)
                XCTAssertEqual(credential != nil, allowed)
            }
            XCTAssertTrue(completed)
        }
    }

    /// After verde refuses a certificate, iOS ends the task with an error of its own, and a deadline or
    /// a cancellation may come first. None of them may turn the refusal into an ordinary drop.
    func testRefusalSurvivesTheErrorsThatFollowIt() async throws {
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: try XCTUnwrap(URL(string: "https://bridge.invalid/api/rpc")))
        let tls = Tls(origin: "https://bridge.invalid", spki_sha256: String(repeating: "0", count: 64))
        let request = Effect.http_request(EffectHttpRequest(effect_id: "http", generation: "1", method: "POST",
            url: "https://bridge.invalid/api/rpc", headers: [], body_base64: nil, timeout_ms: 1000, max_response_bytes: 256, tls: tls))
        let socket = Effect.ws_open(EffectWsOpen(effect_id: "ws", generation: "1", url: "wss://bridge.invalid/ws",
            protocols: ["verde.v1"], tls: tls, max_message_bytes: 256))
        for effect in [request, socket] {
            for cancelled in [false, true] {
                var events: [Event] = []
                let operation = SessionOperation(effect: effect, queue: DispatchQueue(label: "refusal.fixture"), emit: { events.append($0) }, ended: {})
                operation.urlSession(session, didReceive: try challenge()) { disposition, _ in
                    XCTAssertEqual(disposition, .cancelAuthenticationChallenge)
                }
                if cancelled { operation.cancel() }
                operation.urlSession(session, task: task, didCompleteWithError: URLError(.secureConnectionFailed))
                XCTAssertEqual(events.count, 1)
                XCTAssertEqual(refusal(events.first)?.kind, .tls)
                XCTAssertEqual(refusal(events.first)?.code, .pin_mismatch)
            }
        }
    }

    func testPooledRefusalSurvivesTheErrorsThatFollowIt() async throws {
        let queue = DispatchQueue(label: "pooled.refusal.fixture")
        let refused = try challenge()
        let tls = Tls(origin: "https://bridge.invalid", spki_sha256: String(repeating: "0", count: 64))
        let effect = Effect.http_request(EffectHttpRequest(effect_id: "http", generation: "1", method: "POST",
            url: "https://bridge.invalid/api/rpc", headers: [], body_base64: nil, timeout_ms: 1000, max_response_bytes: 256, tls: tls))
        try queue.sync {
            let pool = HTTPConnectionPool(queue: queue)
            defer { pool.close() }
            var events: [Event] = []
            let operation = SessionOperation(effect: effect, queue: queue, pool: pool, emit: { events.append($0) }, ended: {})
            operation.start(resume: false)
            let task = try XCTUnwrap(operation.task)
            let connection = pool.connection(origin: tls.origin, pin: tls.spki_sha256)
            connection.urlSession(connection.session, didReceive: refused) { disposition, _ in
                XCTAssertEqual(disposition, .cancelAuthenticationChallenge)
            }
            connection.urlSession(connection.session, task: task, didCompleteWithError: URLError(.secureConnectionFailed))
            XCTAssertEqual(events.count, 1)
            XCTAssertEqual(refusal(events.first)?.kind, .tls)
            XCTAssertEqual(refusal(events.first)?.code, .pin_mismatch)
        }
    }

    /// A valid certificate, whose key isn't the pinned one in the tests above.
    private func challenge() throws -> URLAuthenticationChallenge {
        URLAuthenticationChallenge(protectionSpace: TrustSpace(try trust(anchored: true)), proposedCredential: nil,
                                   previousFailureCount: 0, failureResponse: nil, error: nil, sender: ChallengeSender())
    }
    private func refusal(_ event: Event?) -> TransportFailure? {
        switch event {
        case .http_response(let e): return e.error
        case .ws_closed(let e): return e.error
        default: return nil
        }
    }

    func testBackgroundSessionAnswersOnlyWithItsSavedPin() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("verde-pin-tests-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let transfers = BackgroundTransfers(root: root, queue: DispatchQueue(label: "pin.fixture"), configuration: { _ in .ephemeral })
        let good = BackgroundTransfers.Policy(host: "host", origin: "https://bridge.invalid", pin: pin)
        var wrong = good
        wrong.pin = String(repeating: "0", count: 64)
        // The certificate is valid each time: only the saved pin decides, and without one nothing does.
        for (policy, allowed) in [(nil, false), (wrong, false), (good, true)] as [(BackgroundTransfers.Policy?, Bool)] {
            let session = PinnedBackgroundSession("fixture", policy: policy, owner: transfers, configuration: .ephemeral)
            defer { session.session.invalidateAndCancel() }
            let challenge = URLAuthenticationChallenge(protectionSpace: TrustSpace(try trust(anchored: true)),
                proposedCredential: nil, previousFailureCount: 0, failureResponse: nil, error: nil, sender: ChallengeSender())
            var completed = false
            session.urlSession(session.session, didReceive: challenge) { disposition, credential in
                completed = true
                XCTAssertEqual(disposition, allowed ? .useCredential : .cancelAuthenticationChallenge)
                XCTAssertEqual(credential != nil, allowed)
            }
            XCTAssertTrue(completed)
            XCTAssertEqual(session.policy?.checked ?? false, allowed)
        }
    }

    /// A Wi-Fi login page is refused once. That ends the tasks of that moment for good, but not what
    /// Retry starts later, unless its own certificate is refused.
    func testBackgroundRefusalDoesNotOutliveItsTasks() async throws {
        final class Observer: SystemTransferObserver {
            var ends: [TransportFailure?] = []
            func transfer(_ id: SystemTaskID, host: String, received: Int64, response: HTTPURLResponse?) {}
            func transfer(_ id: SystemTaskID, host: String, finished file: URL, response: HTTPURLResponse?) {}
            func transfer(_ id: SystemTaskID, host: String, ended failure: TransportFailure?, response: HTTPURLResponse?) { ends.append(failure) }
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("verde-refusal-tests-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let queue = DispatchQueue(label: "background.refusal.fixture")
        let transfers = BackgroundTransfers(root: root, queue: queue, configuration: { _ in .ephemeral })
        let observer = Observer()
        transfers.observer = observer
        let request = URLRequest(url: try XCTUnwrap(URL(string: "https://bridge.invalid/api/file")))
        let tls = Tls(origin: "https://bridge.invalid", spki_sha256: String(repeating: "0", count: 64))
        let wrong = try challenge()
        // In one go on the queue: the tasks never start, so only the test reports.
        try queue.sync {
            let ids = try (0..<2).map { _ in try transfers.create(request, host: "host", tls: tls) }
            let session = try XCTUnwrap(transfers.session(ids[0].session))
            let old = try ids.map { try XCTUnwrap(session.tasks[$0.task]) }
            func refuse() {
                session.urlSession(session.session, didReceive: wrong) { disposition, _ in
                    XCTAssertEqual(disposition, .cancelAuthenticationChallenge)
                }
            }
            func end(_ task: URLSessionTask, _ code: URLError.Code) {
                session.urlSession(session.session, task: task, didCompleteWithError: URLError(code))
            }
            func add() throws -> URLSessionTask {
                let id = try transfers.create(request, host: "host", tls: tls)
                return try XCTUnwrap(session.tasks[id.task])
            }
            refuse()
            let retried = try add()
            end(old[0], .cancelled)
            end(retried, .secureConnectionFailed)
            end(old[1], .secureConnectionFailed)
            // Everything it belonged to has ended.
            end(try add(), .secureConnectionFailed)
            // The login page is still there: refused again, for the new task too.
            let again = try add()
            refuse()
            end(again, .cancelled)
            transfers.forget(host: "host")
        }
        XCTAssertEqual(observer.ends.map { $0?.kind }, [.tls, .network, .tls, .network, .tls])
        XCTAssertEqual(observer.ends.first??.code, .pin_mismatch)
    }

    func testProbeCancelsBeforeHTTPAndReturnsPeer() async throws {
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        var events: [Event] = []
        let operation = SessionOperation(effect: .tls_probe(EffectTlsProbe(effect_id: "probe", generation: "7", origin: "https://bridge.invalid")),
            queue: DispatchQueue(label: "probe.fixture"), emit: { events.append($0) }, ended: {})
        let challenge = URLAuthenticationChallenge(protectionSpace: TrustSpace(try trust(anchored: true)),
            proposedCredential: nil, previousFailureCount: 0, failureResponse: nil, error: nil, sender: ChallengeSender())
        operation.urlSession(session, didReceive: challenge) { disposition, credential in
            XCTAssertEqual(disposition, .cancelAuthenticationChallenge); XCTAssertNil(credential)
        }
        operation.cancel()
        XCTAssertEqual(events.count, 1)
        guard case .tls_peer(let peer) = events.first else { return XCTFail() }
        XCTAssertTrue(peer.system_trusted); XCTAssertEqual(peer.spki_sha256, pin)
        XCTAssertEqual(peer.effect_id, "probe"); XCTAssertEqual(peer.generation, "7")
    }

    func testOriginValidation() {
        XCTAssertNotNil(TLSPolicy.endpoint("wss://bridge.invalid/ws", origin: "https://bridge.invalid", websocket: true))
        for raw in ["http://bridge.invalid", "https://other.invalid", "https://bridge.invalid:444", "https://user@bridge.invalid", "https://bridge.invalid/#fragment"] {
            XCTAssertNil(TLSPolicy.endpoint(raw, origin: "https://bridge.invalid", websocket: false))
        }
    }
}
