import XCTest
import SwiftUI
@testable import VerdeApp

/// Scripted daemon: each call pops the next reply for its method and records the params.
final class FakeCompanionRPC: CompanionRPC {
    enum Reply { case ok(String), fail(CompanionRPCError) }
    private(set) var calls: [(method: CompanionMethod, params: [String: Any])] = []
    var replies: [CompanionMethod: [Reply]] = [:]

    func call(_ method: CompanionMethod, params: Data) async throws -> Data {
        calls.append((method, (try? JSONSerialization.jsonObject(with: params)) as? [String: Any] ?? [:]))
        guard var queue = replies[method], !queue.isEmpty else { throw CompanionRPCError.remote(code: "unscripted") }
        let reply = queue.removeFirst()
        replies[method] = queue
        switch reply {
        case .ok(let json): return Data(json.utf8)
        case .fail(let error): throw error
        }
    }
    func count(_ method: CompanionMethod) -> Int { calls.filter { $0.method == method }.count }
}

private let wireList = """
{"revision":7,"active_id":"b","companions":[
 {"id":"b","name":"Juniper","look":"moss","shape":"cube","color":"#FF3B3B","scope":"selected","scope_workspace_ids":["ws-1"],
  "autonomy":"careful","provider":"claude","model":"opus","thread_id":"chat-1","workspace_id":"companions","orders":"Never push to main.",
  "sort_index":2,"created_at_ms":20,"updated_at_ms":30},
 {"id":"a","name":"Otto","look":"dragon","shape":"star","color":"teal","scope":"galaxy","autonomy":"reckless","sort_index":1}
]}
"""

final class CompanionListTests: XCTestCase {
    func testDecodesRowsSortedWithLenientEnums() async throws {
        let rpc = FakeCompanionRPC()
        rpc.replies[.list] = [.ok(wireList)]
        let list = try await CompanionClient(rpc: rpc).list()
        XCTAssertEqual(list.revision, 7)
        XCTAssertEqual(list.companions.map(\.id), ["a", "b"], "sorted by sort_index")
        let juniper = try XCTUnwrap(list.active)
        XCTAssertEqual(juniper.name, "Juniper")
        XCTAssertEqual(juniper.look, .moss)
        XCTAssertEqual(juniper.color, .hex("#ff3b3b"), "hex is lowercased")
        XCTAssertEqual(juniper.scope, .selected)
        XCTAssertEqual(juniper.scope_workspace_ids, ["ws-1"])
        XCTAssertEqual(juniper.autonomy, .careful)
        XCTAssertEqual(juniper.workspace_id, "companions")
        XCTAssertEqual(juniper.orders, "Never push to main.")

        // Values from a newer peer render as the defaults and never crash.
        let otto = list.companions[0]
        XCTAssertEqual(otto.look, .cubby)
        XCTAssertEqual(otto.shape, .cube)
        XCTAssertEqual(otto.color, .auto)
        XCTAssertEqual(otto.scope, .all)
        XCTAssertEqual(otto.autonomy, .steady)
        XCTAssertEqual(otto.lookRaw, "dragon", "the wire string is kept")
    }

    func testActiveFallsBackToFirstAndNamesAreCaseInsensitive() {
        let list = CompanionList(active_id: "gone", companions: [CompanionRow(id: "x", name: "Kai", sort_index: 1)])
        XCTAssertEqual(list.active?.id, "x")
        XCTAssertTrue(list.nameTaken("kai"))
        XCTAssertFalse(list.nameTaken("kai", except: "x"))
        XCTAssertFalse(list.isFull)
    }

    func testCompanionThreadsAreEveryCompanionsOwnChat() {
        let list = CompanionList(companions: [CompanionRow(id: "x", name: "Kai", thread_id: "t1"), CompanionRow(id: "y", name: "Pip")])
        XCTAssertEqual(companionThreadIDs(list), ["t1"])
    }
}

