import XCTest
@testable import VerdeApp

final class ShareTargetTests: XCTestCase {

    func testParseShareURLAcceptsValidBatchIDAndRejectsTraversal() {
        let valid = URL(string: "verde://share?id=abc-123_XYZ")!
        XCTAssertEqual(SharedShareQueue.parseShareURL(valid), "abc-123_XYZ")
        XCTAssertEqual(SharedShareQueue.shareURL(batchID: "abc-123_XYZ")?.absoluteString, "verde://share?id=abc-123_XYZ")

        XCTAssertNil(SharedShareQueue.parseShareURL(URL(string: "verde://share?id=../escape")!))
        XCTAssertNil(SharedShareQueue.parseShareURL(URL(string: "verde://share?id=")!))
        XCTAssertNil(SharedShareQueue.parseShareURL(URL(string: "verde://open?id=abc")!))
        XCTAssertNil(SharedShareQueue.parseShareURL(URL(string: "https://verdeai.link/share?id=abc")!))
    }

    func testAttachmentSupportClassifiesImagesPdfsAndFormatsSizes() {
        XCTAssertEqual(SharedAttachmentSupport.classify(mime: "image/png", name: "shot.png"), .image)
        XCTAssertEqual(SharedAttachmentSupport.classify(mime: "application/pdf", name: "report.pdf"), .pdf)
        XCTAssertEqual(SharedAttachmentSupport.classify(mime: "application/octet-stream", name: "Invoice.PDF"), .pdf)
        XCTAssertEqual(SharedAttachmentSupport.classify(mime: nil, name: "doc", utTypeIdentifier: "com.adobe.pdf"), .pdf)
        XCTAssertNil(SharedAttachmentSupport.classify(mime: "application/zip", name: "archive.zip"))
        XCTAssertNil(SharedAttachmentSupport.classify(mime: "video/mp4", name: "clip.mp4"))

        XCTAssertEqual(SharedAttachmentSupport.typeBadge(mime: "application/pdf", name: "report.pdf"), "PDF")
        XCTAssertEqual(SharedAttachmentSupport.typeBadge(mime: "text/csv", name: "data.csv"), "CSV")
        XCTAssertEqual(SharedAttachmentSupport.formatFileSize(512), "512 B")
        XCTAssertEqual(SharedAttachmentSupport.formatFileSize(2048), "2 KB")
        XCTAssertEqual(SharedAttachmentSupport.formatFileSize(Int64(3.5 * 1024 * 1024)), "3.5 MB")
        XCTAssertEqual(fileAttachmentDisplayName(name: "verde-attachment:0123", mime: "application/pdf"), "Document.pdf")
        XCTAssertEqual(fileAttachmentDisplayName(name: "/tmp/Quarterly.pdf", mime: "application/pdf"), "Quarterly.pdf")
    }

    func testStageFilesAcceptsPdfRejectsOver25MbAndUnsupportedAndCleansUp() throws {
        let fm = FileManager.default
        let tempBase = fm.temporaryDirectory.appendingPathComponent("verde-share-tests-\(UUID().uuidString)", isDirectory: true)
        let srcDir = tempBase.appendingPathComponent("src", isDirectory: true)
        let inboxBase = tempBase.appendingPathComponent("inbox", isDirectory: true)
        try fm.createDirectory(at: srcDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempBase) }

        let pdfURL = srcDir.appendingPathComponent("quarterly.pdf")
        try Data("%PDF-1.4\nhello".utf8).write(to: pdfURL)

        let bigURL = srcDir.appendingPathComponent("huge.pdf")
        fm.createFile(atPath: bigURL.path, contents: nil)
        let handle = try FileHandle(forWritingTo: bigURL)
        let oneMB = Data(repeating: 0x41, count: 1024 * 1024)
        for _ in 0..<26 { try handle.write(contentsOf: oneMB) }
        try handle.close()

        let zipURL = srcDir.appendingPathComponent("bundle.zip")
        try Data("PK\u{03}\u{04}".utf8).write(to: zipURL)

        let batch = try XCTUnwrap(SharedShareQueue.stageFiles([
            IncomingShareFile(name: "quarterly.pdf", mime: "application/pdf", utTypeIdentifier: "com.adobe.pdf", sourceURL: pdfURL),
            IncomingShareFile(name: "huge.pdf", mime: "application/pdf", utTypeIdentifier: "com.adobe.pdf", sourceURL: bigURL),
            IncomingShareFile(name: "bundle.zip", mime: "application/zip", utTypeIdentifier: "public.zip-archive", sourceURL: zipURL),
        ], initialText: "Please review", baseDirectory: inboxBase))

