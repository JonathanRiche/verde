import XCTest
@testable import VerdeApp

/// Multi-daemon unified companion roster, sidebar 0/1/2+ action rules, deduplication,
/// identical names, offline/revocation isolation, deep link parsing, and draft isolation tests.
@MainActor
final class UnifiedCompanionRosterTests: XCTestCase {
    private func makeHostView(
        id: String,
        label: String,
        runtimeID: String = "",
        phase: String = "ready",
        authState: String = "paired",
        scopes: [String] = ["chat:read", "chat:write"],
        connectionNotice: Bool = false,
        connection: String = "ready",
        trustProposal: TrustProposal? = nil,
        error: LocalError? = nil
    ) -> HostView {
        var view = hostView(id, label, phase: phase, lifecycle: .foreground, auth: authState, sync: phase == "ready" ? "ready" : "loading")
        view.runtime_id = runtimeID.isEmpty ? "rt-\(id)" : runtimeID
        view.instance_id = "inst-\(id)"
        view.scopes = scopes
        view.connection = connection
        view.connection_notice = connectionNotice
        view.trust_proposal = trustProposal
        view.error = error
        return view
    }

    private func companionRow(
        id: String,
        name: String,
        threadID: String = "",
        needsYou: Int = 0,
        lead: Bool = false
    ) -> CompanionRow {
        var row = CompanionRow(id: id, name: name, thread_id: threadID.isEmpty ? "th-\(id)" : threadID)
        row.workspace_id = "verde-companions"
        row.lead = lead
        row.needs_you = needsYou
        return row
    }

    private func hostInput(
        id: String,
        label: String,
        companions: [CompanionRow]? = [],
        loaded: Bool = true,
        supported: Bool = true,
        runtimeID: String = "",
        phase: String = "ready",
        authState: String = "paired",
        scopes: [String] = ["chat:read", "chat:write"],
        connectionNotice: Bool = false,
        connection: String = "ready",
        status: DeviceStatus = .online
    ) -> UnifiedCompanionHostInput {
        let host = makeHostView(
            id: id,
            label: label,
            runtimeID: runtimeID,
            phase: phase,
            authState: authState,
            scopes: scopes,
            connectionNotice: connectionNotice,
            connection: connection
        )
        let view: CompanionViewState? = companions.map { rows in
            CompanionViewState(
                loaded: loaded,
                loading: !loaded,
                saving: false,
                supported: supported,
                list: CompanionList(revision: 1, active_id: rows.first?.id ?? "", companions: rows)
            )
        }
        return UnifiedCompanionHostInput(
            hostID: id,
            label: label,
            host: host,
            fatal: false,
            networkAvailable: true,
            view: view,
            workspaces: [],
            status: status
        )
    }

    func testZeroCompanionsAcrossConnectedHostsUsesEmptyCreateFlow() {
        let roster = buildUnifiedCompanionRoster(hosts: [
            hostInput(id: "h1", label: "Lightning", companions: []),
            hostInput(id: "h2", label: "SLS", companions: []),
        ], activeHostID: "h1")
        XCTAssertEqual(roster.accessibleCount, 0)
        XCTAssertEqual(roster.totalCount, 0)
        XCTAssertFalse(roster.anyLoading)
        XCTAssertTrue(roster.anySupported)
        XCTAssertEqual(roster.action, .openEmptyOrCreate)
    }

    func testZeroCompanionsWhileOneHostIsStillLoadingWaitsBeforeCreateFlow() {
        let roster = buildUnifiedCompanionRoster(hosts: [
            hostInput(id: "h1", label: "Lightning", companions: [], loaded: true),
            hostInput(id: "h2", label: "SLS", companions: nil, loaded: false),
        ], activeHostID: "h1")
        XCTAssertEqual(roster.totalCount, 0)
        XCTAssertTrue(roster.anyLoading)
        XCTAssertEqual(roster.action, .openLoading)
    }

    func testSingleAccessibleCompanionAcrossTwoHostsOpensDirectlyEvenWhenNonActive() {
        let roster = buildUnifiedCompanionRoster(hosts: [
            hostInput(id: "sls", label: "SLS", companions: []),
            hostInput(id: "lightning", label: "Lightning", companions: [companionRow(id: "cmp_j", name: "Juniper", lead: true)]),
        ], activeHostID: "sls")
        XCTAssertEqual(roster.accessibleCount, 1)
        XCTAssertEqual(roster.totalCount, 1)
        XCTAssertEqual(roster.action, .directOpen(hostID: "lightning", companionID: "cmp_j"))
    }

    func testTwoCompanionsOnSameHostOpensUnifiedSelectableList() {
        let roster = buildUnifiedCompanionRoster(hosts: [
            hostInput(id: "lightning", label: "Lightning", companions: [
                companionRow(id: "cmp_1", name: "Juniper", lead: true),
                companionRow(id: "cmp_2", name: "Sage"),
            ]),
        ], activeHostID: "lightning")
        XCTAssertEqual(roster.accessibleCount, 2)
        XCTAssertEqual(roster.action, .openList)
        XCTAssertEqual(roster.entries.map(\.hostLabel), ["Lightning", "Lightning"])
    }