final class CompanionMutationTests: XCTestCase {
    func testCreateNeverSendsScopeAndDropsShapeForOtherLooks() async throws {
        let rpc = FakeCompanionRPC()
        rpc.replies[.create] = [.ok(#"{"revision":8,"companion":{"id":"c","name":"Pip","look":"leo"}}"#)]
        let draft = CompanionDraft(name: "  Pip ", appearance: CompanionAppearance(look: .leo, shape: .heart, color: .original), autonomy: .autonomous)
        let reply = try await CompanionClient(rpc: rpc).create(draft)
        XCTAssertEqual(reply.revision, 8)
        XCTAssertEqual(reply.companion?.id, "c")
        let sent = try XCTUnwrap(rpc.calls.first?.params)
        XCTAssertEqual(sent["name"] as? String, "Pip")
        XCTAssertEqual(sent["look"] as? String, "leo")
        XCTAssertEqual(sent["shape"] as? String, "cube", "shape only travels for Cubby")
        XCTAssertEqual(sent["color"] as? String, "original")
        XCTAssertEqual(sent["autonomy"] as? String, "autonomous")
        XCTAssertNil(sent["scope"])
    }

    func testDefaultDraftIsCubbyCubeAutoSteady() {
        let draft = CompanionDraft(name: "Kai")
        XCTAssertEqual([draft.look, draft.shape, draft.color, draft.autonomy], ["cubby", "cube", "auto", "steady"])
        XCTAssertEqual(CompanionLook.allCases.first, .cubby, "Cubby is first in every picker")
    }

    func testUpdateSendsOnlyChangedFields() async throws {
        let rpc = FakeCompanionRPC()
        rpc.replies[.update] = [.ok(#"{"revision":9,"companion":{"id":"b","name":"June"}}"#)]
        var patch = CompanionPatch(name: "June")
        patch.scope = .selected
        patch.scope_workspace_ids = ["ws-2"]
        _ = try await CompanionClient(rpc: rpc).update("b", patch)
        let sent = try XCTUnwrap(rpc.calls.first?.params)
        XCTAssertEqual(Set(sent.keys), ["id", "name", "scope", "scope_workspace_ids"])
        XCTAssertEqual(sent["scope_workspace_ids"] as? [String], ["ws-2"])
    }

    func testAppearancePatchKeepsShapeOnlyForCubby() {
        var cubby = CompanionPatch()
        cubby.setAppearance(CompanionAppearance(look: .cubby, shape: .heart, color: .hex("#0a84ff")))
        XCTAssertEqual(cubby.shape, .heart)
        XCTAssertEqual(cubby.color, .hex("#0a84ff"))
        var leo = CompanionPatch()
        leo.setAppearance(CompanionAppearance(look: .leo, shape: .heart))
        XCTAssertNil(leo.shape)
        XCTAssertTrue(CompanionPatch().isEmpty)
    }

    func testErrorsMapToPlainText() {
        XCTAssertEqual(CompanionRPCError.conflict.code, "stale_revision")
        XCTAssertEqual(companionErrorText("duplicate_name"), "Another companion already has that name.")
        XCTAssertTrue(companionErrorText("too_many_companions").contains("8"))
        XCTAssertEqual(companionErrorText("companion_busy"), "Your companion is working right now. Try again when its current turn finishes.")
        XCTAssertNotEqual(companionErrorText("invalid_params"), companionErrorText(nil), "invalid_params has its own text")
    }

    func testNewConversationAnswersWithTheFreshThread() async throws {
        let rpc = FakeCompanionRPC()
        rpc.replies[.newConversation] = [.ok(#"{"revision":10,"companion":{"id":"b","name":"Juniper","thread_id":"chat-2","workspace_id":"verde-companions"}}"#)]
        let reply = try await CompanionClient(rpc: rpc).newConversation("b")
        XCTAssertEqual(reply.revision, 10)
        XCTAssertEqual(reply.companion?.thread_id, "chat-2")
        XCTAssertEqual(rpc.calls.first?.params["id"] as? String, "b")
        XCTAssertEqual(CompanionIntent.tag(.newConversation), "companion_new_conversation")
        XCTAssertTrue(newConversationMessage(name: "Juniper").hasPrefix("Juniper starts fresh"))
    }

    func testVoiceCompanionCarriesItsThreadWorkspace() throws {
        let json = #"{"id":"b","name":"Juniper","workspace_id":"verde-companions","thread_id":"chat-1"}"#
        let companion = try JSONDecoder().decode(LiveVoiceCompanion.self, from: Data(json.utf8))
        XCTAssertEqual(companion.workspace_id, "verde-companions")
        XCTAssertEqual(companion.thread_id, "chat-1")
    }
}

/// The core adapter: intents out, the `companion` view back.
final class CompanionCoreReplyTests: XCTestCase {
    private func view(_ json: String) throws -> CompanionViewState { try JSONDecoder().decode(CompanionViewState.self, from: Data(json.utf8)) }
    private func op(_ state: String, code: String? = nil, rpc: String? = nil) -> CoreOperation {
        CoreOperation(intent_id: "i", state: state, error: code.map { LocalError(domain: "companion", code: $0, message: "m", rpc_code: rpc) })
    }
    private let loaded = """
    {"loaded":true,"loading":false,"saving":false,"supported":true,"can_edit":true,"revision":7,"active_id":"b",
     "companions":[{"id":"b","name":"Juniper","look":"moss","shape":"cube","color":"auto","scope":"all","scope_workspace_ids":[],
       "autonomy":"steady","provider":"","model":"","thread_id":"chat-1","workspace_id":"companions","orders":"","sort_index":0,
       "created_at_ms":1,"updated_at_ms":1}],
     "busy_ids":[],"last_created":{"intent_id":"i","companion_id":"b"},
     "crew":{"workspace_id":"companions","thread_id":"chat-1","links":[{"link_id":"1","workspace_id":"ws-x","local_thread_id":"t1","status":"running"}],"loaded":true,"loading":false}}
    """

    func testListAnswersFromTheView() throws {
        let reply = try companionReply(.list, operation: op("succeeded"), view: view(loaded))
        let list = try JSONDecoder().decode(CompanionList.self, from: reply)
        XCTAssertEqual(list.revision, 7)
        XCTAssertEqual(list.active?.workspace_id, "companions")
    }

    func testCreateFindsTheRowByItsIntent() throws {
        let reply = try companionReply(.create, operation: op("succeeded"), view: view(loaded), context: CompanionCallContext(intent: "i", name: "nobody"))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: reply) as? [String: Any])
        XCTAssertEqual((object["companion"] as? [String: Any])?["id"] as? String, "b")
    }

    func testFailuresMapStaleRevisionAndUnsupported() throws {
        XCTAssertThrowsError(try companionReply(.update, operation: op("failed", code: "stale_revision", rpc: "stale_revision"), view: view(loaded))) {
            XCTAssertEqual($0 as? CompanionRPCError, .conflict)
        }
        XCTAssertThrowsError(try companionReply(.update, operation: op("failed", code: "duplicate_name"), view: view(loaded))) {
            XCTAssertEqual($0 as? CompanionRPCError, .remote(code: "duplicate_name"))
        }
        XCTAssertThrowsError(try companionReply(.list, operation: op("failed", code: "method_not_found"), view: view(loaded))) {
            XCTAssertEqual($0 as? CompanionRPCError, .unsupported)
        }
    }

    func testIntentsForwardTheDaemonParams() throws {
        let params = CompanionPatch(sort_index: 3).params(id: "b", revision: 7)
        let event = try CompanionIntent.make(.update, intentID: "i", params: JSONEncoder().encode(JSONValue.object(params)))
        XCTAssertEqual(event.0, "companion_update")
        guard case .integer(7)? = event.1["revision"], case .integer(3)? = event.1["sort_index"], case .string("b")? = event.1["id"],
              case .string("i")? = event.1["intent_id"] else { return XCTFail("fields: \(event.1.keys.sorted())") }
        XCTAssertEqual(CompanionIntent.tag(.setActive), "companion_set_active")
        XCTAssertEqual(CompanionIntent.tag(.list), "companion_refresh")
    }
}

/// Colors, shapes and motion of the v2 looks.
final class CompanionLookTests: XCTestCase {
    private let theme = CompanionPalette(dark: ArtColor(hex: 0x1a1b26), light: ArtColor(hex: 0xc0caf5), muted: ArtColor(hex: 0x343a55),
                                         border: ArtColor(hex: 0x3d59a1), accent: ArtColor(hex: 0x7aa2f7), warning: ArtColor(hex: 0xe0af68),
                                         danger: ArtColor(hex: 0xf7768e))

    func testColorChoiceParsing() {
        XCTAssertEqual(CompanionColorChoice(wire: "auto"), .auto)
        XCTAssertEqual(CompanionColorChoice(wire: "ORIGINAL"), .original)
        XCTAssertEqual(CompanionColorChoice(wire: "#00C46A"), .hex("#00c46a"))
        XCTAssertEqual(CompanionColorChoice(wire: "#abc"), .auto)
        XCTAssertEqual(CompanionColorChoice(wire: "#zzzzzz"), .auto)
        XCTAssertEqual(CompanionColorChoice(wire: ""), .auto)
        XCTAssertEqual(companionColorSwatches.count, 12)
    }

    func testAutoFollowsThemeUnlessMatchingIsOff() {
        XCTAssertEqual(companionPalette(theme: theme, look: .moss, color: .auto, matchTheme: true), theme)
        XCTAssertEqual(companionPalette(theme: theme, look: .moss, color: .auto, matchTheme: false), .original)
        XCTAssertEqual(companionPalette(theme: theme, look: .moss, color: .original, matchTheme: true), .original)
    }

    func testHexPinsTheLooksKeyColorOnly() {
        let red = ArtColor(hex: 0xff3b3b)
        let cubby = companionPalette(theme: theme, look: .cubby, color: .hex("#ff3b3b"), matchTheme: false)
        XCTAssertEqual(cubby.accent, red)
        XCTAssertEqual(cubby.warning, theme.warning, "a pinned color keeps the rest of the theme, even with matching off")
        XCTAssertEqual(companionPalette(theme: theme, look: .cap, color: .hex("#ff3b3b"), matchTheme: true).danger, red)
        for look in [CompanionLook.bloom, .bolt, .leo, .pup] {
            XCTAssertEqual(companionPalette(theme: theme, look: look, color: .hex("#ff3b3b"), matchTheme: true).warning, red)
        }
    }

    func testPolesFlipOnLightThemes() {
        let bg = ArtColor(hex: 0xedf1ef), text = ArtColor(hex: 0x0f1715), accent = ArtColor(hex: 0x15803d)
        let light = CompanionPalette.poles(background: bg, text: text, panelMuted: ArtColor(hex: 0xdce2df), border: ArtColor(hex: 0xa6d4b8),
                                           accent: accent, warning: ArtColor(hex: 0xb45309), danger: ArtColor(hex: 0xc4302b))
        XCTAssertEqual(light.light, .white)
        XCTAssertEqual(light.dark, text.mix(.black, 0.25))
        XCTAssertEqual(light.muted, text.mix(bg, 0.55))
        XCTAssertEqual(light.border, accent.mix(text, 0.5))
        let dark = CompanionPalette.poles(background: theme.dark, text: theme.light, panelMuted: theme.muted, border: theme.border,
                                          accent: theme.accent, warning: theme.warning, danger: theme.danger)
        XCTAssertEqual(dark, theme)
    }

    func testColorMixMatchesCSS() {
        let mixed = ArtColor.white.mix(.black, 0.25)
        XCTAssertEqual(mixed.r, 0.75, accuracy: 1e-9)
        let faded = ArtColor(hex: 0xff0000).alpha(40)
        XCTAssertEqual(faded.a, 0.4, accuracy: 1e-9)
        // Mixing with a transparent color keeps the hue (premultiplied, like color-mix).
        XCTAssertEqual(ArtColor(hex: 0xff0000).mix(ArtColor(r: 0, g: 0, b: 1, a: 0), 0.5).r, 1, accuracy: 1e-9)
    }

    func testShapeFallback() {
        XCTAssertEqual(CubbyShape(wire: "star"), .cube)
        XCTAssertEqual(CubbyShape(wire: "hexagon"), .hexagon)
        XCTAssertEqual(CubbyShape.house.label, "Pentagon")
        XCTAssertEqual(CubbyShape.allCases.count, 14)
        XCTAssertEqual(CompanionAppearance(look: .leo, shape: .heart).drawnShape, .cube, "shape only matters for Cubby")
        XCTAssertEqual(CompanionAppearance(look: .cubby, shape: .heart).drawnShape, .heart)
        XCTAssertEqual(companionAppearanceTabs(.cubby), [.look, .shape, .color])
        XCTAssertEqual(companionAppearanceTabs(.pup), [.look, .color])
    }

    func testEveryLookShapeAndPoseDraws() {
        for look in CompanionLook.allCases {
            for pose in [CompanionPose.idle, .approval, .paused] {
                XCTAssertFalse(companionArt(CompanionAppearance(look: look), pose: pose, palette: theme).isEmpty, "\(look) \(pose)")
            }
        }
        for shape in CubbyShape.allCases {
            XCTAssertFalse(companionArt(CompanionAppearance(look: .cubby, shape: shape), pose: .idle, palette: theme).isEmpty, "\(shape)")
        }
    }

    func testPathParser() {
        let box = svgPath("M0 0 L 10 0 L 10 5 Z").boundingRect
        XCTAssertEqual(box, CGRect(x: 0, y: 0, width: 10, height: 5))
        let compact = svgPath("M1,1 l2-1e0 .5.5z").boundingRect
        XCTAssertEqual(compact.maxX, 3.5, accuracy: 1e-9)
    }

    func testMotionAndStates() {
        XCTAssertTrue(companionMotionStill(state: .blocked, reduceMotion: false), "blocked is always still")
        XCTAssertTrue(companionMotionStill(state: .working, reduceMotion: true))
        XCTAssertFalse(companionMotionStill(state: .working, reduceMotion: false))
        XCTAssertNil(companionFigureMotion(.moss, .waiting))
        XCTAssertNil(companionFigureMotion(.cubby, .idle), "Cubby hovers on its own part instead")
        XCTAssertNotNil(companionFigureMotion(.pup, .done))
        XCTAssertNil(companionPartMotion(.wag, .blocked))
        XCTAssertEqual(companionPartMotion(.wag, .working)?.duration, 0.45)
        XCTAssertNil(companionPartMotion(.cubbyWave, .idle))
        XCTAssertEqual(CompanionAvatarState.waiting.pose, .approval)
        XCTAssertEqual(CompanionAvatarState.blocked.pose, .paused)
        XCTAssertEqual(CompanionAvatarState.thinking.pose, .idle)
        let swing = ArtAnimation(keys: [(0, ArtPose2D(rot: -10)), (0.5, ArtPose2D(rot: 10)), (1, ArtPose2D(rot: -10))], duration: 2)
        XCTAssertEqual(swing.value(at: 1).rot, 10, accuracy: 1e-4)
        XCTAssertEqual(swing.value(at: 0.5).rot, 0, accuracy: 1e-4, "ease-in-out is symmetric at the midpoint")
    }

    func testPresenceStates() {
        XCTAssertEqual(companionPresence(needsYou: 0, crewRunning: 0, working: false, failed: false, connected: false).state, .blocked)
        XCTAssertFalse(companionPresence(needsYou: 0, crewRunning: 0, working: false, failed: false, connected: false).badges)
        XCTAssertEqual(companionPresence(needsYou: 2, crewRunning: 1, working: true, failed: false, connected: true).state, .waiting)
        XCTAssertEqual(companionPresence(needsYou: 0, crewRunning: 1, working: false, failed: false, connected: true).state, .working)
        XCTAssertEqual(companionPresence(needsYou: 0, crewRunning: 0, working: true, failed: false, connected: true).state, .thinking)
        XCTAssertEqual(companionPresence(needsYou: 0, crewRunning: 0, working: false, failed: false, connected: true).state, .idle)
    }

    func testNameSuggestionsAvoidTakenNames() {
        let list = CompanionList(companions: [CompanionRow(id: "x", name: "Juniper")])
        XCTAssertEqual(suggestCompanionName(taken: list, pick: { $0.first }), "Otto")
    }

    func testCreatePreviewCaptionReflectsChosenWorkspaceScope() {
        let appearance = CompanionAppearance(look: .cubby, shape: .hexagon, color: .auto)
        let prefix = companionAppearanceCaption(appearance, matchTheme: true)
        XCTAssertEqual(
            companionCreatePreviewCaption(appearance, matchTheme: true, scope: .all, selectedWorkspaces: 0),
            "\(prefix) · works across all your workspaces"
        )
        XCTAssertEqual(
            companionCreatePreviewCaption(appearance, matchTheme: true, scope: .selected, selectedWorkspaces: 0),
            "\(prefix) · pick at least one workspace"
        )
        XCTAssertEqual(
            companionCreatePreviewCaption(appearance, matchTheme: true, scope: .selected, selectedWorkspaces: 1),
            "\(prefix) · works in 1 selected workspace"
        )
        XCTAssertEqual(
            companionCreatePreviewCaption(appearance, matchTheme: true, scope: .selected, selectedWorkspaces: 3),
            "\(prefix) · works in 3 selected workspaces"
        )
    }
}

/// A new companion works everywhere until its chosen workspaces are saved on it.
@MainActor
final class CompanionCreateScopeTests: XCTestCase {
    private var harness: ChatHarness!

    override func tearDown() async throws {
        await harness?.close()
        harness = nil
        CompanionModel.makeRPC = CompanionModel.liveRPC
        try await super.tearDown()
    }

    private func create(update: FakeCompanionRPC.Reply) async throws -> (rpc: FakeCompanionRPC, error: String?) {
        let rpc = FakeCompanionRPC()
        rpc.replies[.create] = [.ok(#"{"revision":8,"companion":{"id":"c","name":"Pip"}}"#)]
        rpc.replies[.update] = [update]
        rpc.replies[.setActive] = [.ok(#"{"revision":9,"active_id":"c"}"#)]
        CompanionModel.makeRPC = { _, _ in rpc }
        harness = ChatHarness()
        try await harness.launch()
        var draft = CompanionDraft(name: "Pip")
        draft.provider = "claude"
        draft.model = "opus"
        let made = await CompanionModel(browse: harness.browse).create(draft, onHost: "alpha", scope: .selected, scopeWorkspaceIDs: ["ws-1"])
        return (rpc, made.error)
    }

    func testAFailedWorkspaceChoiceIsReported() async throws {
        let result = try await create(update: .fail(.remote(code: "unavailable")))
        XCTAssertEqual(result.error, companionScopeNotSet)
        XCTAssertEqual(result.rpc.count(.setActive), 0)
    }

    func testASavedWorkspaceChoiceSucceeds() async throws {
        let result = try await create(update: .ok(#"{"revision":9,"companion":{"id":"c","name":"Pip"}}"#))
        XCTAssertNil(result.error)
        XCTAssertEqual(result.rpc.calls.first { $0.method == .update }?.params["scope_workspace_ids"] as? [String], ["ws-1"])
        XCTAssertEqual(result.rpc.count(.setActive), 1)
    }
}
