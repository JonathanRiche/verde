import Foundation
import Observation

private struct QuestionResult<T: Decodable>: Decodable { let data: T }
private struct QuestionList: Decodable { let items: [UserQuestionCard] }

extension PairingModel {
    var questionsReady: Bool {
        guard let row else { return false }
        return row.auth_state == "paired" && row.phase == "ready" && row.lifecycle == .foreground
            && row.capabilities.contains("chat.questions.v1") && row.scopes.contains("chat:read")
    }

    /// Read only the result keyed by this operation, including when list and answer overlap.
    private func questionResult<T: Decodable>(_ event: Event, intent: String) async throws -> T {
        guard questionsReady, let host else { throw CoreBridgeError.closed }
        try await host.send(event)
        let deadline = ContinuousClock.now.advanced(by: .seconds(20))
        while !Task.isCancelled && questionsReady && ContinuousClock.now < deadline {
            let seq = store.currentApplySeq
            if let op = store.operations?.data?.items.first(where: { $0.intent_id == intent }), op.state != "pending" {
                guard op.state == "succeeded" else { throw CoreBridgeError.invalidOutput }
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
        throw CoreBridgeError.closed
    }

    func listQuestions(thread: String?) async throws -> [UserQuestionCard] {
        let intent = UUID().uuidString
        let event = EventQuestionList(now_ms: 0, wall_time_ms: 0, intent_id: intent, thread_id: thread)
        let result: QuestionList = try await questionResult(.question_list(event), intent: intent)
        return result.items
    }

    func answerQuestion(_ card: UserQuestionCard, answers: [UserQuestionCard.Answer]) async throws -> UserQuestionCard {
        let intent = UUID().uuidString
        let event = EventQuestionAnswer(now_ms: 0, wall_time_ms: 0, intent_id: intent, id: card.id,
            answers: answers.map { QuestionResponse(id: $0.id, selected: $0.selected ?? [], other: $0.other, text: $0.text) })
        let result: UserQuestionCard = try await questionResult(.question_answer(event), intent: intent)
        guard result.id == card.id, result.thread_id == card.thread_id, result.workspace_id == card.workspace_id,
              result.turn_id == card.turn_id, result.status == "resolved" else { throw CoreBridgeError.invalidOutput }
        return result
    }
}

/// One per paired host for Needs you, and one per visible transcript for history.
@MainActor @Observable
final class QuestionFeed {
    private(set) var cards: [UserQuestionCard] = []
    private(set) var sending: Set<String> = []
    private(set) var failed: Set<String> = []
    @ObservationIgnored private var generation = 0

    func reset() {
        generation += 1
        cards = []
        sending = []
        failed = []
    }

    func watch(_ session: PairingModel, workspace: String? = nil, thread: String? = nil) async {
        while !Task.isCancelled && session.questionsReady {
            let before = generation
            if let list = try? await session.listQuestions(thread: thread),
               !Task.isCancelled, session.questionsReady, before == generation {
                let next = list.filter { card in
                    if let thread { return card.thread_id == thread && card.workspace_id == workspace }
                    return card.open
                }
                if cards != next {
                    cards = next
                    failed.formIntersection(next.filter(\.open).map(\.id))
                }
                if let action = session.questionAction, action.thread == thread, action.workspace == workspace {
                    session.questionAction = nil
                    if let card = next.first(where: { $0.id == action.cardID }), let answer = action.answer(for: card) {
                        submit(card, answers: [answer], session: session)
                    }
                }
            }
            // The core exposes a snapshot, not a subscription. Push and local answers also
            // invalidate this task immediately. SwiftUI cancels it when the surface disappears.
            do { try await Task.sleep(for: .seconds(thread == nil ? 20 : 8)) } catch { return }
        }
    }

    func submit(_ card: UserQuestionCard, answers: [UserQuestionCard.Answer], session: PairingModel) {
        guard session.questionsReady, session.row?.scopes.contains("chat:write") == true,
              card.open, cards.contains(card), sending.insert(card.id).inserted else { return }
        failed.remove(card.id)
        Task {
            let result = try? await session.answerQuestion(card, answers: answers)
            guard sending.remove(card.id) != nil else { return }
            generation += 1
            if let result {
                if self === session.questions { cards.removeAll { $0.id == card.id } }
                else if let index = cards.firstIndex(of: card) { cards[index] = result }
            } else { failed.insert(card.id) }
            session.questionRevision += 1
        }
    }
}
