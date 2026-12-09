import Foundation

/// Immutable publication: saved rows keep their decoded storage while only live rows cross the
/// native boundary. A changed split/digest always falls back to a complete thread read.
final class ThreadSnapshot: @unchecked Sendable {
    let query: ThreadQuery
    let bytes: Data
    init(query: ThreadQuery, bytes: Data) { self.query = query; self.bytes = bytes }
}

struct ThreadViewCache {
    private struct Base {
        let rows: [ChatRow]
        let from: Int
        let digest: String
    }
    private struct Metadata: Decodable {
        struct View: Decodable { let live_from: Int; let prefix_digest: String }
        let data: View?
    }
    private var bases: [String: Base] = [:]

    mutating func read(_ selector: String, query: (String) throws -> Data) throws -> ThreadSnapshot {
        let liveSelector = "thread_live:" + String(selector.dropFirst("thread:".count))
        let decoder = JSONDecoder()
        let liveBytes = try query(liveSelector)
        let metadata = try? decoder.decode(Metadata.self, from: liveBytes).data
        if let metadata, let base = bases[selector], base.from == metadata.live_from,
           base.digest == metadata.prefix_digest,
           var live = try? decoder.decode(ThreadQuery.self, from: liveBytes), var view = live.data {
            view.rows = base.rows + view.rows
            live.data = view
            return ThreadSnapshot(query: live, bytes: liveBytes)
        }
        // When `live_from == 0` (e.g. a Turn #1 running thread with no committed rows), the
        // `thread_live:` answer already carries every row; skip the redundant full `thread:` read.
        if let metadata, metadata.live_from == 0,
           let live = try? decoder.decode(ThreadQuery.self, from: liveBytes), live.data != nil {
            bases[selector] = Base(rows: [], from: 0, digest: metadata.prefix_digest)
            return ThreadSnapshot(query: live, bytes: liveBytes)
        }
        let bytes = try query(selector)
        let full = try decoder.decode(ThreadQuery.self, from: bytes)
        if let metadata, let rows = full.data?.rows, metadata.live_from >= 0, metadata.live_from <= rows.count {
            bases[selector] = Base(rows: Array(rows.prefix(metadata.live_from)), from: metadata.live_from, digest: metadata.prefix_digest)
        } else { bases.removeValue(forKey: selector) }
        return ThreadSnapshot(query: full, bytes: bytes)
    }

    mutating func clear() { bases.removeAll() }
}