        XCTAssertEqual(batch.items.count, 1)
        XCTAssertEqual(batch.items[0].name, "quarterly.pdf")
        XCTAssertEqual(batch.items[0].mime, "application/pdf")
        XCTAssertEqual(batch.items[0].kind, .pdf)
        XCTAssertEqual(batch.initialText, "Please review")

        XCTAssertEqual(batch.issues.count, 2)
        XCTAssertTrue(batch.issues.contains(SharedShareIssue(name: "huge.pdf", reason: .tooLarge)))
        XCTAssertTrue(batch.issues.contains(SharedShareIssue(name: "bundle.zip", reason: .unsupportedType)))

        let msg = try XCTUnwrap(SharedShareQueue.formatIssues(batch.issues))
        XCTAssertTrue(msg.contains("25 MB"), "expected 25 MB error, got \(msg)")
        XCTAssertTrue(msg.contains("bundle.zip"), "expected unsupported error, got \(msg)")

        let reloaded = try XCTUnwrap(SharedShareQueue.loadBatch(id: batch.id, baseDirectory: inboxBase))
        XCTAssertEqual(reloaded.items, batch.items)
        XCTAssertEqual(try Data(contentsOf: reloaded.fileURL(for: reloaded.items[0])), Data("%PDF-1.4\nhello".utf8))