    func testIdenticalNamesAcrossHostsAndSameHostPreserveStableHostAndCompanionIdentity() {
        let roster = buildUnifiedCompanionRoster(hosts: [
            hostInput(id: "lightning", label: "Lightning", companions: [
                companionRow(id: "cmp_a", name: "Juniper", threadID: "th-a"),
                companionRow(id: "cmp_b", name: "Juniper", threadID: "th-b"),
            ]),
            hostInput(id: "sls", label: "SLS", companions: [
                companionRow(id: "cmp_a", name: "Juniper", threadID: "th-a"),
            ]),
        ], activeHostID: "lightning")
        XCTAssertEqual(roster.totalCount, 3)
        XCTAssertEqual(roster.action, .openList)
        XCTAssertEqual(roster.entries.map(\.identity), [
            CompanionIdentity(hostID: "lightning", companionID: "cmp_a"),
            CompanionIdentity(hostID: "lightning", companionID: "cmp_b"),
            CompanionIdentity(hostID: "sls", companionID: "cmp_a"),
        ])
        XCTAssertEqual(roster.entries.map(\.hostLabel), ["Lightning", "Lightning", "SLS"])
        XCTAssertEqual(roster.find(hostID: "sls", companionID: "cmp_a")?.hostLabel, "SLS")
        XCTAssertEqual(roster.find(hostID: "lightning", companionID: "cmp_a")?.hostLabel, "Lightning")
    }

    func testRepeatedRoutesToSameCanonicalRuntimeIDAreDeduplicatedPreferringOnlineRoute() {
        let roster = buildUnifiedCompanionRoster(hosts: [
            hostInput(id: "route-old", label: "Lightning (LAN)", companions: [companionRow(id: "cmp_1", name: "Juniper")],
                      runtimeID: "rt-shared", phase: "reconnecting", connectionNotice: true, connection: "offline", status: .offline),
            hostInput(id: "route-ts", label: "Lightning (Tailscale)", companions: [companionRow(id: "cmp_1", name: "Juniper")],
                      runtimeID: "rt-shared", phase: "ready", status: .online),
        ], activeHostID: "route-old")
        XCTAssertEqual(roster.totalCount, 1)
        XCTAssertEqual(roster.accessibleCount, 1)
        XCTAssertEqual(roster.entries.first?.hostID, "route-ts")
        XCTAssertEqual(roster.entries.first?.hostLabel, "Lightning (Tailscale)")
        XCTAssertEqual(roster.action, .directOpen(hostID: "route-ts", companionID: "cmp_1"))
    }

    func testRevocationImmediatelyDropsCompanionsWithoutStaleAccess() {
        let roster = buildUnifiedCompanionRoster(hosts: [
            hostInput(id: "lightning", label: "Lightning", companions: [companionRow(id: "cmp_1", name: "Juniper")]),
            hostInput(id: "sls", label: "SLS", companions: [companionRow(id: "cmp_2", name: "Moss")], authState: "repair_required"),
            hostInput(id: "old", label: "Old Mac", companions: [companionRow(id: "cmp_3", name: "Fern")], authState: "unpaired"),
            hostInput(id: "noscope", label: "Restricted", companions: [companionRow(id: "cmp_4", name: "Oak")], scopes: ["device:read"]),
        ], activeHostID: "sls")
        XCTAssertEqual(roster.revokedHosts, ["sls", "old", "noscope"])
        XCTAssertEqual(roster.totalCount, 1)
        XCTAssertNil(roster.find(hostID: "sls", companionID: "cmp_2"))
        XCTAssertEqual(roster.action, .directOpen(hostID: "lightning", companionID: "cmp_1"))
    }

    func testOfflineLoadedCompanionStaysVisibleAsOfflineWithoutWrongEmptyFlow() {
        let roster = buildUnifiedCompanionRoster(hosts: [
            hostInput(id: "sls", label: "SLS", companions: [companionRow(id: "cmp_2", name: "Moss")],
                      phase: "reconnecting", connectionNotice: true, connection: "offline", status: .offline),
        ], activeHostID: "sls")
        XCTAssertEqual(roster.totalCount, 1)
        XCTAssertEqual(roster.accessibleCount, 0)
        XCTAssertEqual(roster.entries.first?.available, false)
        XCTAssertEqual(roster.action, .openList)
    }

    func testDeepLinkParsingTargetsKnownCompanionDirectly() {
        let url = URL(string: "verde://open?host_id=sls&companion_id=cmp_2&workspace_id=verde-companions&thread_id=th-2")!
        let parsed = parseVerdeOpenURL(url)
        XCTAssertEqual(parsed, VerdeDeepLink(hostID: "sls", companionID: "cmp_2", workspaceID: "verde-companions", threadID: "th-2"))
        XCTAssertNil(parseVerdeOpenURL(URL(string: "verde://pair?code=123456")!))
    }

    func testSurfaceStateIsolatesConversationsAndDraftsAcrossHostsWithIdenticalThreadIDs() async throws {
        let harness = ChatHarness()
        try await harness.launch()
        let browseA = harness.browse.pinned("lightning")
        let browseB = harness.browse.pinned("sls")
        let surface = CompanionSurfaceState()
        let convA = surface.conversation(browse: browseA, workspace: "verde-companions", thread: "th-same")
        let convB = surface.conversation(browse: browseB, workspace: "verde-companions", thread: "th-same")
        XCTAssertFalse(convA === convB, "identical workspace+thread IDs on different hosts must keep separate TranscriptModels")
        convA.input.edit("Draft on Lightning", selection: NSRange(location: 18, length: 0))
        convB.input.edit("Draft on SLS", selection: NSRange(location: 12, length: 0))
        let reopenedA = surface.conversation(browse: browseA, workspace: "verde-companions", thread: "th-same")
        let reopenedB = surface.conversation(browse: browseB, workspace: "verde-companions", thread: "th-same")
        XCTAssertTrue(reopenedA === convA)
        XCTAssertTrue(reopenedB === convB)
        XCTAssertEqual(reopenedA.input.text, "Draft on Lightning")
        XCTAssertEqual(reopenedB.input.text, "Draft on SLS")
        await harness.close()
    }
}
