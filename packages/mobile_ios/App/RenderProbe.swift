import Foundation

/// How often a view's body ran, for the typing tests. Off unless a test starts it and compiled out
/// of Release. It holds view names and counts, never content.
enum RenderProbe {
    #if DEBUG
    @MainActor private static var counts: [String: Int]?
    @MainActor static func start() { counts = [:] }
    @MainActor static func stop() -> [String: Int] {
        defer { counts = nil }
        return counts ?? [:]
    }
    #endif

    /// `let _ = RenderProbe.hit("Name")` in a view's body.
    @inline(__always) @MainActor static func hit(_ name: StaticString) {
        #if DEBUG
        if counts != nil { counts?["\(name)", default: 0] += 1 }
        #endif
    }
}
