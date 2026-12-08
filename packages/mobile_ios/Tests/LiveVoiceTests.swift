import XCTest
@testable import VerdeApp

final class LiveProtocolTests: XCTestCase {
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
}
