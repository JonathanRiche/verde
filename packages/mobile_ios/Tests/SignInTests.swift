import SwiftUI
import UserNotifications
import XCTest
@testable import VerdeApp

private func request(_ id: String, _ browser: String, login: String = "sam@example.com", name: String? = "Sam", code: String,
                     remember: Bool = true, seconds: TimeInterval = 120) -> SignInRequest {
    SignInRequest(request_id: String(repeating: id, count: 16), browser: browser, requester_login: login, requester_name: name,
                  requester_address: "100.64.0.7", match_code: code, remember: remember,
                  expires_at_ms: Int64((Date().timeIntervalSince1970 + seconds) * 1000))
}

private func ready(_ requests: [SignInRequest] = [], browsers: [SignInBrowser] = [], host: String = "Desk") -> SignInView {
    SignInView(state: "ready", available: true, host: host, requests: requests, browsers: browsers)
}

private func query(_ revision: String, _ view: SignInView) -> SignInQuery {
    SignInQuery(api_version: 1, revision: revision, data: view, error: nil)
}

/// A scripted core with a `signin` view. It never answers a request by itself.
private final class SignInCore: HostCore {
    let saved: SavedHost
    let events = EventLog()
    private let lock = NSLock()
    private var row: HostView
    private var current: SignInView
    private var onRefresh: SignInView?
    private var refusal: LocalError?
    private var result: String?
    private var operations: [CoreOperation] = []
    private var sequence = 0

    init(_ saved: SavedHost, view: SignInView) {
        self.saved = saved
        current = view
        row = hostView(saved.id, saved.label, sync: "ready")
        row.runtime_id = "rt-\(saved.id)"
    }

    private func locked<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }
    var view: SignInView {
        get { locked { current } }
        set { locked { current = newValue } }
    }
    /// What the computer says when it is asked again.
    var refreshed: SignInView? {
        get { locked { onRefresh } }
        set { locked { onRefresh = newValue } }
    }
    var failure: LocalError? {
        get { locked { refusal } }
        set { locked { refusal = newValue } }
    }
    var outcome: String? {
        get { locked { result } }
        set { locked { result = newValue } }
    }

    func handle(_ bytes: Data) throws -> Data {
        lock.lock(); defer { lock.unlock() }
        let event = try JSONDecoder().decode(Event.self, from: bytes)
        sequence += 1
        func settle(_ id: String) {
            operations.append(CoreOperation(intent_id: id, state: refusal == nil ? "succeeded" : "failed", error: refusal))
        }
        switch event {
        case .foreground: row.lifecycle = .foreground
        case .signin_refresh(let e):
            if let onRefresh { current = onRefresh }
            settle(e.intent_id)
        case .signin_decide(let e):
            if refusal == nil {
                current.requests.removeAll { $0.request_id == e.request_id }
                current.answer = SignInAnswer(intent_id: e.intent_id, request_id: e.request_id, outcome: result ?? (e.allow ? "allowed" : "denied"))
            }
            settle(e.intent_id)
        case .signin_revoke(let e): settle(e.intent_id)
        default: break
        }
        events.append(event)
        return try encoded(EffectBatch(api_version: 1, revision: String(sequence), effects: [
            .state_changed(EffectStateChanged(effect_id: "e\(sequence)", generation: "1", revision: String(sequence),
                                              scopes: ["hosts", "operations", "signin"]))]))
    }

    func query(_ selector: String) throws -> Data {
        lock.lock(); defer { lock.unlock() }
        let revision = String(sequence)
        switch selector {
        case "signin": return try encoded(SignInQuery(api_version: 1, revision: revision, data: current, error: nil))
        case "operations": return try encoded(OperationsQuery(api_version: 1, revision: revision, data: OperationsView(items: operations), error: nil))
        default: return try encoded(HostsQuery(api_version: 1, revision: revision, data: HostsView(items: [row], operations: operations), error: nil))
        }
    }

    func close() {}

    var decisions: [EventSigninDecide] {
        events.all.compactMap { if case .signin_decide(let event) = $0 { return event }; return nil }
    }
    var revokes: [EventSigninRevoke] {
        events.all.compactMap { if case .signin_revoke(let event) = $0 { return event }; return nil }
    }
}

