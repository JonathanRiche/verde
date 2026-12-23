import XCTest
@testable import VerdeApp

/// Mobile navigation v2: the merged chat list's rules across devices (pure, no hosts or cores).
final class ChatListTests: XCTestCase {
    private func thread(_ workspace: String, _ id: String, _ title: String, at: Int64?, state: String? = nil,
                        archived: Bool = false, pinned: Bool = false, pinnedAt: Int64? = nil) -> ThreadSummary {
        var made = ThreadSummary(workspace_id: workspace, thread_id: id, title: title, provider: "codex", model: nil, cwd: nil,
                                 open: true, archived: archived, last_activity_at_ms: at, status: "", history_bucket: "")
        made.state = state
        made.pinned = pinned
        made.pinned_at_ms = pinnedAt
        return made
    }

    private func workspace(_ id: String, _ label: String, path: String, open: Bool = true, threads: [ThreadSummary] = []) -> Workspace {
        Workspace(workspace_id: id, label: label, path: path, open: open, panes: [], threads: threads)
    }

    private func views(_ items: [Workspace]) -> WorkspacesView {
        WorkspacesView(items: items, loading: false, stale: false, error: nil,
                       history: HistoryView(query: "", items: [], next_cursor: nil, loading: false, error: nil))
    }

    /// A synced, connected device with live workspaces and an attention set.
    private func device(_ id: String, _ label: String, index: Int, workspaces: [Workspace], attention: AttentionView? = nil,
                        phase: String = "ready", connection: String = "ready", notice: Bool = false,
                        auth: String = "paired", cachedAt: Int64? = nil) -> DeviceSlice {
        var view = hostView(id, label, phase: phase, lifecycle: .foreground, auth: auth, sync: "ready")
        view.connection = connection
        view.connection_notice = notice
        var state = BrowseState(hostID: id, row: HostRow(saved: SavedHost(id: id, label: label), view: view))
        state.workspaces = views(workspaces)
        state.attention = attention
        state.savedAtMs = cachedAt
        state.hasSynced = cachedAt == nil
        return DeviceSlice(id: id, label: label, index: index, state: state)
    }

    func testQuestionPromotesOnlyItsOwnDeviceAndDoesNotDuplicateRunningChat() {
        let ws = workspace("ws", "Project", path: "/project", threads: [thread("ws", "th", "Work", at: 1, state: "running")])
        var asking = device("A", "One", index: 0, workspaces: [ws])
        asking.questions = [UserQuestionCard(id: "card", thread_id: "th", workspace_id: "ws", turn_id: "turn",
                                             title: "Choose color", status: "open", questions: [], answers: nil)]
        let other = device("B", "Two", index: 1, workspaces: [ws])
        let list = mergeChatList([asking, other], filter: ChatListFilter(), recentLimit: 10)
        XCTAssertEqual(list.needs.map(\.host), ["A"])
        XCTAssertEqual(list.needs.first?.questions.first?.id, "card")
        XCTAssertEqual(list.running.map(\.host), ["B"])
    }

    func testStructuredInboxDropsBlockedAndFailedRowsAndKeepsProviderApproval() {
        let ws = workspace("ws", "Project", path: "/project")
        var needs = attention(needs: [("ws", "child"), ("ws", "protected")])
        needs.needs[1].kind = .needs_approval
        needs.failed = [AttentionChat(workspace_id: "ws", thread_id: "failed", title: "Failed", deep_link: "", state: .failed)]
        let base = device("A", "One", index: 0, workspaces: [ws], attention: needs)
        var state = base.state
        state.row?.view?.capabilities = ["chat.questions.v1"]
        var slice = DeviceSlice(id: base.id, label: base.label, index: base.index, state: state)
        slice.questions = [UserQuestionCard(id: "card", thread_id: "protected", workspace_id: "ws", turn_id: "turn",
                                            title: "Choose", status: "open", questions: [], answers: nil)]
        let merged = mergeChatList([slice], filter: ChatListFilter(), recentLimit: 10)
        XCTAssertEqual(merged.needs.map(\.thread.thread_id), ["protected"])
        XCTAssertEqual(merged.needs.first?.thread.status, "waiting_approval")
        XCTAssertEqual(merged.needs.first?.questions.first?.id, "card")
        XCTAssertEqual(workspaceMenuGroups([slice], device: nil).first?.open.first?.needs, 1)
    }

