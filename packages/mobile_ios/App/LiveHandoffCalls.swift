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
/// Also decides when the model is asked to go on after its tool calls: once, when the response that
/// made them is over and every call has its result. An earlier or second request is refused, and no
/// response would ever answer it.
@MainActor
final class LiveResponseGate {
    private var active = false
    private var pending = 0
    private var calls = 0
    private var ask: [String] = []
    var isIdle: Bool { !active && pending == 0 && calls == 0 && ask.isEmpty }
    func requested() { pending += 1 }
    func started() { if !active { if pending > 0 { pending -= 1 }; active = true } }
    func finished() { if active { active = false } else if pending > 0 { pending -= 1 } }
    func cancelRequested() { if pending > 0 { pending -= 1 } }
    /// The model called a tool; `answered` or `dropped` follows.
    func called() { calls += 1 }
    /// The call's result is sent. `next` asks the model to go on (`takeAsk`). Without it (Gemini) the
    /// model goes on by itself: in the turn it still has open, else in one new turn.
    func answered(next: [String]) {
        dropped()
        if !next.isEmpty { ask = next } else if !active { pending = max(pending, 1) }
    }
    /// The call gets no result here (a repeat, or a failed write).
    func dropped() { if calls > 0 { calls -= 1 } }
    /// The messages that ask the model to go on, once they are due; they count as requested.
    func takeAsk() -> [String] {
        guard !active, pending == 0, calls == 0, !ask.isEmpty else { return [] }
        defer { ask = [] }
        requested()
        return ask
    }
    func reset() { active = false; pending = 0; calls = 0; ask = [] }
}
