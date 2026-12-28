import Observation
import XCTest
@testable import VerdeApp

/// Thread-safe in-memory SecureStorage with injectable failures.
final class MemoryStorage: SecureStorage {
    private let lock = NSLock()
    private var storage: [String: Data] = [:]
    private var deleted: [String] = []
    private var failures: (read: Bool, write: Bool, delete: Bool) = (false, false, false)

    var values: [String: Data] { lock.lock(); defer { lock.unlock() }; return storage }
    var deletes: [String] { lock.lock(); defer { lock.unlock() }; return deleted }
    func set(_ key: String, _ value: Data?) { lock.lock(); storage[key] = value; lock.unlock() }
    func fail(read: Bool = false, write: Bool = false, delete: Bool = false) {
        lock.lock(); failures = (read, write, delete); lock.unlock()
    }

    func get(_ key: String) throws -> Data? {
        lock.lock(); defer { lock.unlock() }
        if failures.read { throw StorageError(code: .locked) }
        return storage[key]
    }
    func put(_ key: String, value: Data) throws {
        lock.lock(); defer { lock.unlock() }
        if failures.write { throw StorageError(code: .locked) }
        storage[key] = value
    }
    func delete(_ key: String) throws {
        lock.lock(); defer { lock.unlock() }
        if failures.delete { throw StorageError(code: .locked) }
        storage.removeValue(forKey: key)
        deleted.append(key)
    }
}

/// Records events for assertions; the fake cores append from the CoreHost actor.
final class EventLog {
    private let lock = NSLock()
    private var items: [Event] = []
    func append(_ event: Event) { lock.lock(); items.append(event); lock.unlock() }
    var all: [Event] { lock.lock(); defer { lock.unlock() }; return items }
    func count(_ match: (Event) -> Bool) -> Int { all.filter(match).count }
    var kinds: [String] {
        all.map { event in
            switch event {
            case .start: return "start"
            case .foreground: return "foreground"
            case .background: return "background"
            case .network_changed: return "network_changed"
            case .retry_connection: return "retry_connection"
            case .sign_out: return "sign_out"
            case .forget_host: return "forget_host"
            default: return "other"
            }
        }.filter { $0 != "other" }
    }
}

/// Ticks on a thread of its own, so a wait can tell a frozen machine (the ticks stop too) from an app
/// whose main thread is blocked (they go on).
private final class Heartbeat: @unchecked Sendable {
    private let lock = NSLock()
    private var last = Date()
    private var missed: TimeInterval = 0
    private var stopped = false

    init() {
        let thread = Thread { [self] in while tick() { Thread.sleep(forTimeInterval: 0.1) } }
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    private func tick() -> Bool {
        lock.lock(); defer { lock.unlock() }
        missed += gap(); last = Date()
        return !stopped
    }
    private func gap() -> TimeInterval { let late = Date().timeIntervalSince(last); return late >= 1 ? late : 0 }

    /// Seconds without a tick so far, in gaps of a second or more, the present one included.
    var frozen: TimeInterval { lock.lock(); defer { lock.unlock() }; return missed + gap() }
    func stop() { lock.lock(); stopped = true; lock.unlock() }
}

/// CI machines can freeze for longer than a whole wait, so a stall in which the heartbeat stopped too
/// doesn't count against it, up to 30 s in all (a test gets 60 s by default). Any other stall does.
@MainActor
func waitUntil(_ message: String = "condition", timeout: TimeInterval = 5,
               file: StaticString = #filePath, line: UInt = #line, _ condition: () -> Bool) async throws {
    let heartbeat = Heartbeat()
    defer { heartbeat.stop() }
    let start = Date()
    var looked = start, frozen: TimeInterval = 0, excused: TimeInterval = 0, stalls = ""
    while !condition() {
        let now = Date(), total = heartbeat.frozen, late = now.timeIntervalSince(looked)
        if late >= 1 {
            let machine = min(late, total - frozen), app = late - machine
            var stall = String(format: "; stalled %.1f s: machine frozen %.1f s", late, machine)
            if app >= 1 { stall += String(format: ", app's main thread blocked %.1f s", app) }
            if excused + machine > 30 { stall += ", over the 30 s a wait may leave out" }
            excused = min(30, excused + machine)
            stalls += stall
            print("wait for \(message)\(stall)")
        }
        looked = now; frozen = total
        guard now.timeIntervalSince(start) < timeout + excused else { break }
        try await Task.sleep(nanoseconds: 10_000_000)
    }
    XCTAssertTrue(condition(), "deadline: \(message)\(stalls)", file: file, line: line)
}

func hostView(_ id: String, _ label: String, phase: String = "ready", lifecycle: Lifecycle = .background,
              auth: String = "paired", sync: String = "empty") -> HostView {
    HostView(host_id: id, label: label, https_url: nil, runtime_id: nil, instance_id: nil, phase: phase,
             lifecycle: lifecycle, auth_state: auth, sync_state: sync, capabilities: [], scopes: [],
             retry_at_ms: nil, trust_proposal: nil, update_required: false, error: nil)
}

private final class FixtureMarker {}

/// Real K-09 core projections (see Fixtures/k09-*.json and the Android fixture README).
enum K09 {
    private static func read<T: Decodable>(_ name: String) -> T {
        guard let url = Bundle(for: FixtureMarker.self).url(forResource: "k09-\(name)", withExtension: "json"),
              let data = try? Data(contentsOf: url), let value = try? JSONDecoder().decode(T.self, from: data) else {
            fatalError("missing k09 fixture")
        }
        return value
    }
    static var homeLive: HomeQuery { read("home-live") }
    static var workspacesLive: WorkspacesQuery { read("workspaces-live") }
}

final class NullTransport: CoreTransport {
    func execute(_ effect: Effect, emit: @escaping (Event) -> Void) {}
    func stop() {}
}

func encoded<T: Encodable>(_ value: T) throws -> Data { try JSONEncoder().encode(value) }

/// Whether `change` makes SwiftUI draw a view again whose body reads what `body` reads.
@MainActor
func redraws(_ body: () -> Void, after change: () throws -> Void) rethrows -> Bool {
    final class Flag: @unchecked Sendable { var set = false }
    let drawn = Flag()
    withObservationTracking(body) { drawn.set = true }
    try change()
    return drawn.set
}

/// SwiftUI builds its accessibility tree only for assistive clients. Turns automation on (or off)
/// like UI-test tools do, so a test can find SwiftUI controls and press them (simulator test host only).
func setAccessibilityAutomation(_ enabled: Bool) {
    guard let lib = dlopen("/usr/lib/libAccessibility.dylib", RTLD_NOW),
          let symbol = dlsym(lib, "_AXSSetAutomationEnabled") else { return }
    unsafeBitCast(symbol, to: (@convention(c) (Int32) -> Void).self)(enabled ? 1 : 0)
}