    private func attention(needs: [(String, String)] = [], running: [(String, String)] = [], recent: [(String, String)] = []) -> AttentionView {
        AttentionView(items: [], count: 0, loading: false,
                      needs: needs.map { AttentionNeed(workspace_id: $0.0, thread_id: $0.1, kind: .blocked, title: $0.1, deep_link: "") },
                      running: running.map { AttentionChat(workspace_id: $0.0, thread_id: $0.1, title: $0.1, deep_link: "", state: .running, status: "working") },
                      recent: recent.map { AttentionChat(workspace_id: $0.0, thread_id: $0.1, title: $0.1, deep_link: "", state: .idle, status: "") })
    }

    /// Lightning and SLS, each with a workspace called "verde".
    private var twoDevices: [DeviceSlice] {
        let lightning = device("lightning", "Lightning", index: 0,
            workspaces: [workspace("lw", "verde", path: "/home/me/verde",
                                   threads: [thread("lw", "c2", "Fix stuck steers", at: 900), thread("lw", "c1", "Triage", at: 100)])],
            attention: attention(needs: [("lw", "c2")], recent: [("lw", "c1")]))
        let sls = device("sls", "SLS", index: 1,
            workspaces: [workspace("sw", "verde", path: "/srv/verde",
                                   threads: [thread("sw", "s2", "Two-machine E2E", at: 950), thread("sw", "s3", "Remote error", at: 500)])],
            attention: attention(running: [("sw", "s2")], recent: [("sw", "s3")]))
        return [lightning, sls]
    }

    func testOnlyCheckedReviewsMoveIntoDone() {
        let list = mergeChatList(twoDevices, filter: ChatListFilter(), recentLimit: 10)
        let newest = list.recent[0].id, oldest = list.recent[1].id
        var review = ChatReview()
        review.observe([.init(id: newest, activity: 500, state: .unread),
                        .init(id: oldest, activity: 100, state: .unread)])
        var finished = FinishedChats(list.recent, review: review)
        XCTAssertEqual(finished.preview?.id, oldest)
        XCTAssertTrue(finished.done.isEmpty)
        review.prefer(newest)
        finished = FinishedChats(list.recent, review: review)
        XCTAssertEqual(finished.preview?.id, newest)
        XCTAssertEqual(finished.pending.count, 2)
        XCTAssertTrue(finished.done.isEmpty)
        review.finish(newest, revision: 500)
        finished = FinishedChats(list.recent, review: review)
        XCTAssertEqual(finished.preview?.id, oldest)
        XCTAssertEqual(finished.done.map(\.id), [newest])
    }

    func testReviewBeyondRecentLimitReturnsFromCatalogOnlyOnItsOwnHost() {
        let catalog = workspace("ws", "Verde", path: "/verde", threads: [
            thread("ws", "old", "Outside recent", at: 50),
            thread("ws", "new", "Latest", at: 90)])
        var live = attention(recent: [("ws", "new")])
        live.unread_chats = [AttentionChat(workspace_id: "ws", thread_id: "old", title: "Outside recent",
                                          deep_link: "", state: .unread, last_activity_at_ms: 50)]
        let one = device("one", "Laptop", index: 0, workspaces: [catalog], attention: live)
        let two = device("two", "Studio", index: 1, workspaces: [catalog], attention: attention())
        var review = ChatReview()
        review.observe(reviewUpdates(one))
        let list = mergeChatList([one, two], filter: ChatListFilter(), recentLimit: .max, review: review)
        XCTAssertEqual(list.recent.map(\.thread.thread_id), ["new", "old"])
        XCTAssertEqual(list.recent.map(\.host), ["one", "one"])
        let other = mergeChatList([one, two], filter: ChatListFilter(device: "two"), recentLimit: .max, review: review)
        XCTAssertTrue(other.recent.isEmpty)
    }

    func testAllDevicesMergesEachDevicesOwnRowsWithTheirIdentity() {
        let merged = mergeChatList(twoDevices, filter: ChatListFilter(), recentLimit: 10)
        XCTAssertEqual(merged.needs.map(\.id), [ChatListID(host: "lightning", workspace: "lw", thread: "c2")])
        XCTAssertEqual(merged.running.map(\.host), ["sls"])
        XCTAssertEqual(merged.recent.map(\.thread.thread_id), ["s3", "c1"], "Recent merges by recency across devices")
        XCTAssertEqual(merged.recent.map(\.deviceLabel), ["SLS", "Lightning"])
        XCTAssertEqual(merged.needs.first?.route, HostRoute(host: "lightning", route: .thread(workspace: "lw", thread: "c2")),
                       "A row opens on the device that owns it")
    }

