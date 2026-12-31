import Foundation
import Observation
import OSLog

private struct QuestionResult<T: Decodable>: Decodable { let data: T }
private struct QuestionList: Decodable { let items: [UserQuestionCard] }

/// Why a question read failed, beyond the bridge's own errors.
enum QuestionReadError: Error, Equatable {
    /// The host stayed ready but the operation never settled before the deadline.
    case timeout
    /// The core settled the operation as something other than `succeeded` (with its error code).
    case operation(state: String, code: String?)
}

/// Question reads stay quiet in the UI (the next poll retries), but a failing feed must show in the
/// device log. Only the failure kind is logged: never ids, titles, hosts or payloads. Repeats of one
/// kind are throttled so a broken host's polling can't flood the log. Expected outcomes (the host
/// went away, the surface disappeared) are not failures.
enum QuestionLog {
    private static let logger = Logger(subsystem: "dev.verdeai.app", category: "questions")
    private static let repeatInterval: TimeInterval = 60
    private static var last: String?
    private static var lastAt = Date.distantPast
    static var sink: (String) -> Void = { message in logger.warning("\(message, privacy: .public)") }

    /// nil when the error is an expected stop rather than a failure.
    static func kind(_ error: Error) -> String? {
        switch error {
        case is CancellationError, CoreBridgeError.closed: return nil
        case QuestionReadError.timeout: return "timeout"
        case QuestionReadError.operation(let state, let code): return "operation_" + state + (code.map { ":" + $0 } ?? "")
        case CoreBridgeError.rejected: return "rejected"
        case CoreBridgeError.invalidOutput: return "invalid_output"
        case CoreBridgeError.status: return "native_status"
        case is DecodingError: return "decode"
        default: return "bridge"
        }
    }

    static func failure(_ operation: String, _ error: Error, now: Date = Date()) {
        guard let kind = kind(error) else { return }
        failure(operation, kind: kind, now: now)
    }

    static func failure(_ operation: String, kind: String, now: Date = Date()) {
        let key = operation + ":" + kind
        if key == last && now.timeIntervalSince(lastAt) < repeatInterval { return }
        last = key
        lastAt = now
        sink(operation + " failed kind=" + kind)
    }

    static func reset() { last = nil; lastAt = .distantPast }
}

extension PairingModel {
    var supportsQuestions: Bool { row?.capabilities.contains("chat.questions.v1") == true }

    var questionsReady: Bool {
        guard let row else { return false }
        return row.auth_state == "paired" && row.phase == "ready" && row.lifecycle == .foreground
            && supportsQuestions && row.scopes.contains("chat:read")
    }

    /// Read only the result keyed by this operation, including when list and answer overlap.
    private func questionResult<T: Decodable>(_ event: Event, intent: String) async throws -> T {
        guard questionsReady, let host else { throw CoreBridgeError.closed }
        try await host.send(event)
        let deadline = ContinuousClock.now.advanced(by: .seconds(20))
        while !Task.isCancelled && questionsReady && ContinuousClock.now < deadline {
            let seq = store.currentApplySeq
            if let op = store.operations?.data?.items.first(where: { $0.intent_id == intent }), op.state != "pending" {
                guard op.state == "succeeded" else {
                    // The host's own code is the precise one (`not_found`, `scope_changed`).
                    throw QuestionReadError.operation(state: op.state, code: op.error?.rpc_code ?? op.error?.code)
                }
                let data = try await host.query("questions:" + intent)
                return try JSONDecoder().decode(QuestionResult<T>.self, from: data).data
            }
            await withTaskGroup(of: Void.self) { group in
                let store = self.store
                group.addTask { await store.waitForNextApply(after: seq) }
                group.addTask { try? await Task.sleep(until: deadline, clock: .continuous) }
                _ = await group.next()
                group.cancelAll()
            }
        }
        if Task.isCancelled { throw CancellationError() }
        if questionsReady && ContinuousClock.now >= deadline { throw QuestionReadError.timeout }
        throw CoreBridgeError.closed
    }

    func listQuestions(thread: String?) async throws -> [UserQuestionCard] {
        let intent = UUID().uuidString
        let event = EventQuestionList(now_ms: 0, wall_time_ms: 0, intent_id: intent, thread_id: thread)
        let result: QuestionList = try await questionResult(.question_list(event), intent: intent)
        return result.items
    }

