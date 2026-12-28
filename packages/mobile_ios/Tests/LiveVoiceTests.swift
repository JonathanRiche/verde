import XCTest
@testable import VerdeApp

final class LiveProtocolTests: XCTestCase {
    func testLiveSupportIsDecodedOnlyWhenTheSnapshotChanges() {
        func snapshot(_ supported: Bool, voices: Int = 2) -> Data {
            let providers = (0..<voices).map { #"{"id":"p\#($0)","label":"P","protocol":"openai_realtime","voices":["a","b"]}"# }
            return Data(#"{"data":{"supported":\#(supported),"default_provider":"","providers":[\#(providers.joined(separator: ","))]}}"#.utf8)
        }
        var memo = LiveSupportMemo()
        XCTAssertTrue(memo.supported(nil), "true until the host reports")
        XCTAssertEqual(memo.decodes, 0)
        let off = snapshot(false)
        XCTAssertFalse(memo.supported(off))
        for _ in 0..<50 { XCTAssertFalse(memo.supported(off)) }
        XCTAssertEqual(memo.decodes, 1, "redraws reuse the value")
        XCTAssertTrue(memo.supported(snapshot(true, voices: 3)))
        XCTAssertEqual(memo.decodes, 2)
        XCTAssertTrue(memo.supported(nil), "host switch without a snapshot")
    }

    func testOpenAIEvents() {
        let proto = RealtimeProtocol(protocolName: "openai_realtime", provider: "openai")
        let pcm = Data([0, 1, 2, 3]).base64EncodedString()
        XCTAssertEqual(proto.parse(#"{"type":"response.output_audio.delta","delta":"\#(pcm)"}"#), [.audio(Data([0, 1, 2, 3]))])
        XCTAssertEqual(proto.parse(#"{"type":"response.audio.delta","delta":"\#(pcm)"}"#), [.audio(Data([0, 1, 2, 3]))])
        XCTAssertEqual(proto.parse(#"{"type":"response.audio_transcript.delta","delta":"Hel"}"#), [.assistantText("Hel")])
        XCTAssertEqual(proto.parse(#"{"type":"response.output_audio_transcript.delta","delta":"lo"}"#), [.assistantText("lo")])
        XCTAssertEqual(proto.parse(#"{"type":"conversation.item.input_audio_transcription.completed","transcript":"hey"}"#), [.userText("hey", item: nil)])
        XCTAssertEqual(proto.parse(#"{"type":"conversation.item.input_audio_transcription.delta","delta":"he"}"#),
                       [.userTextPartial("he", cumulative: false, item: nil)])
        XCTAssertEqual(proto.parse(#"{"type":"input_audio_buffer.speech_started"}"#), [.speechStarted])
        XCTAssertEqual(proto.parse(#"{"type":"response.function_call_arguments.done","call_id":"c1","name":"companion_status","arguments":"{}"}"#),
                       [.toolCall(id: "c1", name: "companion_status", arguments: "{}")])
        XCTAssertEqual(proto.parse(#"{"type":"session.updated"}"#), [.ready])
        XCTAssertEqual(proto.parse(#"{"type":"error","error":{"message":"bad"}}"#), [.error("bad")])
        XCTAssertEqual(proto.parse("not json"), [])
    }

    func testXAISetupUsesTheNestedAudioSession() throws {
        let proto = RealtimeProtocol(protocolName: "openai_realtime", provider: "xai")
        // Same fields as desktop and Android (keys sorted here).
        XCTAssertEqual(proto.setup(instructions: "Hi", model: "grok-voice-3.0", voice: "eve", tools: [], reasoningEffort: "high", keyterms: ["Verde"]),
                       #"{"session":{"audio":{"input":{"format":{"rate":24000,"type":"audio/pcm"},"transcription":{"keyterms":["Verde"],"model":"grok-transcribe"}},"output":{"format":{"rate":24000,"type":"audio/pcm"}}},"instructions":"Hi","reasoning":{"effort":"high"},"resumption":{"enabled":true},"turn_detection":{"type":"server_vad"},"voice":"eve"},"type":"session.update"}"#)
        let plain = proto.setup(instructions: "Hi", model: "m", voice: "eve", tools: [])
        XCTAssertFalse(plain.contains("reasoning"))
        XCTAssertFalse(plain.contains("keyterms"))
        XCTAssertFalse(plain.contains("input_audio_format"))
        XCTAssertEqual(proto.parse(#"{"type":"conversation.created","conversation":{"id":"conv_1"}}"#), [.conversation("conv_1")])
        XCTAssertEqual(proto.parse(#"{"type":"conversation.created","conversation":{}}"#), [])
        XCTAssertEqual(proto.parse(#"{"type":"session.updated","session":{"voice":"Ara"}}"#), [.configured(voice: "Ara")])
        // Items replayed after a resume add no transcript lines.
        XCTAssertEqual(proto.parse(#"{"type":"conversation.item.added","item":{"id":"i","role":"user","content":[{"transcript":"Hi"}]}}"#), [])
        XCTAssertEqual(proto.parse(#"{"type":"conversation.item.added","item":{"id":"j","role":"assistant","content":[{"transcript":"Hi"}]}}"#), [])
        XCTAssertEqual(resumeURL("wss://api.x.ai/v1/realtime?model=grok-voice-3.0", conversationID: "conv_1"),
                       "wss://api.x.ai/v1/realtime?model=grok-voice-3.0&conversation_id=conv_1")
        XCTAssertEqual(resumeURL("wss://h/x", conversationID: "a&b"), "wss://h/x?conversation_id=a%26b")
        let raw = #"{"intent_id":"i","status":"ready","reasoning_effort":"high","keyterms":["Verde","Moss",""]}"#
        let session = try JSONDecoder().decode(LiveVoiceSession.self, from: Data(raw.utf8))
        XCTAssertEqual(session.reasoning_effort, "high")
        XCTAssertEqual(session.keyterms, ["Verde", "Moss"])
    }

    func testGeminiEvents() {
        let proto = RealtimeProtocol(protocolName: "gemini_live", provider: "google")
        XCTAssertEqual(proto.parse(#"{"setupComplete":{}}"#), [.ready])
        let pcm = Data([5, 6]).base64EncodedString()
        let content = #"{"serverContent":{"interrupted":true,"outputTranscription":{"text":"Hi"},"modelTurn":{"parts":[{"inlineData":{"mimeType":"audio/pcm;rate=24000","data":"\#(pcm)"}}]},"turnComplete":true}}"#
        XCTAssertEqual(proto.parse(content), [.interrupted, .assistantText("Hi"), .audio(Data([5, 6])), .turnComplete])
        let call = proto.parse(#"{"toolCall":{"functionCalls":[{"id":"f1","name":"decide_approval","args":{"approve":true}}]}}"#)
        XCTAssertEqual(call, [.toolCall(id: "f1", name: "decide_approval", arguments: #"{"approve":true}"#)])
        XCTAssertEqual(proto.parse(#"{"goAway":{"timeLeft":"10s"}}"#), [.goAway])
    }
}

final class LiveVoicePickerTests: XCTestCase {
    func testVoiceOptionsDecodeAndOlderDesktopsFallBackToIDs() throws {
        let modern = #"{"providers":[{"id":"xai","voice":"ARA","voices":["eve","ara"],"voice_options":[{"id":"eve","name":"Eve","description":"Female · multilingual"},{"id":"ara","name":"Ara","description":"Female · multilingual"},{"name":"no id"}]}]}"#
        let provider = try XCTUnwrap(JSONDecoder().decode(LiveVoiceView.self, from: Data(modern.utf8)).providers.first)
        XCTAssertEqual(provider.pickerVoices.map(\.name), ["Eve", "Ara"])
        XCTAssertEqual(provider.pickerVoices.first?.detail, "Female · multilingual")
        XCTAssertEqual(provider.selectedVoiceID, "ara")

        let old = #"{"providers":[{"id":"xai","voice":"gone1234","voices":["eve","ara"]}]}"#
        let legacy = try XCTUnwrap(JSONDecoder().decode(LiveVoiceView.self, from: Data(old.utf8)).providers.first)
        XCTAssertEqual(legacy.pickerVoices.map(\.id), ["eve", "ara", "gone1234"])
        XCTAssertEqual(legacy.pickerVoices.last?.detail, "Saved voice")
        XCTAssertEqual(legacy.selectedVoiceID, "gone1234")
    }
}

final class LiveToolTests: XCTestCase {
    func testReplyContextPreservesQualificationsAndRequestIdentity() throws {
        let qualified = "Done. " + String(repeating: "detail ", count: 150) + "However, the second pane could not be closed."
        XCTAssertTrue(companionUpdateText(qualified).contains("second pane could not be closed"))
        let raw = #"{"requests":[{"intent_id":"r1","workspace_id":"w","thread_id":"moss","turn_id":"voice:r1","prompt":"close pane","status":"completed","reply":"Done"}]}"#
        let view = try JSONDecoder().decode(LiveVoiceView.self, from: Data(raw.utf8))
        XCTAssertEqual(view.requests.first?.turn_id, "voice:r1")
        XCTAssertEqual(view.requests.first?.finished, true)
        XCTAssertEqual(LiveToolName.stopCompanion, "stop_companion")
    }

    private let pending = [
        NeedsYouItem(workspaceID: "w1", threadID: "t1", title: "Deploy API", workspaceLabel: "backend", reason: "Needs approval"),
        NeedsYouItem(workspaceID: "w2", threadID: "t2", title: "Deploy web", workspaceLabel: "frontend", reason: "Needs approval"),
        NeedsYouItem(workspaceID: "w3", threadID: "t3", title: "Fix tests", workspaceLabel: "backend", reason: "Needs input"),
    ]

    func testApprovalMatching() {
        XCTAssertEqual(matchApproval("deploy api", pending), .found(pending[0]))
        XCTAssertEqual(matchApproval("frontend", pending), .found(pending[1]), "workspace names count")
        XCTAssertEqual(matchApproval("deploy", pending), .ambiguous)
        XCTAssertEqual(matchApproval("fix tests", pending), .notFound, "blocked chats aren't approvals")
        XCTAssertEqual(matchApproval("", pending), .ambiguous)
        XCTAssertEqual(matchApproval("", [pending[0]]), .found(pending[0]))
        XCTAssertEqual(matchApproval("", []), .notFound)
    }
}

final class LiveReadOutTests: XCTestCase {
    private let plain = ChatApprovalRequest(kind: "command", text: "make all", exact: true, whole: true, speaker: "Codex",
                                            says: "Build it", notes: ["Runs in the background.", "With timeout: 5"], warnings: [])

    /// The desktop's test (`read_out.zig`) has the same cases.
    func testACommandCountsAsReadOutOnlyWithAllItsCharacters() {
        let cases: [(String, String, Bool)] = [
            ("make all", "Codex wants to run: make all\nAllow it?", true),
            ("make all", "Codex wants to run make all. Codex says: build. Allow it?", true),
            ("make all", "Codex wants to run make. Allow it?", false),
            ("make all", "Codex wants to build everything. Allow it?", false),
            ("make all", "Codex wants to run make allow", false),
            ("make all", "remake all", false),
            ("rm -rf build/", "It wants to run: rm -rf build/", true),
            ("rm -rf build/", "It wants to run R M dash R F build slash. Allow it?", true),
            ("rm -rf build/", "It wants to run rm rf build", false),
            ("a && b", "a and and b", true),
            ("a && b", "a and b", false),
            ("cat src/main.zig", "cat src slash main dot zig", true),
            ("cat src/main.zig", "cat src/main.zig, okay?", true),
            ("cat src/main.zig", "cat source main zig", false),
            ("cat .env", "cat .env", true),
            ("ls .", "It wants to run ls. Allow it?", false),
            ("ls .", "It wants to run ls dot. Allow it?", true),
            ("sh -c \"x\"", "sh dash c quote x quote", true),
            ("sh -c \"x\"", "sh -c x", false),
            ("make", "", false),
        ]
        for (text, heard, wanted) in cases { XCTAssertEqual(readOut(text, heard), wanted, "\(text) | \(heard)") }
    }

    func testOnlyAShortPlainCommandIsOfferedForAYes() {
        let offer = approvalOffer(plain)
        XCTAssertEqual(offer.say, "Codex wants to run: make all\nRuns in the background.\nWith timeout: 5\nCodex says: Build it\nAllow it?")
        XCTAssertTrue(heardAll(offer.required ?? "", "Codex wants to run make all. Runs in the background, with timeout 5. Allow it?"))
        XCTAssertFalse(heardAll(offer.required ?? "", "Codex wants to run make all. Allow it?"))
        // An older computer sends no request text.
        XCTAssertEqual(approvalOffer(nil).say, "I can't see what this request would run. Open the chat to approve it. I can deny it for you.")
        func say(_ change: (inout ChatApprovalRequest) -> Void) -> String {
            var request = plain
            change(&request)
            let offer = approvalOffer(request)
            XCTAssertNil(offer.required)
            return offer.say.replacingOccurrences(of: " Open the chat to approve it. I can deny it for you.", with: "")
        }
        XCTAssertEqual(say { $0.text = String(repeating: "x", count: 201) }, "This request is too long to read out.")
        XCTAssertEqual(say { $0.text = "ls\nmake" }, "This request is too long to read out.")
        XCTAssertEqual(say { $0.whole = false }, "This request is incomplete.")
        XCTAssertEqual(say { $0.exact = false }, "This request has characters I can't read out.")
        XCTAssertEqual(say { $0.text = "ls é" }, "This request has characters I can't read out.")
        XCTAssertEqual(say { $0.kind = "file_change" }, "This request has to be read in the chat.")
    }

    func testAYesCountsAfterTheWholeReadingWasPlayedAndAnswered() {
        var reading = ApprovalReading()
        XCTAssertEqual(reading.answer(now: 0), .never)
        reading.offer(chat: "c", request: "1", required: "make all")
        XCTAssertEqual(reading.answer(now: 0), .unread)
        reading.began()
        reading.said("Codex wants to run ")
        reading.audio(bytes: 96_000, rate: 24_000, now: 1) // two seconds
        reading.said("make all. Allow it?")
        reading.ended()
        // Written down, but not all of it played yet.
        reading.userSpoke(now: 2)
        XCTAssertEqual(reading.answer(now: 2), .unread)
        XCTAssertEqual(reading.answer(now: 3), .wait)
        reading.interrupted(now: 4)
        XCTAssertEqual(reading.answer(now: 4), .counts)

        // Talked over: it has to be read again, and is left to the chat in the end.
        reading.offer(chat: "c", request: "2", required: "make all")
        reading.said("Codex wants to run make all.")
        reading.audio(bytes: 96_000, rate: 24_000, now: 5)
        reading.ended()
        reading.interrupted(now: 6)
        reading.said("make all")
        reading.ended()
        XCTAssertEqual(reading.answer(now: 9), .unread)
        reading.offer(chat: "c", request: "2", required: "make all")
        XCTAssertEqual(reading.answer(now: 9), .unread)
        reading.offer(chat: "c", request: "2", required: "make all")
        XCTAssertEqual(reading.answer(now: 9), .never)
        // Another request starts afresh, and one that can't be read out never gets a yes.
        reading.offer(chat: "c", request: "3", required: "ls")
        XCTAssertEqual(reading.answer(now: 9), .unread)
        reading.offer(chat: "c", request: "4", required: nil)
        XCTAssertEqual(reading.answer(now: 9), .never)
    }
}

@MainActor
final class CompanionLiveButtonParityTests: XCTestCase {
    func testPureStatesLabelsAndDescriptionsMatchAndroidParity() {
        XCTAssertEqual(companionLiveButtonState(phase: .idle, liveSupported: true, online: true, isActive: true), .ready)
        XCTAssertEqual(companionLiveButtonState(phase: .connecting, liveSupported: true, online: true, isActive: true), .connecting)
        XCTAssertEqual(companionLiveButtonState(phase: .live, liveSupported: true, online: true, isActive: true), .active)
        XCTAssertEqual(companionLiveButtonState(phase: .idle, liveSupported: true, online: false, isActive: true), .offline)
        XCTAssertEqual(companionLiveButtonState(phase: .idle, liveSupported: false, online: true, isActive: true), .unsupported)
        XCTAssertEqual(companionLiveButtonState(phase: .idle, liveSupported: true, online: true, isActive: false), .switching)

        XCTAssertEqual(companionLiveButtonLabel(.ready), "Live")
        XCTAssertEqual(companionLiveButtonLabel(.connecting), "Connecting…")
        XCTAssertEqual(companionLiveButtonLabel(.active), "End live")
        XCTAssertEqual(companionLiveButtonLabel(.offline), "Live")
        XCTAssertEqual(companionLiveButtonLabel(.unsupported), "Live")

        XCTAssertEqual(companionLiveButtonDescription(.ready, companionName: "Juniper", hostLabel: "Lightning"),
                       "Start live voice chat with Juniper")
        XCTAssertEqual(companionLiveButtonDescription(.connecting, companionName: "Juniper", hostLabel: "Lightning"),
                       "Cancel live voice chat with Juniper")
        XCTAssertEqual(companionLiveButtonDescription(.active, companionName: "Juniper", hostLabel: "Lightning"),
                       "End live voice chat with Juniper")
        XCTAssertEqual(companionLiveButtonDescription(.offline, companionName: "Juniper", hostLabel: "Lightning"),
                       "Live voice unavailable: Lightning is offline")
        XCTAssertEqual(companionLiveButtonDescription(.unsupported, companionName: "Juniper", hostLabel: "Lightning"),
                       "Live voice unavailable: update verde on Lightning")
    }

    func testPermissionDeniedSetsClearFailureAndEndResetsTarget() async throws {
        let harness = ChatHarness()
        try await harness.launch()
        let companion = CompanionModel(browse: harness.browse)
        let voice = CompanionVoice()
        let live = LiveVoice(companion: companion, speech: voice)
        live.requestRecordPermission = { false }

        await live.start(companionID: "juniper")
        XCTAssertEqual(live.failure, "Allow Microphone access for verde in Settings to talk live.")
        XCTAssertNil(live.activeCompanionID, "teardown clears target after failure")

        live.dismissFailure()
        XCTAssertEqual(live.phase, .idle)
        live.end()
        XCTAssertEqual(live.phase, .idle)
        await harness.close()
    }

    private final class SessionLog: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String] = []
        func add(_ item: String) { lock.lock(); items.append(item); lock.unlock() }
        var all: [String] { lock.lock(); defer { lock.unlock() }; return items }
    }

    func testEndRightAfterToggleBeforeStartTaskRunsNeverActivatesAudioSession() async throws {
        let harness = ChatHarness()
        try await harness.launch()
        let companion = CompanionModel(browse: harness.browse)
        let voice = CompanionVoice()
        let log = SessionLog()
        let queue = DispatchQueue(label: "live-voice-toggle-race-test")
        let session = LiveAudioSession(backend: .init(
            activate: { log.add("activate") },
            deactivate: { log.add("deactivate") }
        ), queue: queue)
        let live = LiveVoice(companion: companion, speech: voice, audioSession: session)
        live.requestRecordPermission = { true }

        live.toggle(companionID: "juniper")
        XCTAssertEqual(live.phase, .connecting)
        // User taps End/Cancel immediately before the spawned Task runs start().
        live.end()
        XCTAssertEqual(live.phase, .idle)

        // Let the cancelled Task and audio queue drain.
        for _ in 0..<5 { await Task.yield() }
        let drained = expectation(description: "queue drained")
        queue.async { drained.fulfill() }
        await fulfillment(of: [drained], timeout: 5)

        XCTAssertEqual(live.phase, .idle)
        XCTAssertFalse(voice.suspended)
        XCTAssertEqual(log.all, [], "a call cancelled before start() runs must never activate the audio session")
        await harness.close()
    }

    func testEndDuringConnectingDeactivatesAudioSessionAndAllowsImmediateRestart() async throws {
        let harness = ChatHarness()
        try await harness.launch()
        let companion = CompanionModel(browse: harness.browse)
        let voice = CompanionVoice()
        let log = SessionLog()
        let queue = DispatchQueue(label: "live-voice-connecting-end-test")
        let session = LiveAudioSession(backend: .init(
            activate: { log.add("activate") },
            deactivate: { log.add("deactivate") }
        ), queue: queue)
        let live = LiveVoice(companion: companion, speech: voice, audioSession: session)

        var firstPermissionGate: CheckedContinuation<Bool, Never>?
        var permissionCalls = 0
        live.requestRecordPermission = {
            permissionCalls += 1
            if permissionCalls == 1 {
                return await withCheckedContinuation { firstPermissionGate = $0 }
            }
            return false
        }

        let firstStart = Task { await live.start(companionID: "juniper") }
        try await waitUntil("first permission prompt") { firstPermissionGate != nil }
        // Let audioSession.begin() activate on the audio queue while connecting.
        let activated = expectation(description: "activated")
        queue.async { activated.fulfill() }
        await fulfillment(of: [activated], timeout: 5)

        // End while still connecting (before run() was ever called).
        live.end()
        XCTAssertEqual(live.phase, .idle)

        let deactivated = expectation(description: "deactivated")
        queue.async { deactivated.fulfill() }
        await fulfillment(of: [deactivated], timeout: 5)
        try await waitUntil("speech resumed") { !voice.suspended }

        XCTAssertEqual(log.all, ["activate", "deactivate"])

        // A second start must work immediately even before the first permission prompt resolves.
        await live.start(companionID: "juniper")
        XCTAssertEqual(permissionCalls, 2)
        XCTAssertEqual(live.failure, "Allow Microphone access for verde in Settings to talk live.")

        // Resolving the abandoned first start must not clobber state.
        firstPermissionGate?.resume(returning: true)
        await firstStart.value
        XCTAssertEqual(live.failure, "Allow Microphone access for verde in Settings to talk live.")

        await harness.close()
    }
}

@MainActor
final class LiveStatusEntryTests: XCTestCase {
    func testNormalVoiceToolReadsChangingCrewWithoutForegroundPolling() async throws {
        let rpc = FakeCompanionRPC()
        let previous = CompanionModel.makeRPC
        CompanionModel.makeRPC = { _, _ in rpc }
        defer { CompanionModel.makeRPC = previous }
        let harness = ChatHarness()
        try await harness.launch()
        let companion = CompanionModel(browse: harness.browse)
        rpc.replies[.list] = [.ok(#"{"revision":1,"active_id":"juniper","companions":[{"id":"juniper","name":"Juniper","workspace_id":"home","thread_id":"parent"}]}"#)]
        let old = #"{"links":[{"link_id":"l","workspace_id":"ws","local_thread_id":"t","status":"failed","turn_id":"old"},{"workspace_id":"ws","local_thread_id":"old1","status":"failed"},{"workspace_id":"ws","local_thread_id":"old2","status":"failed"},{"workspace_id":"ws","local_thread_id":"old3","status":"failed"},{"workspace_id":"ws","local_thread_id":"t","status":"failed","host":{"runtime_id":"remote","label":"Other host"}}]}"#
        let newer = old.replacingOccurrences(of: #""status":"failed","turn_id":"old""#, with: #""status":"running","turn_id":"new""#)
        rpc.replies[.linksList] = [.ok(old), .ok(old), .ok(newer), .fail(.remote(code: "offline")), .ok("{}"), .ok(#"{"links":[]}"#)]
        await companion.refresh() // Leave the UI cache failed throughout the voice session.
        let live = LiveVoice(companion: companion, speech: CompanionVoice())
        func status() async throws -> [String: Any] {
            let output = await live.runTool(LiveToolName.companionStatus, "{}", generation: 0)
            return try XCTUnwrap(jsonObject(output) as? [String: Any])
        }
        let first = try await status()
        XCTAssertEqual((first["crew"] as? [[String: Any]])?.first?["status"] as? String, "Failed")
        let next = try await status()
        let crew = try XCTUnwrap(next["crew"] as? [[String: Any]])
        XCTAssertEqual(crew.first?["status"] as? String, "Running")
        XCTAssertEqual(crew.first?["turn_id"] as? String, "new")
        XCTAssertTrue(crew.dropFirst().allSatisfy { $0["status"] as? String == "Failed" })
        XCTAssertEqual(crew.last?["runtime_id"] as? String, "remote")
        XCTAssertEqual(next["home_workspace_id"] as? String, "home")
        XCTAssertEqual(next["parent_thread_id"] as? String, "parent")
        XCTAssertEqual(companion.crew.first?.status, "failed", "Tool result must not reuse foreground cache")
        let unavailable = try await status()
        XCTAssertEqual(unavailable["error"] as? String, "status_unavailable")
        XCTAssertNil(unavailable["crew"])
        let incomplete = try await status()
        XCTAssertEqual(incomplete["error"] as? String, "status_unavailable")
        XCTAssertNil(incomplete["crew"])
        let empty = try await status()
        XCTAssertEqual(empty["freshness"] as? String, "fresh")
        XCTAssertEqual((empty["crew"] as? [[String: Any]])?.count, 0)
        let wrongHost = await companion.liveStatus(companionID: "juniper", hostID: "other-host")
        XCTAssertEqual((jsonObject(wrongHost) as? [String: Any])?["error"] as? String, "scope_changed")
        let wrongThread = await companion.liveStatus(companionID: "juniper", target: LiveVoiceCompanion(id: "juniper", name: "Juniper", workspace_id: "home", thread_id: "different"))
        XCTAssertEqual((jsonObject(wrongThread) as? [String: Any])?["error"] as? String, "scope_changed")
        XCTAssertEqual(rpc.count(.linksList), 6)
        XCTAssertTrue(rpc.calls.filter { $0.method == .linksList }.allSatisfy {
            $0.params["workspace_id"] as? String == "home" && $0.params["parent_thread_id"] as? String == "parent"
        })
        await harness.close()
    }
}

@MainActor
final class LiveHandoffCallsTests: XCTestCase {
    func testFindingsWaitForAcknowledgementIncludingResponseStartGap() {
        let gate = LiveResponseGate()
        gate.started()
        gate.requested()
        gate.finished()
        XCTAssertFalse(gate.isIdle)
        gate.started()
        XCTAssertFalse(gate.isIdle)
        gate.finished()
        XCTAssertTrue(gate.isIdle)
        gate.requested()
        XCTAssertFalse(gate.isIdle)
        gate.cancelRequested()
        XCTAssertTrue(gate.isIdle)
        gate.reset()
        XCTAssertTrue(gate.isIdle)
        let proto = RealtimeProtocol(protocolName: "openai_realtime", provider: "openai")
        XCTAssertEqual(proto.parse(#"{"type":"response.created"}"#), [.responseStarted])
    }

    /// Feeds the gate a provider's messages the way a call does.
    private func hear(_ gate: LiveResponseGate, _ proto: RealtimeProtocol, _ message: String) {
        for event in proto.parse(message) {
            switch event {
            case .responseStarted, .audio, .assistantText: gate.started()
            case .toolCall: gate.called()
            case .turnComplete: gate.finished()
            default: break
            }
        }
    }

    private func answer(_ gate: LiveResponseGate, _ proto: RealtimeProtocol, _ id: String) {
        gate.answered(next: Array(proto.toolResult(id: id, name: LiveToolName.companionStatus, output: "{}").dropFirst()))
    }

    func testFindingsAreSpokenAfterGeminiGoesOnInTheTurnThatCalledATool() {
        let proto = RealtimeProtocol(protocolName: "gemini_live", provider: "gemini")
        let call = #"{"toolCall":{"functionCalls":[{"id":"f1","name":"ask_companion","args":{}},{"id":"f2","name":"companion_status","args":{}}]}}"#
        let speech = #"{"serverContent":{"outputTranscription":{"text":"On it."}}}"#
        let done = #"{"serverContent":{"turnComplete":true}}"#
        let gate = LiveResponseGate()
        // It speaks, calls two tools, and goes on in the same turn.
        hear(gate, proto, speech)
        hear(gate, proto, call)
        answer(gate, proto, "f1")
        answer(gate, proto, "f2")
        XCTAssertEqual(gate.takeAsk(), [], "Gemini is never asked to go on")
        XCTAssertFalse(gate.isIdle)
        hear(gate, proto, speech)
        hear(gate, proto, done)
        XCTAssertTrue(gate.isIdle, "the companion's findings would wait until the user speaks again")
        // The turn ended with the calls: their results start one new turn.
        hear(gate, proto, call)
        XCTAssertFalse(gate.isIdle)
        answer(gate, proto, "f1")
        answer(gate, proto, "f2")
        XCTAssertFalse(gate.isIdle)
        hear(gate, proto, speech)
        hear(gate, proto, done)
        XCTAssertTrue(gate.isIdle)
    }

    func testTheModelIsAskedToGoOnOnceAfterAllItsToolCalls() {
        let proto = RealtimeProtocol(protocolName: "openai_realtime", provider: "xai")
        func call(_ id: String) -> String {
            #"{"type":"response.function_call_arguments.done","call_id":"\#(id)","name":"companion_status","arguments":"{}"}"#
        }
        let gate = LiveResponseGate()
        hear(gate, proto, #"{"type":"response.created"}"#)
        hear(gate, proto, call("c1"))
        answer(gate, proto, "c1")
        XCTAssertEqual(gate.takeAsk(), [], "refused while the response is still open")
        hear(gate, proto, call("c2"))
        hear(gate, proto, #"{"type":"response.done"}"#)
        XCTAssertEqual(gate.takeAsk(), [], "c2 has no result yet")
        XCTAssertFalse(gate.isIdle)
        answer(gate, proto, "c2")
        XCTAssertEqual(gate.takeAsk().count, 1)
        XCTAssertEqual(gate.takeAsk(), [], "asked once")
        XCTAssertFalse(gate.isIdle)
        hear(gate, proto, #"{"type":"response.created"}"#)
        hear(gate, proto, #"{"type":"response.done"}"#)
        XCTAssertTrue(gate.isIdle)
        // A repeated call and a failed write leave nothing behind.
        gate.called()
        gate.dropped()
        XCTAssertTrue(gate.isIdle)
    }

    func testDelayedDuplicateAndReconnectReplayShareOneHandoffButNewFollowupRuns() async throws {
        let calls = LiveHandoffCalls()
        var starts = 0
        var gate: CheckedContinuation<String, Never>?
        let first = Task { await calls.result(id: "call-1") { starts += 1; return await withCheckedContinuation { gate = $0 } } }
        try await waitUntil("pending voice handoff") { starts == 1 && gate != nil }
        let duplicate = Task { await calls.result(id: "call-1") { starts += 1; return "wrong duplicate" } }
        await Task.yield()
        gate?.resume(returning: #"{"accepted":true,"request_id":"request-1"}"#)
        let accepted = await first.value
        let repeated = await duplicate.value
        XCTAssertEqual(accepted, repeated)
        let replay = await calls.result(id: "call-1") { starts += 1; return "wrong replay" }
        XCTAssertEqual(replay, accepted)
        XCTAssertEqual(starts, 1)
        let proto = RealtimeProtocol(protocolName: "openai_realtime", provider: "openai")
        XCTAssertTrue(proto.toolResult(id: "call-1", name: LiveToolName.askCompanion, output: accepted).first?.contains("function_call_output") == true)
        XCTAssertTrue(proto.inject(companionUpdateText("The companion redesign shipped. Broader redesign is deferred.")).first?.contains("Broader redesign is deferred") == true)
        _ = await calls.result(id: "new-user-followup") { starts += 1; return "new request" }
        XCTAssertEqual(starts, 2)
        calls.clear()
    }

    func testLiveCallCompanionAndStopTurnsIgnoreOtherCompanionOnScreen() {
        let moss = CompanionRow(id: "moss", name: "Moss", thread_id: "t-moss")
        let wren = CompanionRow(id: "wren", name: "Wren", thread_id: "t-wren")

        // When a call targets Moss, switching the UI's active companion to Wren keeps targeting Moss.
        XCTAssertEqual(liveCallCompanion(companions: [moss, wren], active: wren, activeCompanionID: "moss")?.id, "moss")
        // If the called companion disappeared, do not silently redirect to another companion.
        XCTAssertNil(liveCallCompanion(companions: [wren], active: wren, activeCompanionID: "moss"))
        // Without a pinned call companion, fall back to the active companion.
        XCTAssertEqual(liveCallCompanion(companions: [moss, wren], active: wren, activeCompanionID: nil)?.id, "wren")

        let wrenReq = LiveVoiceRequest(
            intent_id: "i-wren", workspace_id: "ws", thread_id: "t-wren", turn_id: "turn-wren-req",
            prompt: "work", status: "running", reply: "", error_code: nil
        )
        let mossReq = LiveVoiceRequest(
            intent_id: "i-moss", workspace_id: "ws", thread_id: "t-moss", turn_id: "turn-moss-req",
            prompt: "work", status: "running", reply: "", error_code: nil
        )
        // Stopping Moss while Wren has a running request and visible transcript must not cancel Wren's turn.
        XCTAssertTrue(liveStopTurnIDs(
            requests: [wrenReq], workspace: "ws", thread: "t-moss",
            transcriptWorkspace: "ws", transcriptThread: "t-wren", transcriptTurnID: "turn-wren-visible"
        ).isEmpty)
        // When Moss has a running request, only Moss's turn is collected.
        XCTAssertEqual(liveStopTurnIDs(
            requests: [wrenReq, mossReq], workspace: "ws", thread: "t-moss",
            transcriptWorkspace: "ws", transcriptThread: "t-wren", transcriptTurnID: "turn-wren-visible"
        ), Set(["turn-moss-req"]))
        // When Moss's own transcript is visible, its turn is included too.
        XCTAssertEqual(liveStopTurnIDs(
            requests: [mossReq], workspace: "ws", thread: "t-moss",
            transcriptWorkspace: "ws", transcriptThread: "t-moss", transcriptTurnID: "turn-moss-visible"
        ), Set(["turn-moss-req", "turn-moss-visible"]))
    }
}