    func testRowsAreNeverDedupedAcrossDevices() {
        var devices = twoDevices
        // The same ids on both devices are still two rows.
        devices[1] = device("sls", "SLS", index: 1,
                            workspaces: [workspace("lw", "verde", path: "/srv/verde", threads: [thread("lw", "c1", "Triage", at: 100)])],
                            attention: attention(recent: [("lw", "c1")]))
        let merged = mergeChatList(devices, filter: ChatListFilter(), recentLimit: 10)
        XCTAssertEqual(merged.recent.filter { $0.thread.thread_id == "c1" }.map(\.host), ["lightning", "sls"])
        XCTAssertEqual(Set(merged.recent.map(\.id)).count, merged.recent.count)
    }

    func testDeviceFilterShowsOneDevice() {
        let merged = mergeChatList(twoDevices, filter: ChatListFilter(device: "sls"), recentLimit: 10)
        XCTAssertTrue(merged.needs.isEmpty)
        XCTAssertEqual(Set(merged.running.map(\.host) + merged.recent.map(\.host)), ["sls"])
    }

    func testSameNamedWorkspacesStaySeparate() {
        let scope = WorkspaceRef(host: "sls", workspace: "sw")
        let merged = mergeChatList(twoDevices, filter: ChatListFilter(workspace: scope), recentLimit: 1)
        XCTAssertEqual(merged.running.map(\.thread.thread_id), ["s2"])
        XCTAssertEqual(merged.recent.map(\.thread.thread_id), ["s3"], "Only SLS's verde; Chats are not capped")
        XCTAssertEqual(workspaceChipLabel(ChatListFilter(workspace: scope), slices: twoDevices, multiDevice: true), "verde · SLS")
        XCTAssertEqual(workspaceChipLabel(ChatListFilter(device: "sls", workspace: scope), slices: twoDevices, multiDevice: true), "verde",
                       "The device is already chosen")
        let groups = workspaceMenuGroups(twoDevices, device: nil)
        XCTAssertEqual(groups.map(\.label), ["Lightning", "SLS"])
        XCTAssertEqual(groups.flatMap(\.open).map(\.ref), [WorkspaceRef(host: "lightning", workspace: "lw"), WorkspaceRef(host: "sls", workspace: "sw")])
        XCTAssertEqual(groups[0].open.first?.needs, 1)
        XCTAssertEqual(workspaceMenuGroups(twoDevices, device: "sls").map(\.id), ["sls"])
    }

    func testScopeKeepsArchivedApartAndAppliesLiveStates() {
        var devices = twoDevices
        devices[1] = device("sls", "SLS", index: 1,
            workspaces: [workspace("sw", "verde", path: "/srv/verde",
                                   threads: [thread("sw", "s2", "E2E", at: 950), thread("sw", "old", "Old", at: 1, archived: true)])],
            attention: attention(needs: [("sw", "s2")]))
        let merged = mergeChatList(devices, filter: ChatListFilter(workspace: WorkspaceRef(host: "sls", workspace: "sw")), recentLimit: 10)
        XCTAssertEqual(merged.needs.map(\.thread.thread_id), ["s2"], "The attention set's state wins over the catalog's")
        XCTAssertEqual(merged.archived.map(\.thread.thread_id), ["old"])
    }

    func testOfflineDeviceKeepsItsCachedRowsTaggedAndOthersUntouched() {
        var devices = twoDevices
        devices[1] = device("sls", "SLS", index: 1,
            workspaces: [workspace("sw", "verde", path: "/srv/verde", threads: [thread("sw", "s3", "Remote error", at: 500, state: "idle")])],
            attention: nil, phase: "connecting", connection: "offline", notice: true, cachedAt: 42)
        XCTAssertEqual(deviceStatus(devices[1].state), .offline)
        XCTAssertEqual(deviceStatus(devices[0].state), .online)
        let merged = mergeChatList(devices, filter: ChatListFilter(), recentLimit: 10)
        XCTAssertEqual(merged.recent.first { $0.host == "sls" }?.offline, true, "Cached rows from the catalog, dimmed")
        XCTAssertEqual(merged.recent.first { $0.host == "lightning" }?.offline, false)
        XCTAssertEqual(merged.needs.map(\.host), ["lightning"])
        XCTAssertEqual(chatListSubtitle(workspace: "verde", device: "SLS", state: nil, time: "5 min ago", offline: true), "verde · SLS · 5 min ago · offline")
    }

