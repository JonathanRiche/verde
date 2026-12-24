import Network
import Security
import XCTest
@testable import VerdeApp

/// A server on this device, on a free port of 127.0.0.1.
private final class LocalServer {
    /// How a connection ends: once the client's first bytes (its TLS hello) are in, or as soon as it is accepted.
    enum Ending: String, CaseIterable { case closed, aborted, abortedAtOnce }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "handshake.server")
    private let lock = NSLock()
    private var connections: [NWConnection] = []
    private var listening = false

    /// Accepts connections and ends each one inside the handshake.
    init(breaking ending: Ending) throws {
        listener = try Self.makeListener(.tcp)
        begin { connection in
            if ending == .abortedAtOnce { return connection.forceCancel() }
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { _, _, _, _ in
                if ending == .closed { connection.cancel() } else { connection.forceCancel() }
            }
        }
    }

    /// Completes handshakes, with a certificate no phone trusts.
    init(identity: SecIdentity) throws {
        let tls = NWProtocolTLS.Options()
        let local = try XCTUnwrap(sec_identity_create(identity))
        sec_protocol_options_set_local_identity(tls.securityProtocolOptions, local)
        listener = try Self.makeListener(NWParameters(tls: tls, tcp: NWProtocolTCP.Options()))
        begin { _ in }
    }

    private static func makeListener(_ parameters: NWParameters) throws -> NWListener {
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
        return try NWListener(using: parameters)
    }

    private func begin(_ accepted: @escaping (NWConnection) -> Void) {
        listener.stateUpdateHandler = { [weak self] state in
            guard let self, case .ready = state else { return }
            self.lock.lock(); self.listening = true; self.lock.unlock()
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            self.lock.lock(); self.connections.append(connection); self.lock.unlock()
            connection.start(queue: self.queue)
            accepted(connection)
        }
        listener.start(queue: queue)
    }

    /// Nil until the server listens.
    var origin: String? {
        lock.lock(); defer { lock.unlock() }
        guard listening, let port = listener.port?.rawValue, port != 0 else { return nil }
        return "https://127.0.0.1:\(port)"
    }

    func stop() {
        listener.cancel()
        lock.lock(); let all = connections; connections = []; lock.unlock()
        all.forEach { $0.forceCancel() }
    }
}

/// The app's own transport for the chosen kinds of connection. The others are answered here like a
/// healthy computer, because a unit test can't give a server a certificate the simulator trusts.
private final class PartlyRealTransport: CoreTransport {
    enum Path: CaseIterable { case probe, request, socket }

    private static let pin = String(repeating: "5", count: 64)
    private static let runtime = String(repeating: "1", count: 32)
    private static let instance = String(repeating: "2", count: 32)
    private static let secret = String(repeating: "4", count: 64)
    private static let scopes = ["runtime:read", "chat:read"]

    private let origin: String
    private let app = SessionTransport()
    private let lock = NSLock()
    private var real: Set<Path>
    private var asked: [Path: Int] = [:]
    private var failed: [Path: [TransportFailure]] = [:]
    private var refused = 0
    private var socket: (effect: EffectWsOpen, emit: (Event) -> Void)?
    private var opened = 0

    init(origin: String, real: Set<Path>) { self.origin = origin; self.real = real }

    /// The records of a phone that is already paired.
    func storage(_ host: String) throws -> MemoryStorage {
        let storage = MemoryStorage()
        let socketURL = origin.replacingOccurrences(of: "https://", with: "wss://") + "/ws"
        let profile: [String: Any] = ["version": 1, "origin": origin, "wss_url": socketURL, "spki_sha256": Self.pin,
                                      "runtime_id": Self.runtime, "instance_id": Self.instance]
        let credential: [String: Any] = ["version": 1, "runtime_id": Self.runtime, "device_id": String(repeating: "3", count: 32),
                                         "device_credential": Self.secret, "scopes": Self.scopes]
        storage.set("vc/1/\(host)/profile", try JSONSerialization.data(withJSONObject: profile))
        storage.set("vc/1/\(host)/credential", try JSONSerialization.data(withJSONObject: credential))
        return storage
    }

