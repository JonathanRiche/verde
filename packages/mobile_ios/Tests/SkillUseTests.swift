import XCTest
@testable import VerdeApp

/// "Using skill" chips: which rows get one, what a tap opens, and reading the recorded skill.
@MainActor
final class SkillUseTests: XCTestCase {
    /// Answers `skill_open` with a scripted receipt and view; `pending` leaves reads waiting.
    private final class SkillCore: HostCore {
        private let lock = NSLock()
        private var openEvents: [EventSkillOpen] = []
        private var closeCount = 0
        private var current: EventSkillOpen?
        private var waiting = false
        private var failure: String?
        private var skillText: String? = "# Triage"
        private var recordedThread: String?
        private var hostPhase = "ready"

        private func locked<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }
        var opens: [EventSkillOpen] { locked { openEvents } }
        var closes: Int { locked { closeCount } }
        func set(pending: Bool = false, code: String? = nil, text: String? = "# Triage", thread: String? = nil, phase: String = "ready") {
            locked { waiting = pending; failure = code; skillText = text; recordedThread = thread; hostPhase = phase }
        }

        func handle(_ bytes: Data) throws -> Data {
            let event = try JSONDecoder().decode(Event.self, from: bytes)
            lock.lock(); defer { lock.unlock() }
            switch event {
            case .skill_open(let open): openEvents.append(open); current = open
            case .skill_close: closeCount += 1; current = nil
            default: break
            }
            return try JSONEncoder().encode(EffectBatch(api_version: 1, revision: "1", effects: []))
        }

        func query(_ selector: String) throws -> Data {
            lock.lock(); defer { lock.unlock() }
            let encoder = JSONEncoder()
            switch selector {
            case "operations":
                let items = openEvents.map { open -> CoreOperation in
                    // The core has one skill open; an earlier read that is still waiting ends as `closed`.
                    if open.intent_id != current?.intent_id {
                        return CoreOperation(intent_id: open.intent_id, state: "failed", error: Self.error("closed"))
                    }
                    if waiting { return CoreOperation(intent_id: open.intent_id, state: "pending", error: nil) }
                    return CoreOperation(intent_id: open.intent_id, state: failure == nil ? "succeeded" : "failed",
                                         error: failure.map(Self.error))
                }
                return try encoder.encode(OperationsQuery(api_version: 1, revision: "1", data: OperationsView(items: items), error: nil))
            case "opened_skill":
                let skill = current.map {
                    OpenedSkill(workspace_id: $0.workspace_id, thread_id: recordedThread ?? $0.thread_id, tool_call_id: $0.tool_call_id,
                                name: $0.name, path: "/skills/triage/SKILL.md", status: "ready", content: skillText)
                }
                return try encoder.encode(OpenedSkillQuery(api_version: 1, revision: "1", data: OpenedSkillView(skill: skill), error: nil))
            case "hosts":
                let view = HostsView(items: [hostView("alpha", "Studio", phase: hostPhase)], operations: [])
                return try encoder.encode(HostsQuery(api_version: 1, revision: "1", data: view, error: nil))
            default:
                throw CoreBridgeError.closed
            }
        }

        func close() {}

