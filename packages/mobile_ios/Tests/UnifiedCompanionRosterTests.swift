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

    func testOfflineFavoritesSurviveButConfirmedDeletionDoesNotPromoteAnotherPin() {
        let first = CompanionIdentity(hostID: "a", companionID: "juniper")
        let second = CompanionIdentity(hostID: "b", companionID: "juniper")
        var shortcuts = CompanionShortcuts()
        shortcuts.toggleFavorite(first)
        shortcuts.togglePin(second)
        let other = hostInput(id: "b", label: "Studio", companions: [companionRow(id: "juniper", name: "Juniper")])
        let offline = hostInput(id: "a", label: "Laptop", status: .offline)
        XCTAssertEqual(shortcuts.reconciled(with: [offline, other]), shortcuts)
        let removed = shortcuts.reconciled(with: [hostInput(id: "a", label: "Laptop"), other])
        XCTAssertNil(removed.favorite)
        XCTAssertEqual(removed.pins, [second])
    }

    // MARK: Chats on another machine

    private let studio = CompanionLinkHost(runtime_id: "rt-studio", label: "Studio Mac")

    private func resolve(_ host: CompanionLinkHost?, _ others: UnifiedCompanionHostInput...) -> LinkedChatTarget {
        resolveLinkedChat(host: host, currentHostID: "home", hosts: [hostInput(id: "home", label: "Home")] + others)
    }

    func testLinkedChatOpensOnThePairedHostWithItsRuntimeID() {
        XCTAssertEqual(resolve(nil, hostInput(id: "studio", label: "Studio")), .open("home"), "a local link is unchanged")
        XCTAssertEqual(resolve(studio, hostInput(id: "studio", label: "Studio")), .open("studio"))
        XCTAssertEqual(resolve(studio, hostInput(id: "saved-7", label: "Studio", runtimeID: "rt-studio")), .open("saved-7"),
                       "the saved id can differ from the runtime id")
        XCTAssertEqual(resolve(CompanionLinkHost(runtime_id: "rt-home", label: "Home")), .open("home"))
        let down = hostInput(id: "old", label: "Studio", runtimeID: "rt-studio", phase: "failed", status: .offline)
        let connecting = hostInput(id: "slow", label: "Studio", runtimeID: "rt-studio", phase: "connecting", status: .loading)
        let online = hostInput(id: "new", label: "Studio", runtimeID: "rt-studio")
        XCTAssertEqual(resolve(studio, down, connecting, online), .open("new"), "an online route wins")
        XCTAssertEqual(resolve(studio, down, connecting), .open("slow"), "a connecting host opens normally")
    }

    func testLinkedChatThatCannotOpenSaysWhy() {
        XCTAssertEqual(resolve(studio), .unavailable("It runs on Studio Mac, which isn't paired with this phone."))
        XCTAssertEqual(resolve(CompanionLinkHost(runtime_id: "rt-x", label: "")),
                       .unavailable("It runs on another machine, which isn't paired with this phone."))
        XCTAssertEqual(resolve(studio, hostInput(id: "studio", label: "Studio", authState: "repair_required")),
                       .unavailable("It runs on Studio Mac, which this phone no longer has access to."))
        XCTAssertEqual(resolve(CompanionLinkHost(runtime_id: "rt-studio", label: ""),
                               hostInput(id: "studio", label: "Studio", phase: "failed", status: .offline)),
                       .unavailable("It runs on Studio, which is offline right now."), "the saved label stands in")
    }

    func testLinkedChatsNameTheMachineOfARemoteThread() {
        let remote = CompanionCrewEntry(companion_id: "cmp_j", workspace_id: "w", thread_id: "far", host: studio)
        let near = CompanionCrewEntry(companion_id: "cmp_j", workspace_id: "w", thread_id: "near")
        let card = CompanionNeedsYouCard(kind: "approval", workspace_id: "w", thread_id: "card", host: studio)
        let chats = LinkedChats(links: [CrewLink(entry: remote)], crew: [remote, near], cards: [card])
        XCTAssertEqual(CrewLink(entry: remote).host, studio)
        XCTAssertEqual(chats.host(workspace: "w", thread: "far"), studio)
        XCTAssertEqual(chats.host(workspace: "w", thread: "card"), studio)
        XCTAssertNil(chats.host(workspace: "w", thread: "near"))
        XCTAssertNil(chats.host(workspace: "other", thread: "far"))
        XCTAssertNil(chats.host(workspace: "w", thread: "unknown"))
    }

    func testRemoteChatLeadsBackToTheCompanionOnItsOwnHost() {
        let juniper = companionRow(id: "cmp_j", name: "Juniper")
        func source(_ host: String, crew: [CompanionCrewEntry] = [], links: [CrewLink] = []) -> CrewChatSource {
            CrewChatSource(hostID: host, view: CompanionViewState(
                loaded: true, list: CompanionList(revision: 1, active_id: "cmp_j", companions: [juniper]),
                crew: CompanionViewState.Crew(workspace_id: "verde-companions", thread_id: juniper.thread_id, links: links, loaded: true)
            ), crew: crew)
        }
        let remote = CompanionCrewEntry(companion_id: "cmp_j", workspace_id: "w", thread_id: "far", host: studio)
        let local = CompanionCrewEntry(companion_id: "cmp_j", workspace_id: "w", thread_id: "far")
        func owner(_ sources: CrewChatSource...) -> CrewChatOwner? {
            crewChatOwner(workspace: "w", thread: "far", runtimeID: "rt-studio", sources: sources)
        }
        XCTAssertEqual(owner(source("other"), source("home", crew: [remote])), CrewChatOwner(hostID: "home", row: juniper))
        XCTAssertEqual(owner(source("home", links: [CrewLink(entry: remote)]))?.hostID, "home", "the live links name it too")
        XCTAssertNil(owner(source("home", crew: [local], links: [CrewLink(entry: local)])), "a chat on the companion's own machine")
        XCTAssertNil(crewChatOwner(workspace: "w", thread: "far", runtimeID: "rt-else", sources: [source("home", crew: [remote])]))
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

    func testHumanInboxOverridesStaleAggregateOnlyForItsHost() {
        let row = companionRow(id: "juniper", name: "Juniper", needsYou: 5)
        var first = hostInput(id: "a", label: "First", companions: [row])
        let second = hostInput(id: "b", label: "Second", companions: [row])
        first.humanNeeds = ["juniper": 1]
        XCTAssertEqual(buildUnifiedCompanionRoster(hosts: [first, second], activeHostID: "a").entries.map(\.needsYou), [1, 5])
        first.humanNeeds = [:]
        XCTAssertEqual(buildUnifiedCompanionRoster(hosts: [first], activeHostID: "a").totalNeedsYou, 0)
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

    func testSidebarRetainsSelectedCompanionAcrossOtherHostThreadAndRefresh() {
        let lightning = hostInput(id: "lightning", label: "Lightning", companions: [companionRow(id: "cmp_j", name: "Juniper", lead: true)])
        let richetech = hostInput(id: "richetech", label: "Richetech", companions: [])
        let roster1 = buildUnifiedCompanionRoster(hosts: [lightning, richetech], activeHostID: "lightning")
        let disp1 = resolveSidebarCompanionSelection(
            roster: roster1,
            hosts: [lightning, richetech],
            hostsLoaded: true,
            retained: nil,
            activeHostID: "lightning"
        )
        XCTAssertEqual(disp1.selected?.hostID, "lightning")
        XCTAssertEqual(disp1.selected?.row.id, "cmp_j")
        XCTAssertFalse(disp1.showPicker)
        XCTAssertFalse(disp1.confirmedEmpty)
        XCTAssertEqual(disp1.action, .directOpen(hostID: "lightning", companionID: "cmp_j"))

        // Opening a thread on Richetech (0 companions) keeps Juniper retained without yellow placeholder.
        let roster2 = buildUnifiedCompanionRoster(hosts: [lightning, richetech], activeHostID: "richetech")
        let disp2 = resolveSidebarCompanionSelection(
            roster: roster2,
            hosts: [lightning, richetech],
            hostsLoaded: true,
            retained: disp1.retained,
            activeHostID: "richetech"
        )
        XCTAssertEqual(disp2.selected?.hostID, "lightning")
        XCTAssertEqual(disp2.selected?.row.id, "cmp_j")
        XCTAssertFalse(disp2.confirmedEmpty)
        XCTAssertFalse(disp2.showPicker)
        XCTAssertEqual(disp2.action, .directOpen(hostID: "lightning", companionID: "cmp_j"))

        // Transient refresh on Lightning while on Richetech still retains Juniper (never flashes empty).
        let refreshingLightning = hostInput(id: "lightning", label: "Lightning", companions: nil, loaded: false)
        let roster3 = buildUnifiedCompanionRoster(hosts: [refreshingLightning, richetech], activeHostID: "richetech")
        let disp3 = resolveSidebarCompanionSelection(
            roster: roster3,
            hosts: [refreshingLightning, richetech],
            hostsLoaded: true,
            retained: disp2.retained,
            activeHostID: "richetech"
        )
        XCTAssertEqual(disp3.selected?.hostID, "lightning")
        XCTAssertEqual(disp3.selected?.row.id, "cmp_j")
        XCTAssertFalse(disp3.confirmedEmpty)
        XCTAssertTrue(disp3.showAvatar)

        // Confirmed empty ONLY when Lightning also confirms 0 companions.
        let emptyLightning = hostInput(id: "lightning", label: "Lightning", companions: [])
        let roster4 = buildUnifiedCompanionRoster(hosts: [emptyLightning, richetech], activeHostID: "richetech")
        let disp4 = resolveSidebarCompanionSelection(
            roster: roster4,
            hosts: [emptyLightning, richetech],
            hostsLoaded: true,
            retained: disp3.retained,
            activeHostID: "richetech"
        )
        XCTAssertNil(disp4.selected)
        XCTAssertTrue(disp4.confirmedEmpty)
        XCTAssertFalse(disp4.showPicker)
        XCTAssertEqual(disp4.action, .openEmptyOrCreate)
    }

    func testCreateCompanionHomesFilterDeduplicateAndStayPinnedOnDisconnect() {
        let lightning = hostInput(id: "lightning", label: "Lightning", companions: [companionRow(id: "cmp_j", name: "Juniper")], runtimeID: "rt-l")
        let dupOffline = hostInput(id: "lightning-lan", label: "Lightning LAN", companions: [companionRow(id: "cmp_j", name: "Juniper")],
                                   runtimeID: "rt-l", phase: "reconnecting", connectionNotice: true, connection: "offline", status: .offline)
        let richetech = hostInput(id: "richetech", label: "Richetech", companions: [], runtimeID: "rt-r")
        let readOnly = hostInput(id: "ro", label: "ReadOnly", companions: [], runtimeID: "rt-ro", scopes: ["chat:read"])
        let homes = buildCreateCompanionHomes(hosts: [lightning, dupOffline, richetech, readOnly], activeHostID: "lightning")
        XCTAssertEqual(homes.map(\.hostID), ["lightning", "richetech"])
        XCTAssertTrue(homes.allSatisfy(\.canCreate))

        // Pin selection to Richetech; disconnecting Richetech keeps Richetech pinned & unavailable (never falls back to Lightning).
        let offlineRichetech = hostInput(id: "richetech", label: "Richetech", companions: [],
                                         runtimeID: "rt-r", phase: "failed", connectionNotice: true, connection: "offline", status: .offline)
        let homesAfter = buildCreateCompanionHomes(hosts: [lightning, offlineRichetech], activeHostID: "lightning")
        let pinned = resolveSelectedCreateHome(homes: homesAfter, selectedHostID: "richetech", selectedHostLabel: "Richetech", fallbackHostID: "lightning")
        XCTAssertEqual(pinned?.hostID, "richetech")
        XCTAssertEqual(pinned?.label, "Richetech")
        XCTAssertEqual(pinned?.canCreate, false)
        XCTAssertNotNil(pinned?.unavailableReason)
    }

    func testCompanionSwitcherItemsListAllHostsMarkExactCurrentAndHandleSingleCompanion() {
        let mossLightning = companionRow(id: "cmp_m", name: "Moss", lead: true)
        let mossSls = companionRow(id: "cmp_m2", name: "Moss")
        let juniperSls = companionRow(id: "cmp_j", name: "Juniper", needsYou: 2)
        let roster = buildUnifiedCompanionRoster(
            hosts: [
                hostInput(id: "lightning", label: "Lightning", companions: [mossLightning], runtimeID: "rt-l"),
                hostInput(id: "sls", label: "SLS", companions: [mossSls, juniperSls], runtimeID: "rt-s"),
            ],
            activeHostID: "lightning"
        )
        let items = buildCompanionSwitcherItems(
            roster: roster,
            currentHostID: "lightning",
            currentEntry: mossLightning,
            currentHostLabel: "Lightning"
        )
        XCTAssertEqual(items.count, 3)
        XCTAssertEqual(items.map(\.id), ["lightning:cmp_m", "sls:cmp_m2", "sls:cmp_j"])
        XCTAssertEqual(items.map(\.subtitle), ["Lightning", "SLS", "SLS"])
        // Marks only the exact (hostID, companionID) even when display names collide.
        XCTAssertEqual(items.map(\.isCurrent), [true, false, false])
        XCTAssertEqual(items[2].avatarState, .waiting)

        // Single companion still produces [current] so the dropdown opens with current + Add new.
        let singleRoster = buildUnifiedCompanionRoster(
            hosts: [hostInput(id: "lightning", label: "Lightning", companions: [mossLightning], runtimeID: "rt-l")],
            activeHostID: "lightning"
        )
        let singleItems = buildCompanionSwitcherItems(
            roster: singleRoster,
            currentHostID: "lightning",
            currentEntry: mossLightning,
            currentHostLabel: "Lightning"
        )
        XCTAssertEqual(singleItems.count, 1)
        XCTAssertTrue(singleItems[0].isCurrent)
        XCTAssertEqual(singleItems[0].subtitle, "Lightning")

        // Offline companion keeps host label with "· Offline" and blocked avatar state.
        let offlineRoster = buildUnifiedCompanionRoster(
            hosts: [
                hostInput(id: "lightning", label: "Lightning", companions: [mossLightning], runtimeID: "rt-l"),
                hostInput(id: "sls", label: "SLS", companions: [juniperSls], runtimeID: "rt-s", phase: "reconnecting", connectionNotice: true, connection: "offline", status: .offline),
            ],
            activeHostID: "lightning"
        )
        let offlineItems = buildCompanionSwitcherItems(
            roster: offlineRoster,
            currentHostID: "lightning",
            currentEntry: mossLightning,
            currentHostLabel: "Lightning"
        )
        XCTAssertEqual(offlineItems[1].subtitle, "SLS · Offline")
        XCTAssertEqual(offlineItems[1].avatarState, .blocked)

        // Nil roster still falls back to the current companion.
        let fallbackItems = buildCompanionSwitcherItems(
            roster: nil,
            currentHostID: "lightning",
            currentEntry: mossLightning,
            currentHostLabel: "Lightning"
        )
        XCTAssertEqual(fallbackItems.count, 1)
        XCTAssertTrue(fallbackItems[0].isCurrent)
        XCTAssertEqual(fallbackItems[0].row.name, "Moss")
    }

    func testSwitchCompanionPathReplacesTopCompanionRouteInPlace() {
        let base: [HostRoute] = [
            HostRoute(host: "h1", route: .thread(workspace: "ws1", thread: "th1")),
            HostRoute(host: "h1", route: .companionTarget("cmp_m")),
        ]
        let switched = switchCompanionPath(base, host: "h2", companionID: "cmp_j")
        XCTAssertEqual(switched, [
            HostRoute(host: "h1", route: .thread(workspace: "ws1", thread: "th1")),
            HostRoute(host: "h2", route: .companionTarget("cmp_j")),
        ])

        // Also replaces legacy .companion route in place.
        let legacy: [HostRoute] = [HostRoute(host: "h1", route: .companion)]
        XCTAssertEqual(
            switchCompanionPath(legacy, host: "h2", companionID: "cmp_j"),
            [HostRoute(host: "h2", route: .companionTarget("cmp_j"))]
        )
    }

    func testSidebarSwitcherSelectionMarksRetainedCompanionAcrossTwoHosts() {
        let moss = companionRow(id: "cmp_m", name: "Moss", lead: true)
        let juniper = companionRow(id: "cmp_j", name: "Juniper", needsYou: 3)
        let hosts = [
            hostInput(id: "lightning", label: "Lightning", companions: [moss], runtimeID: "rt-l"),
            hostInput(id: "sls", label: "SLS", companions: [juniper], runtimeID: "rt-s"),
        ]
        let roster = buildUnifiedCompanionRoster(hosts: hosts, activeHostID: "lightning")
        let retained = RetainedSidebarCompanion(hostID: "sls", companionID: "cmp_j", entry: roster.entries[1])
        let display = resolveSidebarCompanionSelection(
            roster: roster,
            hosts: hosts,
            hostsLoaded: true,
            retained: retained,
            activeHostID: "lightning"
        )
        // Sidebar retains SLS's Juniper as the current companion for direct avatar tap and chevron switcher marking.
        XCTAssertEqual(display.selected?.hostID, "sls")
        XCTAssertEqual(display.selected?.row.id, "cmp_j")
        let items = buildCompanionSwitcherItems(
            roster: roster,
            currentHostID: display.selected!.hostID,
            currentEntry: display.selected!.row,
            currentHostLabel: display.selected!.hostLabel
        )
        XCTAssertEqual(items.map(\.id), ["lightning:cmp_m", "sls:cmp_j"])
        XCTAssertEqual(items.map(\.isCurrent), [false, true])
        XCTAssertEqual(items.map(\.subtitle), ["Lightning", "SLS"])
    }

    /// Approve on a needs-you card for a crew chat on another machine goes to that machine, not
    /// the companion's host (which doesn't have the chat). An unpaired machine says why instead.
    func testAnApprovalCardIsDecidedOnTheMachineItsChatRunsOn() async throws {
        final class Decisions: @unchecked Sendable {
            private let lock = NSLock()
            private var hosts: [String] = []
            func add(_ host: String) { lock.lock(); hosts.append(host); lock.unlock() }
            var all: [String] { lock.lock(); defer { lock.unlock() }; return hosts }
        }
        let decided = Decisions()
        let storage = MemoryStorage()
        storage.set(HostsModel.catalogKey, try encoded(HostCatalog(
            hosts: [SavedHost(id: "home", label: "Home"), SavedHost(id: "studio", label: "Studio")], active: "home")))
        let hosts = HostsModel(storage: storage, cache: nil, deviceLabel: "Test phone") { saved, store in
            let core = ChatCore(saved)
            core.runtimeID = "rt-" + saved.id
            core.onDecide = { core, intent in
                decided.add(saved.id)
                let late = decided.all.count > 2
                core.setOperation(intent, late ? "failed" : "succeeded", late ? LocalError(code: "remote_error", message: "", rpc_code: "not_found") : nil)
            }
            return CoreHost(core: core, store: store, transport: NullTransport(), storage: HostScopedStorage(base: storage, hostID: saved.id))
        }
        let rpc = FakeCompanionRPC()
        rpc.replies[.needsYouRefresh] = [.ok("{}"), .ok("{}"), .ok("{}")]
        CompanionModel.makeRPC = { _, _ in rpc }
        defer { CompanionModel.makeRPC = CompanionModel.liveRPC }
        let browse = BrowseModel(hosts: hosts)
        hosts.foreground(true)
        hosts.network(NetworkState(available: true, id: "net-1"))
        hosts.begin()
        try await waitUntil("both hosts ready", timeout: 10) { hosts.rows.allSatisfy { $0.view?.phase == "ready" && $0.view?.runtime_id != nil } }
        let model = CompanionModel(browse: browse)
        func card(_ host: CompanionLinkHost?) -> CompanionNeedsYouCard {
            CompanionNeedsYouCard(kind: "approval", companion_id: "cmp_j", workspace_id: "w", thread_id: "t", turn_id: "u", call_id: "c", host: host)
        }

        let remote = await model.decide(card(CompanionLinkHost(runtime_id: "rt-studio", label: "Studio Mac")), .approve)
        XCTAssertNil(remote)
        XCTAssertEqual(decided.all, ["studio"], "decided on the machine the chat runs on")
        let local = await model.decide(card(nil), .deny)
        XCTAssertNil(local)
        XCTAssertEqual(decided.all, ["studio", "home"], "a chat on the companion's own host is decided there")
        let unpaired = await model.decide(card(CompanionLinkHost(runtime_id: "rt-far", label: "Far Mac")), .approve)
        XCTAssertEqual(unpaired, "It runs on Far Mac, which isn't paired with this phone.")
        XCTAssertEqual(decided.all, ["studio", "home"], "nothing is sent for a machine this phone can't reach")
        let refused = await model.decide(card(nil), .approve)
        XCTAssertEqual(refused, approvalGone, "a request that is gone is said, not reported as approved")
        await hosts.close()
        FocusClaim.owner = nil
    }
}