/// Browser sign-in over a scripted core, as on Android (`SignInTest`): when the sheet shows, what an
/// answer sends, and what never answers.
@MainActor
final class SignInTests: XCTestCase {
    // Made when a test first uses them: XCTest makes every test up front, and these run out.
    private lazy var first = request("a1", "Chrome on Android", code: "7KQ4")
    private lazy var second = request("b2", "Firefox on Linux", login: "ana@example.com", name: nil, code: "2222", remember: false, seconds: 150)
    private lazy var third = request("d4", "Edge on Windows", code: "3333", seconds: 160)
    private var cores: [String: SignInCore] = [:]
    private var hosts: HostsModel!
    private var model: SignInModel!
    private var linkAnswer: SignInLink?
    private var linkAsked: SignInLinkRequest?
    private var announced = 0
    private var windows: [UIWindow] = []
    private var desk: SignInCore { cores["desk"]! }

    override func tearDown() async throws {
        for window in windows { window.isHidden = true; window.rootViewController = nil }
        windows = []
        await hosts?.close()
        hosts = nil
        model = nil
        cores = [:]
        VisibleSignIns.shared.set([])
    }

    private func launch(_ view: SignInView = ready()) async throws {
        let storage = MemoryStorage()
        storage.set(HostsModel.catalogKey, try encoded(HostCatalog(hosts: [SavedHost(id: "desk", label: "My desk"), SavedHost(id: "lab", label: "Lab")], active: "lab")))
        hosts = HostsModel(storage: storage, cache: nil, deviceLabel: "Test phone") { [unowned self] saved, store in
            let core = SignInCore(saved, view: saved.id == "desk" ? view : ready(host: "Lab"))
            cores[saved.id] = core
            return CoreHost(core: core, store: store, transport: NullTransport(), storage: HostScopedStorage(base: storage, hostID: saved.id))
        }
        model = SignInModel(hosts: hosts) { [unowned self] request in linkAsked = request; return linkAnswer }
        hosts.foreground(true)
        hosts.network(NetworkState(available: true, id: "net-0"))
        hosts.begin()
        try await waitUntil("both computers read") { self.model.hosts.count == 2 }
    }

    /// A change on the computer; any event makes the core publish it.
    private func announce(_ view: SignInView) async throws {
        desk.view = view
        announced += 1
        hosts.network(NetworkState(available: true, id: "net-\(announced)"))
        try await waitUntil("announced") {
            self.model.view("desk")?.requests.map(\.match_code) == view.requests.map(\.match_code) && self.model.view("desk")?.state == view.state
        }
    }

    private func answer(_ request: SignInRequest, allow: Bool = true, remember: Bool = true, preset: String = "full") {
        model.answer(request.request_id, allow: allow, remember: remember, preset: preset)
    }

    private var asks: String? { model.prompt?.phase == .ask ? model.prompt?.request?.browser : nil }

    func testAWaitingBrowserComesUpByItselfAndAllowSendsWhatWasShown() async throws {
        try await launch(ready([first]))
        try await waitUntil("prompt") { self.asks == "Chrome on Android" }
        XCTAssertEqual(model.prompt?.computer, "Desk")
        XCTAssertTrue(desk.decisions.isEmpty)
        answer(first, preset: "chat")
        try await waitUntil("allowed") { self.model.prompt?.phase == .allowed }
        let sent = try XCTUnwrap(desk.decisions.first)
        XCTAssertEqual(desk.decisions.count, 1)
        XCTAssertEqual([sent.request_id, sent.match_code, sent.preset], [first.request_id, "7KQ4", "chat"])
        XCTAssertTrue(sent.allow && sent.remember)
        XCTAssertTrue(cores["lab"]!.decisions.isEmpty)
        // Its answer stands, whatever the list says afterwards.
        try await announce(ready())
        XCTAssertEqual(model.prompt?.phase, .allowed)
    }