    func testSlowDevicesShowTheirOwnStatusNotAListWideSpinner() {
        let cached = device("sls", "SLS", index: 1, workspaces: [workspace("sw", "verde", path: "/srv/verde")], cachedAt: 42)
        XCTAssertEqual(deviceStatus(cached.state), .updating)
        var cold = cached.state
        cold.workspaces = nil
        cold.savedAtMs = nil
        cold.hasSynced = false
        cold.row?.view?.sync_state = "loading"
        cold.row?.view?.phase = "connecting"
        XCTAssertEqual(deviceStatus(cold), .loading)
        var reconnecting = twoDevices[0].state
        reconnecting.row?.view?.connection = "connecting"
        reconnecting.row?.view?.connection_notice = true
        XCTAssertEqual(deviceStatus(reconnecting), .reconnecting, "The quiet capsule, not a red line")
        reconnecting.row?.view?.connection_notice = false
        XCTAssertEqual(deviceStatus(reconnecting), .online, "Nothing before the core's notice")
    }

    func testUnpairedDevicesLeaveTheListAndTheDeviceCount() {
        var devices = twoDevices
        devices[1] = device("sls", "SLS", index: 1, workspaces: [], auth: "unpaired")
        XCTAssertEqual(pairedDeviceIDs(devices), ["lightning"])
        XCTAssertTrue(mergeChatList(devices, filter: ChatListFilter(), recentLimit: 10).recent.allSatisfy { $0.host == "lightning" })
    }

    func testFilterResetsWhenItsDeviceGoesAndWithOneDevice() {
        let scoped = ChatListFilter(device: "sls", workspace: WorkspaceRef(host: "sls", workspace: "sw"))
        XCTAssertEqual(effectiveChatListFilter(scoped, paired: ["lightning", "sls"]), scoped)
        XCTAssertEqual(effectiveChatListFilter(scoped, paired: ["lightning", "moon"]), ChatListFilter(), "A removed device resets to All")
        XCTAssertEqual(effectiveChatListFilter(ChatListFilter(device: "sls"), paired: ["sls"]), ChatListFilter(),
                       "One paired device: nothing to filter by device")
        XCTAssertEqual(effectiveChatListFilter(ChatListFilter(device: "lightning", workspace: WorkspaceRef(host: "sls", workspace: "sw")),
                                               paired: ["lightning", "sls"]), ChatListFilter(device: "lightning"))
        let stored = ChatListFilter(stored: "", workspaceHost: "sls", workspaceID: "sw")
        XCTAssertNil(stored.device)
        XCTAssertEqual(stored.workspace, WorkspaceRef(host: "sls", workspace: "sw"))
        XCTAssertEqual(ChatListFilter(stored: "", workspaceHost: "", workspaceID: ""), ChatListFilter())
    }

    func testSearchAndRecentCap() {
        let merged = mergeChatList(twoDevices, filter: ChatListFilter(), recentLimit: 1, query: "remote")
        XCTAssertEqual(merged.recent.map(\.thread.thread_id), ["s3"])
        XCTAssertTrue(merged.needs.isEmpty)
        XCTAssertEqual(mergeChatList(twoDevices, filter: ChatListFilter(), recentLimit: 1).recent.count, 1)
        XCTAssertEqual(mergeChatList(twoDevices, filter: ChatListFilter(), recentLimit: 10, query: "SLS").running.map(\.host), ["sls"],
                       "The device name matches too")
    }

    func testChatPlaceNamesTheWorkspaceAndDevice() {
        XCTAssertEqual(chatPlaceLabel(workspace: "verde", device: "SLS"), "verde · SLS")
        XCTAssertEqual(chatPlaceLabel(workspace: nil, device: "SLS"), "SLS")
        XCTAssertNil(chatPlaceLabel(workspace: nil, device: nil))
    }

