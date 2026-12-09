import XCTest
@testable import VerdeApp

final class ThreadViewCacheTests: XCTestCase {
    private let selector = "thread:fixture"

    private func bytes(_ full: ThreadQuery, from: Int? = nil, digest: String = "history") throws -> Data {
        let encoded = try JSONEncoder().encode(full)
        guard let from else { return encoded }
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        var view = try XCTUnwrap(object["data"] as? [String: Any])
        let rows = try XCTUnwrap(view["rows"] as? [[String: Any]])
        view["rows"] = Array(rows.dropFirst(from))
        view["live_from"] = from
        view["prefix_digest"] = digest
        object["data"] = view
        return try JSONSerialization.data(withJSONObject: object)
    }

    func testTimedMarkdownPagesReuseSavedRowsAndMatchFullView() throws {
        var full = SharedFixtures.thread("d06", "thread-streaming")
        let saved = ChatRow(id: "history", role: "assistant", body: String(repeating: "saved ", count: 100_000))
        full.data!.rows = [saved, ChatRow(id: "live", role: "assistant", body: "", delivery: "streaming")]
        let parts = ["# Heading\n\n", "**Bold** and `code` ", "[link](https://example.test).\n\n", "- One\n- Two\n\n", "```swift\nlet n = 42\n```\n", "Final 🌱"]
        var cache = ThreadViewCache()
        var fullReads = 0
        for (i, part) in parts.enumerated() {
            full.revision = String(i + 1)
            full.data!.rows[1].body += part
            let complete = try bytes(full)
            let suffix = try bytes(full, from: 1)
            let result = try cache.read(selector) { name in
                if name == self.selector { fullReads += 1; return complete }
                XCTAssertEqual(name, "thread_live:fixture")
                return suffix
            }
            XCTAssertEqual(try JSONSerialization.jsonObject(with: JSONEncoder().encode(result.query)) as? NSDictionary,
                           try JSONSerialization.jsonObject(with: complete) as? NSDictionary)
            if i > 0 { XCTAssertLessThan(result.bytes.count, 10_000) }
        }
        XCTAssertEqual(fullReads, 1)
    }

    func testChangedHistoryAndReconnectNeverReuseAnInvalidPrefix() throws {
        var full = SharedFixtures.thread("d06", "thread-streaming")
        full.data!.rows = [ChatRow(id: "saved", role: "user", body: "original"), ChatRow(id: "live", role: "assistant", body: "Hi")]
        var cache = ThreadViewCache()
        var reads = 0
        func read(_ digest: String, from: Int = 1) throws -> ThreadSnapshot {
            let complete = try bytes(full)
            let suffix = try bytes(full, from: from, digest: digest)
            return try cache.read(selector) { name in
                if name == self.selector { reads += 1; return complete }
                return suffix
            }
        }
        _ = try read("one")
        full.data!.rows[0].body = "changed while disconnected"
        full.data!.rows[1].body = "Hi again"
        XCTAssertEqual(try read("two").query.data?.rows[0].body, "changed while disconnected")
        XCTAssertEqual(reads, 2)
        XCTAssertEqual(try read("two").query.data?.rows.map(\.body), ["changed while disconnected", "Hi again"])
        XCTAssertEqual(reads, 2)
        // A new persisted/live split invalidates the base even if the digest string matches.
        XCTAssertEqual(try read("two", from: 2).query.data?.rows.count, 2)
        XCTAssertEqual(reads, 3)
        cache.clear()
        _ = try read("two", from: 2)
        XCTAssertEqual(reads, 4)
    }

    func testLiveFromZeroSkipsRedundantFullThreadRead() throws {
        var full = SharedFixtures.thread("d06", "thread-streaming")
        full.data!.rows = [ChatRow(id: "live", role: "assistant", body: "Turn 1 live", delivery: "streaming")]
        var cache = ThreadViewCache()
        var fullReads = 0
        let suffix = try bytes(full, from: 0, digest: "empty")
        let result = try cache.read(selector) { name in
            if name == self.selector { fullReads += 1; return try self.bytes(full) }
            XCTAssertEqual(name, "thread_live:fixture")
            return suffix
        }
        XCTAssertEqual(fullReads, 0)
        XCTAssertEqual(result.query.data?.rows.map(\.body), ["Turn 1 live"])
    }
}