    func testDenyAndClosingAreDifferentThings() async throws {
        try await launch(ready([first, second]))
        try await waitUntil("first") { self.asks == "Chrome on Android" }
        model.dismiss()
        XCTAssertNil(model.prompt, "the next browser waits until the sheet has left")
        model.dismissed()
        // Closing answers nothing; the next browser gets its turn, the closed one doesn't come back.
        XCTAssertEqual(asks, "Firefox on Linux")
        XCTAssertTrue(desk.decisions.isEmpty)
        answer(second, allow: false, remember: false)
        try await waitUntil("denied") { self.model.prompt?.phase == .denied }
        XCTAssertEqual(desk.decisions.map(\.request_id), [second.request_id])
        XCTAssertEqual(desk.decisions.map(\.allow), [false])
        model.dismiss()
        model.dismissed()
        try await announce(ready([first]))
        XCTAssertNil(model.prompt)
        // It can still be opened by hand.
        model.open(.request(host: "desk", id: first.request_id))
        try await waitUntil("opened") { self.asks == "Chrome on Android" }
    }

    func testANewerRequestNeverReplacesTheOneOnScreen() async throws {
        try await launch(ready([first]))
        try await waitUntil("first") { self.asks == "Chrome on Android" }
        model.seen()
        try await announce(ready([second, first]))
        XCTAssertEqual(asks, "Chrome on Android")
        // Nor can the same request change its code under the eye.
        var changed = first
        changed.match_code = "9999"
        try await announce(ready([changed, second]))
        XCTAssertEqual(model.prompt?.request?.match_code, "7KQ4")
        try await announce(ready([second]))
        XCTAssertEqual(model.prompt?.phase, .gone)
        // A tap that was on its way answers nothing, for the old one or the new one.
        answer(first)
        answer(second)
        XCTAssertFalse(model.prompt?.sending ?? true)
        model.dismiss()
        model.dismissed()
        XCTAssertEqual(asks, "Firefox on Linux")
        answer(first)
        XCTAssertFalse(model.prompt?.sending ?? true)
        XCTAssertTrue(desk.decisions.isEmpty)
    }

    func testLateAndFailedAnswersArePlainMessages() async throws {
        try await launch(ready([first]))
        try await waitUntil("first") { self.asks == "Chrome on Android" }
        desk.failure = LocalError(domain: "signin", code: "offline", message: "Not connected. Nothing was changed.", retryable: true)
        answer(first)
        try await waitUntil("failed") { self.model.prompt?.error != nil }
        XCTAssertEqual(model.prompt?.error, "Not connected. Nothing was changed.")
        XCTAssertEqual(asks, "Chrome on Android", "still there to be answered, by another tap")
        desk.failure = nil
        desk.outcome = "gone"
        answer(first)
        try await waitUntil("gone") { self.model.prompt?.phase == .gone }
        XCTAssertNil(model.prompt?.error)
        XCTAssertEqual(desk.decisions.count, 2)
    }

    func testOneThatEndedBehindTheLockHasNothingToTell() async throws {
        try await launch(ready([first]))
        try await waitUntil("first") { self.asks == "Chrome on Android" }
        try await announce(ready())
        XCTAssertNil(model.prompt)
        try await announce(ready([second]))
        XCTAssertEqual(asks, "Firefox on Linux")
    }

    func testALinkOnlyOpensItsRequest() async throws {
        try await launch()
        linkAnswer = SignInLink(status: "ok", host_id: "desk", request_id: second.request_id)
        desk.refreshed = ready([first, second])
        hosts.receiveLink("verde://signin?fixture=1")
        try await waitUntil("opened") { self.asks == "Firefox on Linux" }
        XCTAssertEqual(linkAsked?.link, "verde://signin?fixture=1")
        XCTAssertEqual(linkAsked?.hosts.map(\.host_id), ["desk", "lab"])
        XCTAssertEqual(linkAsked?.hosts.map(\.runtime_id), ["rt-desk", "rt-lab"])
        XCTAssertTrue(desk.decisions.isEmpty)
        XCTAssertEqual(hosts.active, "lab")
        XCTAssertNil(hosts.pairing, "it is never a pairing link")
    }