    func testCompanionNeedsCoverEveryDeviceWithTheirOwner() {
        var devices = twoDevices
        devices[1] = device("sls", "SLS", index: 1,
            workspaces: [workspace("sw", "verde", path: "/srv/verde", threads: [thread("sw", "s4", "Approve deploy", at: 990)])],
            attention: attention(needs: [("sw", "s4")]))
        let needs = companionNeedsAcross(devices)
        XCTAssertEqual(needs.map(\.host), ["sls", "lightning"], "Newest first across devices")
        XCTAssertEqual(needs.first?.route, HostRoute(host: "sls", route: .thread(workspace: "sw", thread: "s4")))
        XCTAssertEqual(needs.map(\.deviceLabel), ["SLS", "Lightning"])
        // Failures keep their own pill.
        var failing = devices[0].state
        failing.attention?.failed = [AttentionChat(workspace_id: "lw", thread_id: "c1", title: "Triage", deep_link: "", state: .failed)]
        devices[0] = DeviceSlice(id: "lightning", label: "Lightning", index: 0, state: failing)
        XCTAssertEqual(companionNeedsAcross(devices).map(\.thread.thread_id), ["s4", "c2"])
    }

    func testOfflineChatIsReadableWithASlimStripAndNoRedCard() {
        var view = hostView("sls", "SLS", phase: "connecting", lifecycle: .foreground, sync: "stale")
        view.connection = "reconnecting"
        view.connection_notice = true
        var state = TranscriptState(browse: BrowseState(hostID: "sls", row: HostRow(saved: SavedHost(id: "sls", label: "SLS"), view: view)))
        XCTAssertEqual(transcriptOfflineLine(state), "SLS is offline · sending waits until it reconnects")
        XCTAssertNil(transcriptBanner(state, 0), "The strip replaces the red \"Can't reach\" card")
        XCTAssertEqual(transcriptPlaceholder(state), .offline, "No endless spinner without cached rows")
        state.thread = ChatThreadView(thread: thread("w", "t", "T", at: nil),
                                      rows: [ChatRow(id: "r1", role: "user", body: "hi")],
                                      page: ChatPage(has_older: false, cursor: nil, loading: false), turn: nil, approval: nil, usage: nil,
                                      stale: false, error: nil)
        XCTAssertEqual(transcriptOfflineLine(state), "SLS is offline · showing cached messages · sending waits until it reconnects")
        XCTAssertNil(transcriptPlaceholder(state))
        // A short reconnect keeps the quiet capsule, naming the device.
        state.browse.row?.view?.connection = "resuming"
        XCTAssertNil(transcriptOfflineLine(state))
        XCTAssertEqual(transcriptBanner(state, 0), Banner(text: "Reconnecting to SLS… · sending waits", slim: true))
        // Gates that need the user keep their own card.
        state.browse.row?.view?.connection = "offline"
        state.browse.row?.view?.update_required = true
        XCTAssertNil(transcriptOfflineLine(state))
        XCTAssertEqual(transcriptBanner(state, 0)?.error, true)
    }

    func testRoutesCarryTheirHost() {
        let a = HostRoute(host: "lightning", route: .thread(workspace: "w", thread: "t"))
        let b = HostRoute(host: "sls", route: .thread(workspace: "w", thread: "t"))
        XCTAssertNotEqual(a, b, "Same ids on two devices are two routes")
        XCTAssertEqual(adaptivePath([a], opening: b, docked: true), [b])
        XCTAssertEqual(adaptivePath([a], opening: b, docked: false), [a, b])
    }

    /// The orchestrating icon follows the core's label alone: an idle parent keeps it while a child works.
    func testOrchestratingLabelReachesTheRowBesideItsOtherMarks() {
        var parent = thread("lw", "p", "Parent", at: 900, state: "idle", pinned: true, pinnedAt: 1)
        parent.orchestrating_label = "Orchestrating: 2 chats working"
        let quiet = thread("lw", "q", "Quiet", at: 800, state: "idle")
        let slice = device("lightning", "Lightning", index: 0, workspaces: [workspace("lw", "verde", path: "/srv/verde", threads: [parent, quiet])],
                           attention: attention(recent: [("lw", "q")]))
        let merged = mergeChatList([slice], filter: ChatListFilter(), recentLimit: 10)
        XCTAssertEqual(merged.pinned.first?.thread.orchestrating_label, "Orchestrating: 2 chats working")
        XCTAssertEqual(merged.pinned.first.map { chatRowAccessibilityValue($0.thread) }, "Pinned, Orchestrating: 2 chats working")
        XCTAssertEqual(merged.recent.first.map { chatRowAccessibilityValue($0.thread) }, "")
    }

