import XCTest
@testable import VerdeApp

/// The unified "Needs you": one count and one list over every paired host, and the cue for a new
/// question. Pure rules only; no live host.
final class NeedsYouTests: XCTestCase {
    private func question(_ id: String, companion: String? = "Moss", title: String = "Pick", at: Int64? = 1_000,
                          status: String = "open", quiet: Bool? = nil) -> UserQuestionCard {
        UserQuestionCard(id: id, thread_id: "t-" + id, workspace_id: "w", turn_id: "turn", title: title, status: status,
                         questions: [], answers: nil, companion_id: companion?.lowercased(), companion_name: companion,
                         created_at_ms: at, quiet: quiet)
    }

    private func card(_ kind: String, _ id: String, thread: String = "", turn: String = "", call: String = "",
                      at: Int64 = 1, host: CompanionLinkHost? = nil) -> CompanionNeedsYouCard {
        CompanionNeedsYouCard(kind: kind, id: id, companion_id: "moss", workspace_id: "w", thread_id: thread, turn_id: turn,
                              call_id: call, host: host, created_at_ms: at)
    }

    private func chat(_ thread: String, owned: Bool = false) -> NeedsYouApproval {
        NeedsYouApproval(workspaceID: "w", threadID: thread, title: "Chat " + thread, owned: owned)
    }

    private func host(_ id: String = "a", runtime: String? = nil) -> NeedsYouHost {
        NeedsYouHost(id: id, label: id.uppercased(), runtimeID: runtime ?? "rt-" + id)
    }

    // MARK: Count

    func testTheCountIsTheUnionNotTheLargerList() {
        var one = host()
        one.questions = [question("q1"), question("q2")]
        one.cards = [card("approval", "c1", thread: "crew", turn: "u", call: "x"), card("routine_proposal", "c2")]
        one.approvals = [chat("crew"), chat("plain")]
        // Two questions, two cards and the one approval no card shows.
        XCTAssertEqual(needsYouCount([one]), 5)
        XCTAssertEqual(needsYouItems([one]).count, 5)
        XCTAssertEqual(needsYouCount([] as [NeedsYouHost]), 0)
    }

    func testWhatIsNotForTheUserIsNeverCounted() {
        var one = host()
        one.cards = [card("blocked", "b", thread: "t1"), card("budget", "g"), card("failed", "f"), card("decision", "d")]
        one.questions = [question("s", status: "snoozed"), question("r", status: "resolved"), question("x", status: "delegated")]
        XCTAssertEqual(needsYouCount([one]), 0)
        XCTAssertTrue(needsYouItems([one]).isEmpty)
        // Chats waiting for typed input belong to their own chat on a host with question cards.
        one.waiting = [chat("typed")]
        XCTAssertEqual(needsYouCount([one]), 0)
    }

    func testQuietQuestionsAreListedAndCounted() {
        var one = host()
        one.questions = [question("q", quiet: true)]
        XCTAssertEqual(needsYouCount([one]), 1)
    }

    func testTheSameIDOnTwoMachinesIsTwoQuestionsAndTwoPairingsAreOneMachine() {
        var a = host("a"), b = host("b"), again = host("a2", runtime: "rt-a")
        a.questions = [question("q")]
        b.questions = [question("q")]
        again.questions = [question("q")]
        XCTAssertEqual(needsYouCount([a, b, again]), 2)
        XCTAssertEqual(Set(needsYouItems([a, b, again]).map(\.id)).count, 2)
        // The pairing that can be answered now is the one used, wherever it is in the list.
        a.reach = .offline
        let row = needsYouItems([a, again]).first
        XCTAssertEqual(row?.host, "a2")
        XCTAssertEqual(row?.reach, .live)
    }

    func testOneApprovalReportedByTwoMachinesIsOne() {
        // The companion lives on `a`; its crew chat runs on `b`, which lists the same approval.
        var a = host("a"), b = host("b")
        a.cards = [card("approval", "c", thread: "crew", turn: "u", call: "x", host: CompanionLinkHost(runtime_id: "rt-b", label: "B"))]
        b.approvals = [chat("crew")]
        let inbox = needsYouInbox([b, a])
        XCTAssertEqual(inbox.total, 1)
        XCTAssertEqual(inbox.approvals.map(\.host), ["a"])
        // A chat with the same ID on the companion's own machine is another chat.
        a.approvals = [chat("crew")]
        XCTAssertEqual(needsYouCount([b, a]), 2)
    }