    func testAPairingScreenPassesTheCodeOn() async throws {
        try await launch()
        let session = try XCTUnwrap(hosts.session("desk"))
        await session.receive(" verde://signin?fixture=2\n")
        try await waitUntil("said") { self.model.prompt?.phase == .badLink }
        XCTAssertEqual(linkAsked?.link, "verde://signin?fixture=2")
        XCTAssertNil(session.errorText)
        XCTAssertTrue(isSignInLink("verde://signin"))
        XCTAssertFalse(isSignInLink("verde://pair?x=1") || isSignInLink("https://signin/x") || isSignInLink("signin"))
    }

    func testLinksThatLeadNowhereSaySo() async throws {
        try await launch()
        for (answer, phase, words) in [
            (SignInLink(status: "invalid"), SignInPhase.badLink, "isn't a working sign-in link"),
            (nil, .badLink, "isn't a working sign-in link"),
            (SignInLink(status: "unknown_host"), .notPaired, "isn't paired with that computer"),
            (SignInLink(status: "ok", host_id: "desk", request_id: first.request_id), .gone, "already answered or has expired"),
        ] as [(SignInLink?, SignInPhase, String)] {
            linkAnswer = answer
            model.open(.link("verde://signin?fixture"))
            try await waitUntil(words) { self.model.prompt?.phase == phase }
            XCTAssertTrue(signInMessage(phase, try XCTUnwrap(model.prompt)).contains(words))
            model.dismiss()
            model.dismissed()
        }
        XCTAssertTrue(desk.decisions.isEmpty)
    }

    func testAPhoneThatMayNotApproveShowsNothingByItself() async throws {
        try await launch(SignInView(state: "denied"))
        XCTAssertNil(model.prompt)
        XCTAssertEqual(model.view("desk")?.available, false)
        model.open(.request(host: "desk", id: first.request_id))
        try await waitUntil("refused") { self.model.prompt?.phase == .refused }
        model.dismiss()
        model.dismissed()
        desk.view = SignInView(state: "unsupported")
        model.open(.request(host: "desk", id: first.request_id))
        try await waitUntil("outdated") { self.model.prompt?.phase == .outdated }
    }

    func testRemovingABrowserSaysWhenItFailed() async throws {
        let browser = SignInBrowser(device_id: "c3", label: "Safari on iPhone", preset: "chat", created_at_ms: 1, expires_at_ms: 2)
        try await launch(ready(browsers: [browser]))
        XCTAssertTrue(desk.revokes.isEmpty)
        model.revoke("desk", deviceID: "c3")
        try await waitUntil("removed") { self.desk.revokes.count == 1 }
        XCTAssertEqual(desk.revokes.first?.device_id, "c3")
        XCTAssertNil(model.notices["desk"])
        desk.failure = LocalError(domain: "signin", code: "offline", message: "Not connected. Nothing was changed.", retryable: true)
        model.revoke("desk", deviceID: "c3")
        try await waitUntil("said") { self.model.notices["desk"] != nil }
    }

    func testOnlyAFreshListPromptsAndAnOldOneNeverEndsASheet() {
        var waiting = ready([first])
        XCTAssertEqual(nextSignIn(order: ["desk"], hosts: ["desk": query("9", waiting)], asked: [])?.requestID, first.request_id)
        XCTAssertNil(nextSignIn(order: ["desk"], hosts: ["desk": query("9", waiting)], asked: [signInKey("desk", first.request_id)]))
        waiting.busy_ids = [first.request_id]
        XCTAssertNil(nextSignIn(order: ["desk"], hosts: ["desk": query("9", waiting)], asked: []))
        waiting.busy_ids = []
        waiting.state = "loading"
        XCTAssertNil(nextSignIn(order: ["desk"], hosts: ["desk": query("9", waiting)], asked: []))
        var asked = SignInPrompt(hostID: "desk", requestID: first.request_id)
        XCTAssertEqual(signInStep(asked, query("9", ready())).phase, .loading)
        asked.since = 10
        XCTAssertEqual(signInStep(asked, query("9", ready())).phase, .loading)
        XCTAssertEqual(signInStep(asked, query("10", ready())).phase, .gone)
        var open = asked
        open.phase = .ask
        open.request = first
        // Reconnecting keeps it; an answer on its way decides for itself.
        XCTAssertEqual(signInStep(open, query("10", SignInView(state: "loading"))).phase, .ask)
        open.sending = true
        XCTAssertEqual(signInStep(open, query("10", ready())).phase, .ask)
    }

