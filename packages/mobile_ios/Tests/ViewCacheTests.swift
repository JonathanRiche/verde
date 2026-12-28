import XCTest
@testable import VerdeApp

@MainActor
final class ViewCacheTests: XCTestCase {
    private var directory: URL!
    private var keys = MemoryStorage()

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("cache-\(UUID().uuidString)")
    }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: directory) }

    private func views() throws -> CachedViews {
        CachedViews(saved_at_ms: 1, home: try XCTUnwrap(K09.homeLive.data), workspaces: try XCTUnwrap(K09.workspacesLive.data))
    }

    func testEncryptedBoundHostScopedAndExcludedFromBackup() throws {
        let cache = ViewCache(directory: directory, keys: keys)
        var value = try views()
        let workspace = try XCTUnwrap(value.workspaces.items.first)
        value.workspaces.items = (0..<(ViewCache.maxItems + 5)).map { index in
            var copy = workspace
            copy.workspace_id = "w\(index)"
            // Exercise the item limit independently of the encoded byte limit.
            if index > 0 {
                copy.threads = []
                copy.panes = []
            }
            return copy
        }
        value.workspaces.history.next_cursor = "cursor"
        XCTAssertTrue(cache.save("alpha", value))
        let loaded = try XCTUnwrap(cache.load("alpha"))
        XCTAssertEqual(loaded.workspaces.items.count, ViewCache.maxItems)
        XCTAssertNil(loaded.workspaces.history.next_cursor)
        XCTAssertEqual(loaded.home.items.count, 3)

        let file = directory.appendingPathComponent("alpha.views")
        let sealed = try Data(contentsOf: file)
        // Titles and paths never reach disk in plaintext.
        XCTAssertNil(sealed.range(of: Data("Fixture workspace".utf8)))
        XCTAssertNil(sealed.range(of: Data("/tmp/k09-fixture-project".utf8)))
        XCTAssertEqual(try file.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        XCTAssertEqual(try keys.get(ViewCache.keyName)?.count, 32)

        // A file moved to another host's slot fails authentication and is discarded.
        let beta = directory.appendingPathComponent("beta.views")
        try sealed.write(to: beta)
        XCTAssertNil(cache.load("beta"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: beta.path))

        // Without this device's key the file is unreadable.
        XCTAssertNil(ViewCache(directory: directory, keys: MemoryStorage()).load("alpha"))

        cache.clear("alpha")
        XCTAssertNil(cache.load("alpha"))
        XCTAssertFalse(cache.save("../escape", value))
    }

    /// 40 workspaces of 50 chats each: far over the limit, as on a busy computer.
    func testABusyComputersListIsShortenedUntilItFits() throws {
        let cache = ViewCache(directory: directory, keys: keys)
        var value = try views()
        let workspace = try XCTUnwrap(value.workspaces.items.first)
        let model = try XCTUnwrap(workspace.threads.first)
        var pane = try XCTUnwrap(workspace.panes.first)
        value.workspaces.items = (0..<40).map { w in
            var copy = workspace
            copy.workspace_id = "w\(w)"
            copy.open = w >= 20
            copy.recency_rank = UInt32(w)
            copy.threads = (0..<50).map { t in
                var thread = model
                thread.workspace_id = "w\(w)"
                thread.thread_id = "t\(w)-\(t)"
                thread.title = "Long chat title number \(t) in workspace \(w) with extra description text"
                thread.archived = t < 10
                return thread
            }
            // The oldest chat is the one on screen.
            pane.thread_id = "t\(w)-49"
            copy.panes = [pane]
            return copy
        }
        XCTAssertGreaterThan(try JSONEncoder().encode(ViewCache.bounded(value)).count, ViewCache.maxBytes)
        XCTAssertTrue(cache.save("alpha", value))
        let loaded = try XCTUnwrap(cache.load("alpha"))
        XCTAssertLessThanOrEqual(try JSONEncoder().encode(loaded).count, ViewCache.maxBytes)
        // Open workspaces lead, each with the chat on screen first, and without archived chats.
        let first = try XCTUnwrap(loaded.workspaces.items.first)
        XCTAssertEqual(first.workspace_id, "w20")
        XCTAssertEqual(first.panes.count, 1)
        XCTAssertEqual(first.threads.first?.thread_id, "t20-49")
        XCTAssertGreaterThan(first.threads.count, 1)
        XCTAssertTrue(loaded.workspaces.items.allSatisfy { $0.threads.allSatisfy { !$0.archived } })
        XCTAssertTrue(loaded.workspaces.items.filter { !$0.open }.allSatisfy { $0.threads.isEmpty && $0.panes.isEmpty })
        XCTAssertTrue(loaded.workspaces.history.items.isEmpty)
    }

    func testOversizedAndCorruptEntriesAreDiscarded() throws {
        let cache = ViewCache(directory: directory, keys: keys)
        var value = try views()
        let pane = try XCTUnwrap(value.home.items.first)
        value.home.items = (0..<ViewCache.maxItems).map { index in
            var copy = pane
            copy.id = "p\(index)"
            copy.title = String(repeating: "x", count: 4096)
            return copy
        }
        XCTAssertFalse(cache.save("alpha", value))
        XCTAssertNil(cache.load("alpha"))

        XCTAssertTrue(cache.save("alpha", try views()))
        try Data("{not sealed".utf8).write(to: directory.appendingPathComponent("alpha.views"))
        XCTAssertNil(cache.load("alpha"))
    }
}