    func testBeforeTheListsArriveTheHostsOwnCountsStandIn() {
        var one = host()
        one.questionsLoaded = false
        one.cardsLoaded = false
        one.reported = 3
        XCTAssertEqual(needsYouCount([one]), 3)
        // An approval in a chat no companion owns isn't in the companions' count.
        one.approvals = [chat("mine"), chat("crew", owned: true)]
        XCTAssertEqual(needsYouCount([one]), 4)
        // Never below what is listed.
        one.reported = 0
        XCTAssertEqual(needsYouCount([one]), 2)
        // Once both lists are here, they alone count.
        one.reported = 9
        one.questionsLoaded = true
        one.cardsLoaded = true
        XCTAssertEqual(needsYouCount([one]), 2)
    }

    func testAnOlderHostIsCountedAndAnsweredThere() {
        var old = host()
        old.structured = false
        old.cardsLoaded = false
        old.reported = 2
        old.waiting = [chat("typed")]
        let inbox = needsYouInbox([old])
        XCTAssertEqual(inbox.total, 3)
        XCTAssertTrue(inbox.questions.isEmpty)
        XCTAssertEqual(inbox.onHost, [NeedsYouOnHost(host: "a", label: "A", count: 3, chat: chat("typed"))])
        // Its cards, once read: the decision is answered there, the approval here.
        old.cardsLoaded = true
        old.waiting = []
        old.cards = [card("decision", "d", thread: "owner"), card("approval", "c", thread: "crew", turn: "u", call: "x")]
        let read = needsYouInbox([old])
        XCTAssertEqual(read.total, 2)
        XCTAssertEqual(read.approvals.count, 1)
        XCTAssertEqual(read.onHost.first?.count, 1)
        XCTAssertEqual(read.onHost.first?.chat?.threadID, "owner")
    }

    func testStaleAndOfflineHostsKeepTheirRowsAndSaySo() {
        var one = host("a"), two = host("b")
        one.questions = [question("q")]
        one.reach = .stale
        two.reach = .offline
        let inbox = needsYouInbox([one, two])
        XCTAssertEqual(inbox.total, 1)
        XCTAssertEqual(inbox.questions.first?.reach, .stale)
        XCTAssertEqual(inbox.unreachable.map(\.host), ["a", "b"])
        XCTAssertEqual(inbox.unreachable.map(\.reach), [.stale, .offline])
    }

    // MARK: Order

    func testApprovalsComeFirstAndEachGroupIsOldestFirst() {
        var a = host("a"), b = host("b")
        a.questions = [question("new", at: 300), question("undated", at: nil), question("old", at: 100)]
        b.questions = [question("middle", at: 200)]
        a.cards = [card("workspace_request", "ask", at: 1), card("approval", "late", thread: "x", turn: "1", call: "1", at: 50)]
        b.cards = [card("approval", "early", thread: "y", turn: "2", call: "2", at: 40)]
        let inbox = needsYouInbox([a, b])
        XCTAssertEqual(inbox.questions.compactMap { $0.question?.id }, ["old", "middle", "new", "undated"])
        XCTAssertEqual(inbox.approvals.map(\.host), ["b", "a", "a"])
        XCTAssertEqual(inbox.approvals.map(\.isToolApproval), [true, true, false], "Tool approvals before requests about a companion")
        XCTAssertEqual(needsYouItems([a, b]).map(\.id), (inbox.approvals + inbox.questions).map(\.id))
    }

    func testBadgeAndSpokenCount() {
        XCTAssertNil(needsYouBadgeText(0))
        XCTAssertEqual(needsYouBadgeText(7), "7")
        XCTAssertEqual(needsYouBadgeText(120), "99+")
        XCTAssertEqual(needsYouButtonValue(0), "Nothing waiting")
        XCTAssertEqual(needsYouButtonValue(3), "3 waiting")
    }

    // MARK: Cue

    private func cue(_ state: inout QuestionCueState, _ hosts: [NeedsYouHost], enabled: Bool = true,
                     onScreen: Set<String> = []) -> QuestionCue? {
        freshQuestionCue(&state, hosts: hosts, enabled: enabled) { onScreen.contains($0.question?.id ?? "") }
    }