    func testWhatTheSheetAndTheRowsSay() {
        XCTAssertEqual(signInTimeLeft(125_000, 0), "2:05")
        XCTAssertEqual(signInTimeLeft(1, 0), "0:01")
        XCTAssertEqual(signInTimeLeft(0, 5), "0:00")
        XCTAssertEqual(spokenCode("7KQ4"), "7, K, Q, 4")
        XCTAssertEqual(signInPerson(first), "Sam (sam@example.com)")
        XCTAssertEqual(signInPerson(second), "ana@example.com")
        var prompt = SignInPrompt(hostID: "desk", requestID: first.request_id, phase: .ask, request: first)
        XCTAssertEqual(signInShownPhase(prompt, nowMs: first.expires_at_ms - 1), .ask)
        XCTAssertEqual(signInShownPhase(prompt, nowMs: first.expires_at_ms), .gone)
        prompt.sending = true
        XCTAssertEqual(signInShownPhase(prompt, nowMs: first.expires_at_ms), .ask)
        XCTAssertEqual(signInMessage(.refused, prompt, device: "iPhone"), "This iPhone can't let browsers in to this computer.")
        XCTAssertEqual(signInSummary(ready()), "No browsers signed in")
        XCTAssertEqual(signInSummary(ready([first])), "1 browser waiting")
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let browser = SignInBrowser(device_id: "c3", label: "Safari on iPhone", preset: "monitor", created_at_ms: 1,
                                    last_used_at_ms: now - 5 * 60_000, expires_at_ms: now + 60_000)
        XCTAssertEqual(signInSummary(ready(browsers: [browser, browser])), "2 browsers signed in")
        XCTAssertEqual(Array(browserLines(browser, nowMs: now).prefix(2)), ["Permissions: Monitor", "Last used 5 min ago"])
        XCTAssertTrue(browserLines(browser, nowMs: now)[2].hasPrefix("Access ends "))
        XCTAssertEqual(SignInPreset.label("custom"), "Custom")
    }

    // MARK: The sheet's window

    private func makeAnchor(covered: Bool) throws -> SignInWindow.Anchor {
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else { throw XCTSkip("needs a window scene") }
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIViewController()
        window.makeKeyAndVisible()
        windows.append(window)
        let anchor = SignInWindow.Anchor()
        (anchor.model, anchor.hosts, anchor.shown, anchor.covered) = (model, hosts, model.prompt != nil, covered)
        window.rootViewController?.view.addSubview(anchor)
        return anchor
    }

    private func update(_ anchor: SignInWindow.Anchor, covered: Bool = false) {
        anchor.shown = model.prompt != nil
        anchor.covered = covered
        anchor.refresh()
    }

    private func element(_ label: String, in root: NSObject?) -> NSObject? {
        guard let root else { return nil }
        var stack: [NSObject] = [root]
        var seen = Set<ObjectIdentifier>()
        while let next = stack.popLast() {
            guard seen.insert(ObjectIdentifier(next)).inserted else { continue }
            if next.isAccessibilityElement, next.accessibilityLabel == label { return next }
            if let children = next.accessibilityElements as? [NSObject] { stack.append(contentsOf: children) }
            let count = next.accessibilityElementCount()
            if count != NSNotFound, count > 0 { stack.append(contentsOf: (0..<count).compactMap { next.accessibilityElement(at: $0) as? NSObject }) }
            if let view = next as? UIView { stack.append(contentsOf: view.subviews) }
        }
        return nil
    }