        private static func error(_ code: String) -> LocalError { LocalError(domain: "chat", code: code, message: "") }
    }

    private let target = SkillUseTarget(workspaceID: "w", threadID: "t", toolCallID: "call-1", name: "triage", path: "/skills/triage/SKILL.md")

    private func makeHost(_ core: SkillCore) -> CoreHost {
        CoreHost(core: core, store: CoreViewStore(), transport: NullTransport(), storage: MemoryStorage())
    }

    private func row(_ id: String, uses: [ChatSkillUse], tool: String? = "call-1") -> ChatRow {
        ChatRow(id: id, role: "assistant", kind: "tool", body: "",
                tool: tool.map { ChatTool(id: $0, kind: "read", status: "completed") }, skill_uses: uses)
    }

    // MARK: Chips

    func testOneChipPerEntryWithoutExpandingAGroup() {
        let uses = [ChatSkillUse(name: "triage", path: "/skills/triage/SKILL.md", open: "file"), ChatSkillUse(name: "triage")]
        let group = TranscriptItem.toolGroup([row("a", uses: uses), row("b", uses: []), row("c", uses: [ChatSkillUse(name: "review")])], subagent: false)
        let chips = skillUseChips(group, workspaceID: "w", threadID: "t")
        XCTAssertEqual(chips.map(\.id), ["a:0", "a:1", "c:0"], "nothing is merged in the app")
        XCTAssertEqual(chips.map(\.text), ["🧩 Using skill: triage", "🧩 Using skill: triage", "🧩 Using skill: review"])
        XCTAssertEqual(chips.map(\.spoken), ["Open skill triage", "Using skill: triage", "Using skill: review"])
        XCTAssertEqual(skillUseChips(.tool(row("a", uses: uses)), workspaceID: "w", threadID: "t").count, 2)
        XCTAssertTrue(skillUseChips(.message(ChatRow(id: "m", role: "user", body: "hi")), workspaceID: "w", threadID: "t").isEmpty)
        XCTAssertTrue(skillUseChips(.tool(row("a", uses: [ChatSkillUse(name: " ")])), workspaceID: "w", threadID: "t").isEmpty)
    }

    func testWhatAChipOpens() {
        func opens(_ use: ChatSkillUse, tool: String? = "call-1") -> SkillUseTarget? {
            skillUseTarget(use, row: row("a", uses: [use], tool: tool), workspaceID: "w", threadID: "t")
        }
        XCTAssertEqual(opens(ChatSkillUse(name: "triage", path: "/skills/triage/SKILL.md", open: "file")), target)
        XCTAssertEqual(opens(ChatSkillUse(name: "triage", companion_id: "cmp_1", open: "companion"))?.companionID, "cmp_1")
        // Labels: private, newer than this app, or nothing to name it by.
        XCTAssertNil(opens(ChatSkillUse(name: "triage", companion_id: "cmp_1", open: "none")))
        XCTAssertNil(opens(ChatSkillUse(name: "triage", open: "hologram")))
        XCTAssertNil(opens(ChatSkillUse(name: "triage", open: "companion")))
        XCTAssertNil(opens(ChatSkillUse(name: "triage", open: "file"), tool: nil))
    }

    func testATapGoesToTheSkillsTabOrTheViewer() throws {
        var requests: [CompanionSkillRequest] = []
        var files: [ViewerRequest] = []
        openSkillUse(target, hostID: "alpha", companion: { requests.append($0) }, file: { files.append($0) })
        XCTAssertTrue(requests.isEmpty)
        let file = try XCTUnwrap(files.first)
        XCTAssertEqual(file.skill, target)
        XCTAssertEqual(file.hostID, "alpha")
        XCTAssertEqual(file.workspaceID, "w")
        XCTAssertEqual(ViewerKind.of(file.citation.path), .markdown)

        var own = target
        own.companionID = "cmp_1"
        openSkillUse(own, hostID: "alpha", companion: { requests.append($0) }, file: { files.append($0) })
        XCTAssertEqual(requests, [CompanionSkillRequest(hostID: "alpha", companionID: "cmp_1", name: "triage")])
        XCTAssertEqual(files.count, 1)
    }

    func testARequestOpensTheSkillsTab() {
        let surface = CompanionSurfaceState()
        surface.browserPath = ["cmp_2"]
        surface.tabs["cmp_2"] = .memory
        let request = CompanionSkillRequest(hostID: "alpha", companionID: "cmp_1", name: "triage")
        surface.requestSkill(request)
        XCTAssertEqual(surface.skillRequest, request)
        XCTAssertEqual(surface.browserPath, ["cmp_1"])
        XCTAssertEqual(surface.tabs["cmp_1"], .skills)
        XCTAssertEqual(surface.tabs["cmp_2"], .memory)
    }

    func testLinksInsideASkillBelongToItsFolder() {
        func path(_ link: String, skill: String = "/skills/triage/SKILL.md") -> String {
            skillCitation(FileCitation(path: link, line: 3), skillPath: skill).path
        }
        XCTAssertEqual(path("references/a.md"), "/skills/triage/references/a.md")
        XCTAssertEqual(path("./a.md"), "/skills/triage/a.md")
        XCTAssertEqual(path("/etc/hosts"), "/etc/hosts")
        XCTAssertEqual(path("~/a.md"), "~/a.md")
        XCTAssertEqual(path("a.md", skill: ""), "a.md")
        XCTAssertEqual(path("a.md", skill: "/SKILL.md"), "/a.md")
        XCTAssertEqual(skillCitation(FileCitation(path: "a.md", line: 3), skillPath: "/s/SKILL.md").line, 3)
    }

    // MARK: Reading

    func testTheViewerShowsTheRecordedTextAndClosesIt() async throws {
        let core = SkillCore()
        let model = FileViewerModel()
        let target = self.target
        await model.load(host: makeHost(core), path: "SKILL.md", reader: { try await $0.readSkillUse(target) })
        XCTAssertEqual(model.text, "# Triage")
        XCTAssertNil(model.problem)
        XCTAssertNil(model.editBase, "read-only")
        let open = try XCTUnwrap(core.opens.first)
        XCTAssertEqual([open.workspace_id, open.thread_id, open.tool_call_id, open.name], ["w", "t", "call-1", "triage"])
        XCTAssertEqual(core.closes, 1)
    }

    func testFailuresUseTheSkillWording() async throws {
        let cases: [(code: String, text: String, retry: Bool)] = [
            ("not_found", "This skill is no longer there.", true),
            ("skill_unreadable", "This skill can't be read.", false),
            ("forbidden", "You don't have access to this skill.", false),
            ("skill_too_large", "Too long: skills are capped at 64 KB.", false),
            ("method_not_found", "Skills need a newer Verde.", false),
            ("offline", "Connect to the computer to use skills.", true),
            ("invalid_response", "Couldn't reach the computer. Try again.", true),
        ]
        for item in cases {
            let core = SkillCore()
            core.set(code: item.code)
            let outcome = try await makeHost(core).readSkillUse(target)
            guard case .problem(let problem) = outcome else { XCTFail(item.code); continue }
            XCTAssertEqual(problem.title, "Couldn't open this skill")
            XCTAssertEqual(problem.detail, item.text, item.code)
            XCTAssertEqual(problem.retryable, item.retry, item.code)
            XCTAssertEqual(core.closes, 1)
        }
    }

    func testAnotherChatsTextIsNeverShown() async throws {
        let core = SkillCore()
        core.set(thread: "other")
        let outcome = try await makeHost(core).readSkillUse(target)
        XCTAssertEqual(outcome, .problem(.skill(nil)))
    }

    func testAReadThatNeverAnswersEnds() async throws {
        for (phase, code) in [("ready", "timeout"), ("offline", "offline")] {
            let core = SkillCore()
            core.set(pending: true, phase: phase)
            let outcome = try await makeHost(core).readSkillUse(target, wait: .milliseconds(150))
            XCTAssertEqual(outcome, .problem(.skill(code)))
            XCTAssertEqual(core.closes, 1)
        }
    }

    func testLeavingEndsTheRead() async throws {
        let core = SkillCore()
        core.set(pending: true)
        let host = makeHost(core)
        let target = self.target
        let read = Task { try await host.readSkillUse(target) }
        try await waitUntil("asked") { core.opens.count == 1 }
        read.cancel()
        do {
            _ = try await read.value
            XCTFail("a cancelled read has no outcome")
        } catch is CancellationError {}
        XCTAssertEqual(core.closes, 1)
    }

    func testAnEarlierReadDoesNotCloseTheNextOne() async throws {
        let core = SkillCore()
        core.set(pending: true)
        let host = makeHost(core)
        let target = self.target
        let first = Task { try await host.readSkillUse(target) }
        try await waitUntil("first asked") { core.opens.count == 1 }
        let second = Task { try await host.readSkillUse(target) }
        try await waitUntil("second asked") { core.opens.count == 2 }
        first.cancel()
        _ = try? await first.value
        XCTAssertEqual(core.closes, 0, "the second read still needs it")
        core.set()
        let outcome = try await second.value
        XCTAssertEqual(outcome, .bytes(Data("# Triage".utf8)))
        XCTAssertEqual(core.closes, 1)
    }
}