    func use(real paths: Set<Path>) { lock.lock(); real = paths; lock.unlock() }
    func count(_ path: Path) -> Int { lock.lock(); defer { lock.unlock() }; return asked[path] ?? 0 }
    /// What the app's transport reported, without requests the core itself cancelled.
    func failures(_ path: Path) -> [TransportFailure] { lock.lock(); defer { lock.unlock() }; return failed[path] ?? [] }
    /// Probes that saw a certificate iOS doesn't trust.
    var refusedCertificates: Int { lock.lock(); defer { lock.unlock() }; return refused }
    var openedSockets: Int { lock.lock(); defer { lock.unlock() }; return opened }

    /// Ends the open socket the way a lost connection does.
    func dropSocket() {
        lock.lock(); let current = socket; socket = nil; lock.unlock()
        guard let current else { return XCTFail("no socket is open") }
        let lost = TransportFailure(kind: .network, code: .offline)
        current.emit(.ws_closed(EventWsClosed(now_ms: 0, wall_time_ms: 0, socket_id: current.effect.effect_id,
                                              generation: current.effect.generation, code: nil, clean: false, error: lost)))
    }

    func execute(_ effect: Effect, emit: @escaping (Event) -> Void) {
        switch effect {
        case .tls_probe(let e):
            if begin(.probe) { return send(effect, .probe, emit) }
            emit(.tls_peer(EventTlsPeer(now_ms: 0, wall_time_ms: 0, effect_id: e.effect_id, generation: e.generation,
                                        origin: e.origin, spki_sha256: Self.pin, system_trusted: true)))
        case .http_request(let e):
            if begin(.request) { return send(effect, .request, emit) }
            guard let body = answer(e) else { return }
            let bytes = (try? JSONSerialization.data(withJSONObject: body)) ?? Data()
            emit(.http_response(EventHttpResponse(now_ms: 0, wall_time_ms: 0, effect_id: e.effect_id, generation: e.generation,
                                                  status: 200, headers: [], body_base64: bytes.base64EncodedString(), error: nil)))
        case .ws_open(let e):
            if begin(.socket) { return send(effect, .socket, emit) }
            lock.lock(); socket = (e, emit); opened += 1; lock.unlock()
            emit(.ws_open(EventWsOpen(now_ms: 0, wall_time_ms: 0, socket_id: e.effect_id, generation: e.generation, protocol: "verde.v1")))
        case .http_cancel: app.execute(effect, emit: emit)
        default: break
        }
    }
    func stop() { app.stop() }

    /// Counts the attempt; true when the app's transport makes it.
    private func begin(_ path: Path) -> Bool {
        lock.lock(); defer { lock.unlock() }
        asked[path, default: 0] += 1
        return real.contains(path)
    }
    private func send(_ effect: Effect, _ path: Path, _ emit: @escaping (Event) -> Void) {
        app.execute(effect) { [weak self] event in
            self?.note(event, path)
            emit(event)
        }
    }
    private func note(_ event: Event, _ path: Path) {
        var failure: TransportFailure?
        var untrusted = false
        switch event {
        case .tls_peer(let e): failure = e.error; untrusted = e.error == nil && !e.system_trusted
        case .http_response(let e): failure = e.error
        case .ws_closed(let e): failure = e.error
        default: break
        }
        lock.lock(); defer { lock.unlock() }
        if untrusted { refused += 1 }
        if let failure, failure.kind != .cancelled { failed[path, default: []].append(failure) }
    }

    /// The smallest answers that let the core reach `ready`; everything after that stays open.
    private func answer(_ e: EffectHttpRequest) -> [String: Any]? {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        if e.url.hasSuffix("/.well-known/verde-runtime") {
            let socketURL = origin.replacingOccurrences(of: "https://", with: "wss://") + "/ws"
            return ["access_protocol_version": 1, "runtime_id": Self.runtime, "instance_id": Self.instance,
                    "https_url": origin, "wss_url": socketURL, "capabilities": ["access.pair.v1"]]
        }
        if e.url.hasSuffix("/auth/access-token") {
            return ["access_protocol_version": 1, "access_token": Self.secret, "token_type": "Bearer",
                    "expires_at_ms": now + 900_000, "scopes": Self.scopes]
        }
        if e.url.hasSuffix("/auth/websocket-ticket") {
            return ["access_protocol_version": 1, "ticket": Self.secret, "expires_at_ms": now + 30_000]
        }
        guard let encoded = e.body_base64, let data = Data(base64Encoded: encoded),
              let call = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let id = call["id"], let method = call["method"] as? String else { return nil }
        var result: [String: Any] = ["runtime_id": Self.runtime, "instance_id": Self.instance, "headless_protocol_version": 1,
                                     "min_supported": 1, "max_supported": 1, "capabilities": ["chat": true]]
        switch method {
        case "core.status":
            result["server_version"] = "1.0"
            result["protocol_version"] = 26
            result["pid"] = 1
            result["session_count"] = 0
            result["chat_turn_count"] = 0
        case "core.capabilities": break
        default: return nil
        }
        return ["jsonrpc": "2.0", "id": id, "result": result]
    }
}