    func testTheSheetStaysAwayWhileLockedAndIsHiddenByTheLock() async throws {
        try await launch(ready([first]))
        try await waitUntil("first") { self.asks == "Chrome on Android" }
        let anchor = try makeAnchor(covered: true)
        XCTAssertNil(anchor.overlay, "nothing under the lock")
        XCTAssertEqual(model.prompt?.seen, false)
        update(anchor)
        let overlay = try XCTUnwrap(anchor.overlay)
        XCTAssertFalse(overlay.isHidden)
        XCTAssertLessThan(overlay.windowLevel.rawValue, UIWindow.Level.normal.rawValue + 1, "under the call bar and the lock shield")
        XCTAssertGreaterThan(overlay.windowLevel.rawValue, UIWindow.Level.normal.rawValue)
        try await waitUntil("seen") { self.model.prompt?.seen == true }
        update(anchor, covered: true)
        XCTAssertTrue(overlay.isHidden)
        update(anchor)
        XCTAssertFalse(overlay.isHidden)
        XCTAssertTrue(anchor.overlay === overlay, "the choices made so far are kept")
        XCTAssertTrue(desk.decisions.isEmpty)
        // Closing takes the window away, and only then may another request come up.
        model.dismiss()
        XCTAssertTrue(model.closing)
        update(anchor)
        try await waitUntil("gone") { anchor.overlay == nil && !self.model.closing }
        XCTAssertTrue(desk.decisions.isEmpty)
    }

    func testATapMeantForWhatWasThereDoesNotAnswer() async throws {
        try await launch(ready([first]))
        try await waitUntil("first") { self.asks == "Chrome on Android" }
        let asked = Date()
        let anchor = try makeAnchor(covered: false)
        try await waitUntil("seen") { self.model.prompt?.seen == true }
        setAccessibilityAutomation(true)
        defer { setAccessibilityAutomation(false) }
        try await waitUntil("ready for an answer") {
            guard let allow = self.element("Allow", in: anchor.overlay) else { return false }
            return !allow.accessibilityTraits.contains(.notEnabled)
        }
        XCTAssertGreaterThan(Date().timeIntervalSince(asked), 0.5)
        XCTAssertNotNil(element("Code 7, K, Q, 4", in: anchor.overlay))
        XCTAssertTrue(desk.decisions.isEmpty)
        XCTAssertTrue(try XCTUnwrap(element("Allow", in: anchor.overlay)).accessibilityActivate())
        try await waitUntil("allowed") { self.model.prompt?.phase == .allowed }
        XCTAssertEqual(desk.decisions.map(\.preset), ["full"])
        XCTAssertEqual(desk.decisions.map(\.remember), [true])
    }

    // MARK: Needs you

    /// Opening the inbox must not ask again: a list that is loading shows no rows.
    func testOpeningNeedsYouKeepsTheRowsThisPhoneMayAnswer() async throws {
        try await launch()
        cores["lab"]!.view = SignInView(state: "denied", available: false, host: "Lab", requests: [third], browsers: [])
        var waiting = ready([first, second])
        waiting.busy_ids = [second.request_id]
        try await announce(waiting)
        try await waitUntil("lab denied") { self.model.view("lab")?.state == "denied" }
        let browse = BrowseModel(hosts: hosts)
        func rows() -> [String] { needsYouHosts(browse, signIn: model).flatMap { $0.signIns.map(\.requestID) } }
        XCTAssertEqual(rows(), [first.request_id], "Not the one being answered, nor one this phone may not approve")

        waiting.state = "loading"
        desk.refreshed = waiting
        let session = try XCTUnwrap(hosts.session("desk"))
        let revision = session.questionRevision
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else { throw XCTSkip("needs a window scene") }
        let window = UIWindow(windowScene: scene)
        windows.append(window)
        window.rootViewController = UIHostingController(rootView: NeedsYouScreen(browse: browse, navigation: AppNavigation(), signIn: model, open: { _ in }))
        window.makeKeyAndVisible()
        try await waitUntil("opened") { session.questionRevision > revision }
        func asked(_ host: String) -> Bool { cores[host]!.events.all.contains { if case .signin_refresh = $0 { return true }; return false } }
        // Sent after anything the screen sent.
        model.refresh("lab")
        try await waitUntil("lab asked") { asked("lab") }
        XCTAssertFalse(asked("desk"))
        XCTAssertEqual(rows(), [first.request_id])
        XCTAssertTrue(desk.decisions.isEmpty)
    }