    func testTheFirstListIsNotNewsAndEachQuestionCuesOnce() {
        var state = QuestionCueState()
        var one = host()
        one.questions = [question("old")]
        XCTAssertNil(cue(&state, [one]), "What was already there")
        one.questions.append(question("new", title: "Which map size?"))
        let first = cue(&state, [one])
        XCTAssertEqual(first?.text, "Moss asks: Which map size?")
        XCTAssertNil(cue(&state, [one]))
        // A dropped connection shows an empty or stale list, then the same questions again.
        var gone = one
        gone.reach = .stale
        gone.questions = []
        XCTAssertNil(cue(&state, [gone]))
        XCTAssertNil(cue(&state, [one]))
        // Re-paired under another name: the same machine, so nothing is new.
        var again = one
        again.id = "a2"
        XCTAssertNil(cue(&state, [again]))
    }

    func testAnUnreadHostDoesNotPrimeAndALaterHostIsItsOwn() {
        var state = QuestionCueState()
        var one = host()
        one.questionsLoaded = false
        XCTAssertNil(cue(&state, [one]))
        XCTAssertTrue(state.primed.isEmpty)
        one.questionsLoaded = true
        one.questions = [question("q")]
        XCTAssertNil(cue(&state, [one]))
        var two = host("b")
        two.questions = [question("q")]
        XCTAssertNil(cue(&state, [one, two]), "The second host's first list isn't news either")
        two.questions.append(question("r", title: "Ship?"))
        XCTAssertEqual(cue(&state, [one, two])?.items.count, 1)
    }

    func testSeveralAtOnceAreOneCueAndAPlainChatIsNamed() {
        var state = QuestionCueState()
        var one = host(), two = host("b")
        _ = cue(&state, [one, two])
        one.questions = [question("1"), question("2")]
        two.questions = [question("1")]
        XCTAssertEqual(cue(&state, [one, two])?.text, "3 new questions need you")
        var plain = question("3", companion: nil, title: "Which port?")
        plain.source = .init(title: "Level design")
        one.questions.append(plain)
        XCTAssertEqual(cue(&state, [one, two])?.text, "Level design asks: Which port?")
    }

    func testQuietOnScreenAndSilencedQuestionsNeverCueLater() {
        var state = QuestionCueState()
        var one = host()
        _ = cue(&state, [one])
        one.questions = [question("quiet", quiet: true)]
        XCTAssertNil(cue(&state, [one]))
        one.questions.append(question("seen"))
        XCTAssertNil(cue(&state, [one], onScreen: ["seen"]))
        one.questions.append(question("off"))
        XCTAssertNil(cue(&state, [one], enabled: false))
        XCTAssertNil(cue(&state, [one]), "None of them is announced once the reason is gone")
    }

    func testAWaitingCueGrowsAndDropsWhatWasAnswered() {
        let a = QuestionCue(items: [.init(id: "a", asker: "Moss", title: "A")])
        let b = QuestionCue(items: [.init(id: "b", asker: "Moss", title: "B")])
        let both = QuestionCue.merged(a, b, open: ["a", "b"])
        XCTAssertEqual(both?.text, "2 new questions need you")
        XCTAssertEqual(QuestionCue.merged(both, nil, open: ["b"])?.text, "Moss asks: B")
        XCTAssertNil(QuestionCue.merged(both, nil, open: []))
        XCTAssertEqual(QuestionCue.merged(a, a, open: ["a"])?.items.count, 1)
    }

    // MARK: Navigation

    func testTheInboxOpensOverAChatAndBackReturnsToIt() {
        let chat = HostRoute(host: "a", route: .thread(workspace: "w", thread: "t"))
        let other = HostRoute(host: "b", route: .thread(workspace: "w", thread: "u"))
        let inbox = HostRoute(host: "a", route: .needsYou)
        XCTAssertEqual(needsYouPath([], host: "a"), [inbox])
        XCTAssertEqual(needsYouPath([chat], host: "a"), [chat, inbox])
        XCTAssertEqual(needsYouPath([chat, inbox], host: "b"), [chat, inbox])
        XCTAssertEqual(needsYouPath([chat, inbox, other], host: "b"), [chat, inbox], "Back to the one that is open")
        XCTAssertEqual(openedFromNeedsYou([chat, inbox], opening: other), [chat, inbox, other])
        XCTAssertEqual(openedFromNeedsYou([chat, inbox], opening: chat), [chat], "The chat underneath isn't opened twice")
    }

