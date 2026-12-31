import XCTest
@testable import VerdeApp

/// The Decisions tab: remembered "let this companion decide" preferences and the log. Pure rules.
final class CompanionDelegationTests: XCTestCase {
    private func item(label: String = "Map size", type: String = "map-size", workspace: String = "shovel", workspaceLabel: String = "",
                      runtime: String = "", enabled: Bool = true) -> CompanionDelegation {
        CompanionDelegation(id: "p", companion_id: "moss", runtime_id: runtime, workspace_id: workspace, workspace_label: workspaceLabel,
                            decision_type: type, label: label, enabled: enabled, revision: 7)
    }

    /// `JSONValue` isn't `Equatable`; sorted JSON is.
    private func json(_ params: [String: JSONValue]) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return String(decoding: try encoder.encode(params), as: UTF8.self)
    }

    func testNamesAndPlaces() {
        XCTAssertEqual(delegationName(item()), "Map size")
        XCTAssertEqual(delegationName(item(label: "")), "map size")
        XCTAssertEqual(delegationName(item(label: "", type: "")), "Decision")
        let labels = ["shovel": "Shovel Builder"]
        XCTAssertEqual(delegationPlace(item(), labels: labels), "Shovel Builder")
        XCTAssertEqual(delegationPlace(item(workspaceLabel: "Host's name"), labels: labels), "Host's name")
        XCTAssertEqual(delegationPlace(item(runtime: "rt-far"), labels: labels), "A workspace", "The same ID elsewhere is another workspace")
        XCTAssertNil(delegationPlace(workspaceID: companionsWorkspaceID, label: "Verde", runtimeID: "", labels: labels))
    }

    func testKindsAreSpecificSlugs() {
        for good in ["map-size", "abc", "ui2", String(repeating: "a", count: 48)] { XCTAssertTrue(validDecisionType(good), good) }
        for bad in ["", "ab", "Map-size", "map size", "-map", "map-", "map--size", "größe", "*", String(repeating: "a", count: 49)] {
            XCTAssertFalse(validDecisionType(bad), bad)
        }
    }

    func testAnEditSendsTheWholeRowAtTheRevisionItWasRead() throws {
        var draft = CompanionDelegationDraft(item(runtime: "rt-far"))
        XCTAssertNil(draft.problem)
        draft.label = "  Level\nsize "
        func row(enabled: Bool) -> String {
            #"{"companion_id":"moss","decision_type":"map-size","enabled":\#(enabled),"id":"p","label":"Level size","revision":7,"runtime_id":"rt-far","workspace_id":"shovel"}"#
        }
        XCTAssertEqual(try json(draft.params()), row(enabled: true))
        XCTAssertEqual(try json(draft.params(enabled: false)), row(enabled: false), "Pause")
        guard case .bool(false)? = CompanionDelegationDraft(item(enabled: false)).params()["enabled"] else { return XCTFail("Editing doesn't resume it") }
        draft.label = " \n "
        XCTAssertEqual(draft.problem, "Give it a name.")
        draft.label = String(repeating: "é", count: 41)
        XCTAssertEqual(draft.problem, "Use a shorter name.")
        draft.label = "x"
        draft.decisionType = "everything!"
        XCTAssertNotNil(draft.problem)
        draft.decisionType = "map-size"
        draft.workspaceID = ""
        XCTAssertEqual(draft.problem, "Choose a workspace.")
    }

    func testTheLogPagesFromTheLastEntryShown() throws {
        XCTAssertEqual(try json(decisionAuditParams(companionID: "moss")), #"{"companion_id":"moss","limit":30}"#)
        let last = CompanionDecisionAuditItem(id: "a9", created_at_ms: 500)
        XCTAssertEqual(try json(decisionAuditParams(companionID: "moss", after: last)),
                       #"{"before_id":"a9","before_ms":500,"companion_id":"moss","limit":30}"#)
    }

    func testTheLogsWords() {
        XCTAssertEqual(decisionAuditLabel("delegated_once", name: "Moss"), "You let Moss decide")
        XCTAssertEqual(decisionAuditLabel("decided_by_preference", name: "Moss"), "Moss decided, as remembered")
        XCTAssertEqual(decisionAuditLabel("preference_revoked", name: "Moss"), "Remembered decision removed")
        XCTAssertEqual(decisionAuditLabel("some_new_event", name: "Moss"), "Some new event")
        XCTAssertEqual(decisionAuditLabel("", name: "Moss"), "Decision")
        XCTAssertNil(decisionReasonLabel(""))
        XCTAssertEqual(decisionReasonLabel("material_tradeoff"), "A real trade-off")
        XCTAssertEqual(decisionReasonLabel("new_reason"), "new reason")
    }

    func testOnlyAChatOnThisHostOpensFromTheLog() {
        func entry(runtime: String = "", workspace: String = "w", thread: String = "t") -> CompanionDecisionAuditItem {
            CompanionDecisionAuditItem(id: "a", runtime_id: runtime, workspace_id: workspace, source_thread_id: thread)
        }
        XCTAssertEqual(decisionAuditChat(entry()), .thread(workspace: "w", thread: "t"))
        XCTAssertNil(decisionAuditChat(entry(runtime: "rt-far")))
        XCTAssertNil(decisionAuditChat(entry(thread: "")))
        XCTAssertNil(decisionAuditChat(entry(workspace: companionsWorkspaceID)))
    }

    func testRefusalsAreExplained() {
        XCTAssertTrue(delegationErrorText("unsupported").contains("Update Verde"))
        XCTAssertTrue(delegationErrorText("insufficient_scope").contains("limited access"))
        XCTAssertEqual(delegationErrorText("stale_revision"), delegationErrorText("conflict"))
        XCTAssertEqual(delegationErrorText("not_found"), "That was removed on another device.")
        XCTAssertEqual(delegationErrorText(nil), "Couldn't save that. Try again.")
        XCTAssertFalse(delegationErrorText("weird_code").contains("weird_code"))
    }

    /// Every method reaches the core as an event it knows, with the fields it was given.
    func testTheCoreKnowsEveryRequest() throws {
        let row = CompanionDelegationDraft(item()).params()
        let requests: [(CompanionMethod, [String: JSONValue])] = [
            (.delegationList, ["companion_id": .string("moss")]),
            (.delegationUpsert, row),
            (.delegationDelete, ["companion_id": .string("moss"), "id": .string("p")]),
            (.decisionAudit, decisionAuditParams(companionID: "moss", after: CompanionDecisionAuditItem(id: "a", created_at_ms: 5))),
        ]
        for (method, params) in requests {
            let (kind, fields) = try CompanionIntent.make(method, intentID: "i", params: try encoded(JSONValue.object(params)))
            var event = fields
            event["type"] = .string(kind)
            event["now_ms"] = .integer(0)
            event["wall_time_ms"] = .integer(0)
            let sent = try JSONDecoder().decode(Event.self, from: encoded(JSONValue.object(event)))
            switch (method, sent) {
            case (.delegationList, .companion_delegations(let e)): XCTAssertEqual(e.companion_id, "moss")
            case (.delegationUpsert, .companion_delegation_upsert(let e)):
                XCTAssertEqual(e.revision, 7)
                XCTAssertEqual(e.decision_type, "map-size")
            case (.delegationDelete, .companion_delegation_delete(let e)): XCTAssertEqual(e.id, "p")
            case (.decisionAudit, .companion_decision_audit(let e)):
                XCTAssertEqual(e.before_id, "a")
                XCTAssertEqual(e.before_ms, 5)
            default: XCTFail("\(method) became another event: \(kind)")
            }
        }
    }
}