        SharedShareQueue.cleanupBatch(id: batch.id, baseDirectory: inboxBase)
        XCTAssertNil(SharedShareQueue.loadBatch(id: batch.id, baseDirectory: inboxBase))
    }

    func testLastActiveChatPrefsRoundTrips() {
        let suite = UserDefaults(suiteName: "verde-share-last-active-\(UUID().uuidString)")!
        let rec = LastActiveChatRecord(hostID: "host-a", workspaceID: "ws-1", threadID: "th-42", companionID: "comp-1")
        LastActiveChatPrefs.save(rec, defaults: suite)
        XCTAssertEqual(LastActiveChatPrefs.load(defaults: suite), rec)
    }

    func testBuildShareDestinationsListsCompanionsAndRecentChatsAcrossHostsAndDefaultsToLastActive() {
        var hostAView = hostView("host-a", "Lightning", phase: "ready", lifecycle: .foreground, auth: "paired", sync: "ready")
        hostAView.runtime_id = "rt-a"
        var hostBView = hostView("host-b", "Studio", phase: "ready", lifecycle: .foreground, auth: "paired", sync: "ready")
        hostBView.runtime_id = "rt-b"
        let juniper = CompanionRow(id: "comp-juniper", name: "Juniper", thread_id: "th-juniper")

        let chatOld = ThreadSummary(workspace_id: "ws-verde", thread_id: "th-old", title: "Older thread", provider: "codex",
                                    model: nil, cwd: nil, open: true, archived: false, last_activity_at_ms: 1_000, status: "idle", history_bucket: "Today")
        let chatNewest = ThreadSummary(workspace_id: "ws-cloud", thread_id: "th-newest", title: "Newest thread", provider: "claude",
                                       model: nil, cwd: nil, open: true, archived: false, last_activity_at_ms: 9_000, status: "idle", history_bucket: "Today")

        var stateA = BrowseState(hostID: "host-a", row: HostRow(saved: SavedHost(id: "host-a", label: "Lightning"), view: hostAView))
        stateA.hasSynced = true
        stateA.workspaces = WorkspacesView(
            items: [Workspace(workspace_id: "ws-verde", label: "verde", path: "/repo/verde", open: true, panes: [], threads: [chatOld])],
            loading: false, stale: false, error: nil,
            history: HistoryView(query: "", items: [chatOld], next_cursor: nil, loading: false, error: nil)
        )

        var stateB = BrowseState(hostID: "host-b", row: HostRow(saved: SavedHost(id: "host-b", label: "Studio"), view: hostBView))
        stateB.hasSynced = true
        stateB.workspaces = WorkspacesView(
            items: [Workspace(workspace_id: "ws-cloud", label: "cloud", path: "/repo/cloud", open: true, panes: [], threads: [chatNewest])],
            loading: false, stale: false, error: nil,
            history: HistoryView(query: "", items: [chatNewest], next_cursor: nil, loading: false, error: nil)
        )

        let slices = [
            DeviceSlice(id: "host-a", label: "Lightning", index: 0, state: stateA, hidden: ["th-juniper"], questions: []),
            DeviceSlice(id: "host-b", label: "Studio", index: 1, state: stateB, hidden: [], questions: []),
        ]
        let roster = UnifiedCompanionRoster(
            entries: [
                UnifiedCompanionEntry(
                    hostID: "host-a",
                    canonicalHostID: "rt-a",
                    hostLabel: "Lightning",
                    row: juniper,
                    available: true,
                    activeOnHost: true,
                    needsYou: 0,
                    workspaces: stateA.workspaces?.items ?? [],
                    status: .online
                ),
            ],
            anyLoading: false,
            anySupported: true,
            offlineHosts: [],
            revokedHosts: []
        )

        let fallback = buildShareDestinations(slices: slices, roster: roster, lastActive: nil)
        XCTAssertEqual(fallback.companions.count, 1)
        XCTAssertEqual(fallback.companions[0].title, "Juniper")
        XCTAssertEqual(fallback.recentChats.count, 2)
        XCTAssertEqual(fallback.defaultDestination?.threadID, "th-newest")
        XCTAssertEqual(fallback.defaultDestination?.hostID, "host-b")

        let pinnedChat = buildShareDestinations(
            slices: slices,
            roster: roster,
            lastActive: LastActiveChatRecord(hostID: "host-a", workspaceID: "ws-verde", threadID: "th-old", companionID: nil)
        )
        XCTAssertEqual(pinnedChat.defaultDestination?.threadID, "th-old")
        XCTAssertEqual(pinnedChat.defaultDestination?.isLastActive, true)

        let pinnedCompanion = buildShareDestinations(
            slices: slices,
            roster: roster,
            lastActive: LastActiveChatRecord(hostID: "host-a", workspaceID: companionsWorkspaceID, threadID: "th-juniper", companionID: "comp-juniper")
        )
        XCTAssertEqual(pinnedCompanion.defaultDestination?.companionID, "comp-juniper")
        XCTAssertEqual(pinnedCompanion.defaultDestination?.isLastActive, true)
    }

    /// A chat keeps its last turn after the reply ended: sharing there sends a message, and only a
    /// reply still going (one waiting for approval too) gets a queued follow-up.
    @MainActor
    func testSharingQueuesAFollowupOnlyWhileTheChatIsReplying() async throws {
        let harness = ChatHarness()
        try await harness.launch(setup: { $0.ensured = true })
        let core = harness.core, hosts: HostsModel = harness.hosts
        let batch = SharedShareBatch(id: "share", initialText: "", items: [], issues: [],
                                     directory: FileManager.default.temporaryDirectory)
        let destination = ShareDestination(hostID: "alpha", hostLabel: "Studio", workspaceID: chatWS, threadID: chatThread,
                                           title: "Chat", subtitle: "", companionID: nil, companion: nil,
                                           available: true, lastActivityMs: nil, isLastActive: false)
        func submitted(after seen: Int) -> (id: String, queued: Bool)? {
            for event in core.events.all.dropFirst(seen) {
                if case .send(let e) = event { return (e.intent_id, false) }
                if case .followup_submit(let e) = event { return (e.intent_id, e.kind == .queue) }
            }
            return nil
        }
        let statuses: [(String?, Bool)] = [
            (nil, false), ("completed", false), ("failed", false), ("aborted", false), ("interrupted", false),
            ("working", true), ("waiting", true), ("accepted", true), ("running", true), ("waiting_approval", true),
        ]
        for (status, queued) in statuses {
            let name = status ?? "no turn"
            core.turnStatus = status
            let seen = core.events.all.count
            let share = Task { await sendSharedBatch(hosts: hosts, batch: batch, destination: destination, text: "Look at this", items: []) }
            try await waitUntil("shared with \(name)") { submitted(after: seen) != nil }
            let sent = try XCTUnwrap(submitted(after: seen))
            XCTAssertEqual(sent.queued, queued, name)
            core.operation(sent.id, "succeeded")
            let error = await share.value
            XCTAssertNil(error, name)
        }
        await harness.close()
    }
}