/// Real broken and refused TLS handshakes on 127.0.0.1, through the app's transport and the real core.
@MainActor
final class BrokenHandshakeTests: XCTestCase {
    private var servers: [LocalServer] = []
    private var hosts: [CoreHost] = []

    override func setUp() async throws { executionTimeAllowance = 120 }
    override func tearDown() async throws {
        for host in hosts { try? await host.shutdown() }
        servers.forEach { $0.stop() }
        hosts = []; servers = []
    }

    private func listen(_ server: LocalServer) async throws -> String {
        servers.append(server)
        try await waitUntil("the server listens", timeout: 10) { server.origin != nil }
        return try XCTUnwrap(server.origin)
    }

    /// Starts a paired host. This is the only event the test sends: no Retry, no network change.
    private func start(_ transport: PartlyRealTransport) async throws -> CoreViewStore {
        let id = UUID().uuidString, store = CoreViewStore()
        let config = Config(api_version: 1, host_id: id, label: "Test host", https_url: nil, wss_url: nil,
                            client_revision: 1, session_nonce: String(repeating: "0", count: 32), jitter_seed: 1)
        let host = CoreHost(core: try NativeHostCore(config: config), store: store, transport: transport, storage: try transport.storage(id))
        hosts.append(host)
        try await host.send(.start(EventStart(now_ms: 0, wall_time_ms: 0, foreground: true, network_available: true)))
        return store
    }
    private func row(_ store: CoreViewStore) -> HostView? { store.hosts?.data?.items.first }