    func testOrchestratingGlyphStaysInsideItsBox() {
        let box = CGRect(x: 10, y: 20, width: 13, height: 13)
        let loose = box.insetBy(dx: -0.01, dy: -0.01)
        XCTAssertTrue(loose.contains(OrchestratingNodes().path(in: box).boundingRect))
        XCTAssertTrue(loose.contains(OrchestratingLines().path(in: box).boundingRect))
    }

    func testPinnedChatsAppearInPinnedSectionInPinOrderAndHideWhenEmpty() {
        let unpinned = mergeChatList(twoDevices, filter: ChatListFilter(), recentLimit: 10)
        XCTAssertTrue(unpinned.pinned.isEmpty, "Pinned section hides when nothing is pinned")

        let ws = workspace("lw", "verde", path: "/srv/verde", threads: [
            thread("lw", "p2", "Pinned second", at: 900, state: "running", pinned: true, pinnedAt: 200),
            thread("lw", "p1", "Pinned first", at: 100, state: "idle", pinned: true, pinnedAt: 100),
            thread("lw", "r1", "Running unpinned", at: 800, state: "running"),
            thread("lw", "d1", "Done unpinned", at: 700, state: "idle"),
        ])
        let att = attention(running: [("lw", "p2"), ("lw", "r1")], recent: [("lw", "d1")])
        let slice = device("lightning", "Lightning", index: 0, workspaces: [ws], attention: att)
        let merged = mergeChatList([slice], filter: ChatListFilter(), recentLimit: 10)
        XCTAssertEqual(merged.pinned.map(\.thread.thread_id), ["p1", "p2"], "Pinned order is oldest-pinned first")
        XCTAssertEqual(merged.running.map(\.thread.thread_id), ["r1"], "Pinned running chat is not duplicated in Active")
        XCTAssertEqual(merged.recent.map(\.thread.thread_id), ["d1"], "Pinned idle chat is not duplicated in Done")
        XCTAssertEqual(merged.pinned.first { $0.thread.thread_id == "p2" }?.thread.state, "running")

        let filtered = mergeChatList([slice], filter: ChatListFilter(), recentLimit: 10, query: "second")
        XCTAssertEqual(filtered.pinned.map(\.thread.thread_id), ["p2"])
        XCTAssertEqual(filtered.pinned.first?.canPin, false, "Hosts without chat.pin.v1 hide pin actions")

        var capableState = slice.state
        capableState.row?.view?.capabilities = ["chat.pin.v1"]
        let capable = DeviceSlice(id: slice.id, label: slice.label, index: slice.index, state: capableState)
        let capableMerged = mergeChatList([capable], filter: ChatListFilter(), recentLimit: 10)
        XCTAssertEqual(capableMerged.pinned.first?.canPin, true, "Hosts advertising chat.pin.v1 enable pin actions")
    }

    func testWideSidebarUsesCompactQuestionRowWhileNarrowPhoneKeepsInlineCard() {
        XCTAssertTrue(sidebarShowsInlineQuestionCard(docked: false), "Narrow phone keeps the inline question card")
        XCTAssertFalse(sidebarShowsInlineQuestionCard(docked: true), "Wide two-pane sidebar uses compact Needs you row")
    }
}

/// The companion keeps one conversation model (and so its draft) and its reading position while
/// it moves between the sheet and the third pane.
@MainActor
final class CompanionSurfaceTests: XCTestCase {
    func testTheSheetAndPaneShareOneConversation() async throws {
        let harness = ChatHarness()
        try await harness.launch()
        let surface = CompanionSurfaceState()
        let sheet = surface.conversation(browse: harness.browse, workspace: chatWS, thread: chatThread)
        surface.scroll.position = "m:7"
        surface.scroll.follow = false
        let pane = surface.conversation(browse: harness.browse, workspace: chatWS, thread: chatThread)
        XCTAssertTrue(sheet === pane, "Same model, so the unsaved draft stays")
        XCTAssertEqual(surface.scroll.position, "m:7")
        // The pane appears before the sheet goes: the chat stays visible.
        surface.show(sheet)
        surface.show(pane)
        XCTAssertFalse(surface.hide(sheet))
        XCTAssertTrue(surface.hide(pane))
        // Another thread starts fresh.
        let other = surface.conversation(browse: harness.browse, workspace: chatWS, thread: "other")
        XCTAssertFalse(other === sheet)
        XCTAssertNil(surface.scroll.position)
        XCTAssertTrue(surface.scroll.follow)
        other.stop()
        sheet.stop()
        await harness.close()
    }
}