    // MARK: Links and notifications

    /// The strict link rules through the real core.
    func testTheCoreReadsTheLink() {
        let runtime = String(repeating: "a1", count: 16), id = String(repeating: "b2", count: 16)
        let paired = [SignInLinkHost(host_id: "other", runtime_id: String(repeating: "c3", count: 16)),
                      SignInLinkHost(host_id: "desk", runtime_id: runtime), SignInLinkHost(host_id: "new", runtime_id: nil)]
        func read(_ link: String) -> SignInLink? { resolveSignInLink(SignInLinkRequest(link: link, hosts: paired)) }
        let good = read("verde://signin?runtime_id=\(runtime)&request_id=\(id)")
        XCTAssertEqual([good?.status, good?.host_id, good?.request_id], ["ok", "desk", id])
        XCTAssertEqual(read("verde://signin?runtime_id=\(String(repeating: "d4", count: 16))&request_id=\(id)")?.status, "unknown_host")
        for bad in ["verde://signin", "verde://signin?runtime_id=\(runtime)", "verde://signin?runtime_id=\(runtime)&request_id=\(id)&allow=1",
                    "verde://signin?runtime_id=\(runtime.uppercased())&request_id=\(id)", "verde://signin/?runtime_id=\(runtime)&request_id=\(id)",
                    "verde://pair?runtime_id=\(runtime)&request_id=\(id)"] {
            XCTAssertEqual(read(bad)?.status, "invalid", bad)
        }
    }

    func testANotificationOnlyOpensTheRequest() throws {
        let info: [AnyHashable: Any] = ["verde": ["host_id": "desk", "kind": "sign_in", "sign_in_request_id": first.request_id,
                                                  "workspace_id": "w", "thread_id": "t", "turn_id": "turn", "call_id": "call"]]
        for action in [UNNotificationDefaultActionIdentifier, PushCategory.openAction, PushCategory.approveAction, PushCategory.denyAction] {
            let target = PushTarget.parse(info, action: action)
            XCTAssertEqual(target?.signInRequestID, first.request_id)
            XCTAssertEqual(target?.action, .open, "no notification button answers it")
            XCTAssertNil(target?.threadKey)
        }
        let target = try XCTUnwrap(PushTarget.parse(info, action: UNNotificationDefaultActionIdentifier))
        XCTAssertEqual(presentationOptions(for: target, visible: []), [.banner, .list, .sound])
        XCTAssertEqual(presentationOptions(for: target, visible: [signInKey("desk", first.request_id)]), [])
        XCTAssertEqual(presentationOptions(for: target, visible: [signInKey("lab", first.request_id)]), [.banner, .list, .sound])

        let now = Date()
        func delivered(_ id: String, _ info: [AnyHashable: Any], ago: TimeInterval) -> QuestionNotices.Delivered {
            .init(identifier: id, userInfo: info, date: now.addingTimeInterval(-ago))
        }
        let chat: [AnyHashable: Any] = ["verde": ["host_id": "desk", "kind": "completed"]]
        let notices = [delivered("new", info, ago: 5), delivered("old", info, ago: 181), delivered("chat", chat, ago: 900)]
        XCTAssertEqual(SignInNotices.done(notices, listed: [], now: now), ["old"])
        XCTAssertEqual(SignInNotices.done(notices, listed: [signInKey("desk", first.request_id)], now: now), ["new", "old"])
    }
}