    /// This host keeps standing "let <companion> decide" preferences.
    var supportsDelegation: Bool { row?.capabilities.contains("companion.delegation.v1") == true }

    /// This phone may answer here right now.
    var canAnswerQuestions: Bool { questionsReady && row?.scopes.contains("chat:write") == true }

    /// `remember` goes only with `delegate`, and only when the user ticked the box: it is the scope
    /// of the card's own offer, unchanged.
    func answerQuestion(_ card: UserQuestionCard, answers: [UserQuestionCard.Answer],
                        action: UserQuestionCard.Action?, remember: QuestionRemember? = nil) async throws -> UserQuestionCard {
        let intent = UUID().uuidString
        var event = EventQuestionAnswer(now_ms: 0, wall_time_ms: 0, intent_id: intent, id: card.id,
            answers: answers.map { QuestionResponse(id: $0.id, selected: $0.selected ?? [], other: $0.other, text: $0.text) })
        event.action = action?.rawValue
        event.remember = action == .delegate ? remember : nil
        let result: UserQuestionCard = try await questionResult(.question_answer(event), intent: intent)
        guard card.accepts(result, action: action) else { throw CoreBridgeError.invalidOutput }
        return result
    }
}

/// One per paired host for Needs you, and one per visible transcript for history.
@MainActor @Observable
final class QuestionFeed {
    private(set) var cards: [UserQuestionCard] = []
    private(set) var sending: Set<String> = []
    private(set) var failed: Set<String> = []
    /// Why, for the cards in `failed` (the host's feed keeps it, like `sending`).
    private(set) var failures: [String: QuestionFailure] = [:]
    /// True once a list arrived in this session; until then the host's own counts stand in.
    private(set) var loaded = false
    /// The last read failed: the cards stay, but nothing can be sent from them.
    private(set) var stale = false
    /// "Already answered: <title>": what the user tried to answer was settled elsewhere first.
    private(set) var notice: String?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var watchedWorkspace: String?
    @ObservationIgnored private var watchedThread: String?

    // The host owns submission state for every surface. Keep only weak links to its
    // transcript feeds so answers also retire cards in cached companion chats.
    private struct Transcript {
        weak var feed: QuestionFeed?
    }
    @ObservationIgnored private var transcripts: [Transcript] = []

    @ObservationIgnored private weak var inbox: QuestionFeed?

    /// The transcript model and its SwiftUI watcher can attach in either order.
    func bind(to session: PairingModel?) {
        guard let hostFeed = session?.questions else { reset(); return }
        guard self !== hostFeed, inbox !== hostFeed else { return }
        reset()
        inbox = hostFeed
        hostFeed.transcripts.removeAll { $0.feed == nil }
        hostFeed.transcripts.append(Transcript(feed: self))
    }

    func reset() {
        inbox?.transcripts.removeAll { $0.feed == nil || $0.feed === self }
        inbox = nil
        for transcript in transcripts { transcript.feed?.reset() }
        transcripts.removeAll()
        generation += 1
        watchedWorkspace = nil
        watchedThread = nil
        cards = []
        sending = []
        failed = []
        failures = [:]
        loaded = false
        stale = false
        notice = nil
    }

    func clearNotice() { if notice != nil { notice = nil } }