    private func identity() throws -> SecIdentity {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "refused-server", withExtension: "p12"))
        let options = [kSecImportExportPassphrase as String: "fixture"]
        var items: CFArray?
        let status = SecPKCS12Import(try Data(contentsOf: url) as CFData, options as CFDictionary, &items)
        XCTAssertEqual(status, errSecSuccess, "the test server's certificate could not be read")
        let entries = items as? [[String: Any]]
        let value = try XCTUnwrap(entries?.first?[kSecImportItemIdentity as String])
        return value as! SecIdentity
    }

    /// The premise of the fix. If this fails, the bug had another cause than -1200; the other tests
    /// here hold for any code.
    func testBrokenHandshakeIsReportedAsSecureConnectionFailed() async throws {
        var codes: [Int] = []
        for ending in LocalServer.Ending.allCases {
            let origin = try await listen(try LocalServer(breaking: ending))
            let session = URLSession(configuration: SessionOperation.configuration())
            defer { session.invalidateAndCancel() }
            do {
                _ = try await session.data(from: try XCTUnwrap(URL(string: origin)))
                XCTFail("the handshake was not broken")
            } catch {
                let reported = error as NSError
                let below = reported.userInfo["_kCFStreamErrorCodeKey"] ?? "none"
                print("BrokenHandshakeTests: \(ending.rawValue) -> \(reported.domain) \(reported.code), below: \(below)")
                codes.append(reported.code)
                XCTAssertNotEqual(SessionOperation.map(error).kind, .tls, "\(ending.rawValue): \(reported.code)")
            }
        }
        XCTAssertTrue(codes.contains(NSURLErrorSecureConnectionFailed), "iOS reported \(codes)")
    }

    func testHostReconnectsByItselfAfterBrokenHandshakesAtStart() async throws {
        for ending in LocalServer.Ending.allCases {
            let origin = try await listen(try LocalServer(breaking: ending))
            let transport = PartlyRealTransport(origin: origin, real: Set(PartlyRealTransport.Path.allCases))
            let store = try await start(transport)
            // A blocked host stops after its first probe.
            try await waitUntil("\(ending.rawValue): broken probes are repeated", timeout: 30) { transport.failures(.probe).count >= 3 }
            XCTAssertFalse(transport.failures(.probe).contains { $0.kind == .tls }, "\(transport.failures(.probe))")
            XCTAssertNotEqual(row(store)?.connection, "failed")
            transport.use(real: [])
            try await waitUntil("\(ending.rawValue): connected again", timeout: 30) { self.row(store)?.connection == "ready" }
            XCTAssertNil(row(store)?.error)
        }
    }

    func testConnectedHostSurvivesBrokenHandshakesOfRequestsAndSockets() async throws {
        for path in [PartlyRealTransport.Path.request, .socket] {
            let origin = try await listen(try LocalServer(breaking: .closed))
            let transport = PartlyRealTransport(origin: origin, real: [])
            let store = try await start(transport)
            try await waitUntil("connected", timeout: 30) { self.row(store)?.connection == "ready" && transport.openedSockets == 1 }
            transport.use(real: [path])
            transport.dropSocket()
            try await waitUntil("\(path): broken attempts are repeated", timeout: 30) { transport.failures(path).count >= 3 }
            XCTAssertFalse(transport.failures(path).contains { $0.kind == .tls }, "\(transport.failures(path))")
            XCTAssertNotEqual(row(store)?.connection, "failed")
            transport.use(real: [])
            try await waitUntil("\(path): connected again", timeout: 30) { transport.openedSockets == 2 }
            try await waitUntil("\(path): no error is left", timeout: 10) { self.row(store)?.connection == "ready" && self.row(store)?.error == nil }
        }
    }

    func testUntrustedCertificateIsRefusedForGood() async throws {
        let origin = try await listen(try LocalServer(identity: try identity()))
        let transport = PartlyRealTransport(origin: origin, real: Set(PartlyRealTransport.Path.allCases))
        let store = try await start(transport)
        try await waitUntil("refused", timeout: 40) { self.row(store)?.connection == "failed" }
        XCTAssertEqual(row(store)?.error?.code, "tls_rejected")
        XCTAssertEqual(row(store)?.error?.retryable, false)
        XCTAssertEqual(transport.refusedCertificates, 1, "\(transport.failures(.probe))")
        // An ordinary drop is tried again after one second at most.
        try await Task.sleep(nanoseconds: 3_000_000_000)
        XCTAssertEqual(transport.count(.probe), 1)
        XCTAssertEqual(transport.count(.request), 0, "nothing may be sent to it")
        XCTAssertEqual(row(store)?.connection, "failed")
    }

    /// Requests and sockets check the certificate themselves, on a shared or an own connection.
    func testUntrustedCertificateIsARefusalForRequestsAndSocketsToo() async throws {
        let origin = try await listen(try LocalServer(identity: try identity()))
        let tls = Tls(origin: origin, spki_sha256: String(repeating: "a", count: 64))
        let request = Effect.http_request(EffectHttpRequest(effect_id: "request", generation: "1", method: "POST", url: origin + "/api/rpc",
                                                            headers: [], body_base64: nil, timeout_ms: 30_000, max_response_bytes: 256, tls: tls))
        let socketURL = origin.replacingOccurrences(of: "https://", with: "wss://") + "/ws"
        let socket = Effect.ws_open(EffectWsOpen(effect_id: "socket", generation: "1", url: socketURL, protocols: ["verde.v1"],
                                                 tls: tls, max_message_bytes: 256))
        for effect in [request, socket] {
            let transport = SessionTransport(), log = EventLog()
            transport.execute(effect) { log.append($0) }
            try await waitUntil("an answer", timeout: 40) { log.all.count == 1 }
            var failure: TransportFailure?
            switch log.all.first {
            case .http_response(let e): failure = e.error
            case .ws_closed(let e): failure = e.error
            default: XCTFail("unexpected answer")
            }
            XCTAssertEqual(failure?.kind, .tls)
            XCTAssertEqual(failure?.code, .certificate)
            transport.stop()
        }
    }
}
