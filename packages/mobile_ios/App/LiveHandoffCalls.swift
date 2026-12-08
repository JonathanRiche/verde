import Foundation

/// Replayed provider function calls share one handoff, including while its acceptance is pending.
@MainActor
final class LiveHandoffCalls {
    private var calls: [String: Task<String, Never>] = [:]
    func result(id: String, work: @escaping @MainActor () async -> String) async -> String {
        if id.isEmpty { return await work() }
        if let task = calls[id] { return await task.value }
        let task = Task { await work() }
        calls[id] = task
        return await task.value
    }
    func clear() { calls.values.forEach { $0.cancel() }; calls = [:] }
}

/// Keep findings behind the acknowledgement, including the gap before response.created.
@MainActor
final class LiveResponseGate {
    private var active = false
    private var pending = 0
    var isIdle: Bool { !active && pending == 0 }
    func requested() { pending += 1 }
    func started() { if !active { if pending > 0 { pending -= 1 }; active = true } }
    func finished() { if active { active = false } else if pending > 0 { pending -= 1 } }
    func cancelRequested() { if pending > 0 { pending -= 1 } }
    func reset() { active = false; pending = 0 }
}