    func watch(_ session: PairingModel, workspace: String? = nil, thread: String? = nil) async {
        guard !Task.isCancelled else { return }
        bind(to: session)
        watchedWorkspace = workspace
        watchedThread = thread
        while !Task.isCancelled && session.questionsReady && (self === session.questions || inbox === session.questions) {
            let before = generation
            let revision = session.questionRevision
            let started = Date()
            let list: [UserQuestionCard]?
            do { list = try await session.listQuestions(thread: thread) } catch {
                // Stay quiet in the UI (the next poll retries) but leave a trace of why the feed is empty.
                QuestionLog.failure("question_list", error)
                list = nil
                if !Task.isCancelled, !(error is CancellationError), !stale { stale = true }
            }
            if let list, !Task.isCancelled, session.questionsReady, before == generation, revision == session.questionRevision {
                let next = list.filter { card in
                    if let thread {
                        return (card.open || card.status == "resolved") && card.contextThread == thread && card.workspace_id == workspace
                    }
                    return card.open
                }
                if thread == nil {
                    let active = Set(next.map(\.id))
                    let retired = Set(cards.map(\.id)).subtracting(active)
                    if !retired.isEmpty {
                        for transcript in transcripts { transcript.feed?.retire(retired) }
                    }
                    // Every write redraws the rows, also one that changes nothing.
                    if !failed.isSubset(of: active) {
                        failed.formIntersection(active)
                        failures = failures.filter { active.contains($0.key) }
                    }
                    // Only a whole-host read can retire delivered notices. A notice delivered after
                    // this read began may be for a question the read did not see yet.
                    if let host = session.row?.host_id {
                        QuestionNotices.remove(host: host, deliveredBefore: started) { !active.contains($0) }
                    }
                }
                if cards != next { cards = next }
                if !loaded { loaded = true }
                if stale { stale = false }
                if let action = session.questionAction, action.thread == thread, action.workspace == workspace {
                    session.questionAction = nil
                    if let card = next.first(where: { $0.id == action.cardID }), let answer = action.answer(for: card) {
                        submit(card, answers: [answer], session: session)
                    }
                }
            }
            // The core exposes a snapshot, not a subscription. Push and local answers also
            // invalidate this task immediately. SwiftUI cancels it when the surface disappears.
            do { try await Task.sleep(for: .seconds(thread == nil && cards.isEmpty ? 20 : 8)) } catch { return }
        }
    }

    func submit(_ card: UserQuestionCard, answers: [UserQuestionCard.Answer] = [],
                action: UserQuestionCard.Action? = nil, remember: QuestionRemember? = nil, session: PairingModel) {
        let inbox = session.questions
        guard session.canAnswerQuestions, !stale,
              (self === inbox || self.inbox === inbox), card.open, cards.contains(card),
              action.map({ card.supportedActions.contains($0) && answers.isEmpty }) ?? !answers.isEmpty,
              inbox.sending.insert(card.id).inserted else { return }
        inbox.failed.remove(card.id)
        inbox.failures[card.id] = nil
        inbox.clearNotice()
        Task {
            var result: UserQuestionCard?
            var failure = QuestionFailure.unconfirmed
            var elsewhere = false
            do { result = try await session.answerQuestion(card, answers: answers, action: action, remember: remember) }
            catch QuestionReadError.operation(_, let code?) where code == "scope_changed" { failure = .scopeChanged }
            catch QuestionReadError.operation(_, let code?) where QuestionFailure.maybeAnswered.contains(code) {
                // One code covers "closed" and "not now"; the list tells which.
                if let open = try? await session.listQuestions(thread: nil) {
                    elsewhere = !open.contains { $0.id == card.id && $0.open }
                }
            } catch {}
            guard inbox.sending.remove(card.id) != nil else { return }
            if elsewhere {
                inbox.settledElsewhere(card)
            } else if let result {
                if let host = session.row?.host_id {
                    let closed = result.id
                    QuestionNotices.remove(host: host) { $0 == closed }
                }
                inbox.finish(result, history: false)
                for transcript in inbox.transcripts { transcript.feed?.finish(result, history: true) }
            } else {
                inbox.failed.insert(card.id)
                inbox.failures[card.id] = failure
            }
            // A failed or timed-out operation only refreshes the authoritative lists.
            session.questionRevision += 1
        }
    }

    /// A fresh inbox can retire a moved or unlinked request even while its
    /// transcript is cached. Keep resolved history and invalidate older reads.
    private func retire(_ ids: Set<String>) {
        generation += 1
        cards.removeAll { $0.open && ids.contains($0.id) }
    }

    /// Another device answered first: the card leaves every open list and the user is told once.
    private func settledElsewhere(_ card: UserQuestionCard) {
        retire([card.id])
        for transcript in transcripts { transcript.feed?.retire([card.id]) }
        notice = "Already answered: " + card.heading
    }

    private func finish(_ result: UserQuestionCard, history: Bool) {
        generation += 1
        if let index = cards.firstIndex(where: { $0.id == result.id }) {
            if history && result.status == "resolved" { cards[index] = result }
            else { cards.remove(at: index) }
        } else if history && result.status == "resolved" &&
                    watchedWorkspace == result.workspace_id && watchedThread == result.contextThread {
            cards.append(result)
        }
    }
}