    @MainActor func testOpeningTheInboxKeepsTheCardToShow() {
        let navigation = AppNavigation()
        navigation.openNeedsYou(host: "a", target: "row")
        XCTAssertTrue(navigation.needsYouOnTop)
        XCTAssertEqual(navigation.needsYouTarget, "row")
        navigation.openNeedsYou(host: "a")
        XCTAssertEqual(navigation.path.count, 1)
        XCTAssertNil(navigation.needsYouTarget)
    }

    // MARK: From the hosts' own cores

    /// `needsYouHosts` over real sessions with prepared projections.
    @MainActor func testInputsFollowEachHostsProjection() async throws {
        let storage = MemoryStorage()
        storage.set(HostsModel.catalogKey, try encoded(HostCatalog(
            hosts: [SavedHost(id: "a", label: "Studio"), SavedHost(id: "b", label: "Old"), SavedHost(id: "c", label: "Gone")], active: "a")))
        let hosts = HostsModel(storage: storage, cache: nil, deviceLabel: "Test phone") { _, _ in throw CoreBridgeError.closed }
        hosts.load()
        let browse = BrowseModel(hosts: hosts)
        XCTAssertEqual(hosts.rows.count, 3)
        // Without a readable host there is nothing to list, count or announce.
        XCTAssertEqual(needsYouCount(needsYouHosts(browse)), 0)
        XCTAssertTrue(needsYouHosts(browse, only: "missing").isEmpty)
        XCTAssertTrue(needsYouHosts(browse).allSatisfy { $0.reach != .live })
    }

    func testACompanionsReportedNeedsAddItsQuestions() throws {
        let row = try JSONDecoder().decode(CompanionRow.self, from: Data(#"{"id":"m","name":"Moss","needs_you":2,"questions_open":1}"#.utf8))
        XCTAssertEqual(row.reportedNeeds, 3)
        let old = try JSONDecoder().decode(CompanionRow.self, from: Data(#"{"id":"m","name":"Moss","needs_you":2}"#.utf8))
        XCTAssertEqual(old.reportedNeeds, 2)
        XCTAssertNil(old.questions_open)
    }

    func testPendingBrowserSignInsCountDeduplicateAndExpireSeparately() {
        let now: Int64 = 10_000
        let aLimited = host("a-limited", runtime: "rt-a")
        var a = host("a", runtime: "rt-a"), a2 = host("a2", runtime: "rt-a"), b = host("b", runtime: "rt-b")
        a.signIns = [
            NeedsYouSignIn(requestID: "r1", browser: "Chrome on Android", computer: "Lightning", expiresAtMs: now + 60_000),
            NeedsYouSignIn(requestID: "r1", browser: "Chrome on Android", computer: "Lightning", expiresAtMs: now + 60_000),
            NeedsYouSignIn(requestID: "expired", browser: "Firefox", computer: "Lightning", expiresAtMs: now),
        ]
        a2.signIns = [
            NeedsYouSignIn(requestID: "r1", browser: "Chrome on Android", computer: "Lightning", expiresAtMs: now + 60_000),
        ]
        b.signIns = [
            NeedsYouSignIn(requestID: "r1", browser: "Safari on iOS", computer: "Studio", expiresAtMs: now + 30_000),
        ]
        b.questions = [question("q1")]
        // Limited pairing of rt-a doesn't hide authorized pairing's sign-in; two authorized pairings collapse to one; rt-b is distinct.
        let inbox = needsYouInbox([aLimited, a, a2, b], nowMs: now)
        XCTAssertEqual(inbox.signIns.count, 2)
        XCTAssertEqual(inbox.questions.count, 1)
        XCTAssertEqual(inbox.total, 3)
        // Soonest expiry first; sign-ins lead the unified items list and keep the authorized host id.
        XCTAssertEqual(inbox.signIns.map(\.host), ["b", "a"])
        XCTAssertEqual(needsYouItems([aLimited, a, a2, b], nowMs: now).first?.host, "b")
        // Offline host drops browser sign-ins; expired sign-ins disappear at their deadline.
        a.reach = .offline
        XCTAssertEqual(needsYouInbox([a, b], nowMs: now).signIns.count, 1)
        XCTAssertEqual(needsYouInbox([b], nowMs: now + 30_000).signIns.count, 0)
        XCTAssertEqual(needsYouInbox([b], nowMs: now + 30_000).total, 1)
    }
}
