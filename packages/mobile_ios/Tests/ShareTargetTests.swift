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

    // MARK: Sending

    private let destination = ShareDestination(hostID: "alpha", hostLabel: "Studio", workspaceID: chatWS, threadID: chatThread,
                                               title: "Chat", subtitle: "", companionID: nil, companion: nil,
                                               available: true, lastActivityMs: nil, isLastActive: false)

    @MainActor
    private func launched() async throws -> ChatHarness {
        SharedDraftHandoff.clear()
        let harness = ChatHarness()
        try await harness.launch(setup: { $0.ensured = true })
        return harness
    }

    /// What the person left in the chat before sharing.
    @MainActor
    private func leaveDraft(_ text: String, _ files: [String] = [], in harness: ChatHarness) async throws {
        let host = try XCTUnwrap(harness.hosts.session("alpha")?.host)
        try await host.send(.draft_set(EventDraftSet(now_ms: 0, wall_time_ms: 0, intent_id: UUID().uuidString, workspace_id: chatWS, thread_id: chatThread,
            text: text, attachments: files.map { AttachmentInput(local_id: $0, name: "\($0).pdf", mime: "application/pdf", byte_size: "3", bytes_base64: "YWJj") })))
    }

    /// A staged share of PDFs of these sizes, "shared-0", "shared-1", …
    private func staged(_ sizes: [Int]) throws -> SharedShareBatch {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("verde-share-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let items = try sizes.enumerated().map { index, size in
            try Data(repeating: 0x25, count: size).write(to: directory.appendingPathComponent("\(index).pdf"))
            return SharedShareItemManifest(id: "shared-\(index)", name: "\(index).pdf", mime: "application/pdf", kind: .pdf,
                                           byteSize: Int64(size), relativePath: "\(index).pdf")
        }
        return SharedShareBatch(id: "share", initialText: "", items: items, issues: [], directory: directory)
    }

    @MainActor
    private func share(_ batch: SharedShareBatch, _ text: String, in harness: ChatHarness, leftover: ShareLeftover = ShareLeftover()) async -> String? {
        await sendSharedBatch(hosts: harness.hosts, batch: batch, destination: destination, text: text, items: batch.items, leftover: leftover)
    }

    private func drafts(_ core: ChatCore) -> [EventDraftSet] {
        core.events.all.compactMap { if case .draft_set(let e) = $0 { return e }; return nil }
    }
    private func submitted(_ core: ChatCore, after seen: Int = 0) -> [(id: String, queued: Bool)] {
        core.events.all.dropFirst(seen).compactMap { (event: Event) -> (id: String, queued: Bool)? in
            if case .send(let e) = event { return (e.intent_id, false) }
            if case .followup_submit(let e) = event { return (e.intent_id, e.kind == .queue) }
            return nil
        }
    }
    @MainActor
    private func toldChat() -> Bool { SharedDraftHandoff.take(host: "alpha", workspace: chatWS, thread: chatThread) }

    /// A chat keeps its last turn after the reply ended: sharing there sends a message, and only a
    /// reply still going (one waiting for approval too) gets a queued follow-up.
    @MainActor
    func testSharingQueuesAFollowupOnlyWhileTheChatIsReplying() async throws {
        let harness = try await launched()
        let core = harness.core, batch = try staged([3])
        let statuses: [(String?, Bool)] = [
            (nil, false), ("completed", false), ("failed", false), ("aborted", false), ("interrupted", false),
            ("working", true), ("waiting", true), ("accepted", true), ("running", true), ("waiting_approval", true),
        ]
        for (status, queued) in statuses {
            let name = status ?? "no turn"
            try await leaveDraft("", in: harness)
            core.turnStatus = status
            let seen = core.events.all.count
            let sharing = Task { await share(batch, "Look at this", in: harness) }
            try await waitUntil("shared with \(name)") { !submitted(core, after: seen).isEmpty }
            let sent = try XCTUnwrap(submitted(core, after: seen).first)
            XCTAssertEqual(sent.queued, queued, name)
            if queued { core.operation(sent.id, "succeeded") } else { core.completeSend() }
            let error = await sharing.value
            XCTAssertNil(error, name)
            XCTAssertEqual(drafts(core).last?.text, "Look at this", name)
            XCTAssertFalse(toldChat(), name)
        }
        await harness.close()
    }

    func testSharedTextGoesBelowTheDraft() {
        XCTAssertEqual(sharedDraftText("Mine", "Shared"), "Mine\n\nShared")
        XCTAssertEqual(sharedDraftText("Mine\n", "Shared"), "Mine\n\nShared")
        XCTAssertEqual(sharedDraftText("Mine\n", ""), "Mine\n")
        XCTAssertEqual(sharedDraftText(" \n", "Shared"), "Shared")
        XCTAssertEqual(sharedDraftText("", ""), "")
    }

    @MainActor
    func testSharingIntoAChatWithADraftAddsToItAndSendsNothing() async throws {
        for status in [nil, "running"] as [String?] {
            let harness = try await launched()
            harness.core.turnStatus = status
            try await leaveDraft("My unsent words", in: harness)
            let error = try await share(staged([3]), "Look at this", in: harness)
            XCTAssertNil(error)
            XCTAssertTrue(submitted(harness.core).isEmpty)
            let draft = try XCTUnwrap(drafts(harness.core).last)
            XCTAssertEqual(draft.text, "My unsent words\n\nLook at this")
            XCTAssertEqual(draft.attachments.map(\.local_id), ["shared-0"])
            XCTAssertTrue(toldChat())
            await harness.close()
        }
    }

    /// The draft's own files go back by reference: the core keeps their bytes.
    @MainActor
    func testSharingKeepsTheDraftsAttachments() async throws {
        let harness = try await launched()
        try await leaveDraft("", ["mine-0", "mine-1"], in: harness)
        let error = try await share(staged([3]), "", in: harness)
        XCTAssertNil(error)
        XCTAssertTrue(submitted(harness.core).isEmpty)
        let draft = try XCTUnwrap(drafts(harness.core).last)
        XCTAssertEqual(draft.text, "")
        XCTAssertEqual(draft.attachments.map(\.local_id), ["mine-0", "mine-1", "shared-0"])
        XCTAssertEqual(draft.attachments.map { $0.bytes_base64.isEmpty }, [true, true, false])
        XCTAssertTrue(toldChat())
        await harness.close()
    }

    @MainActor
    func testAReplyQuoteAloneIsADraftToo() async throws {
        let harness = try await launched()
        harness.core.canReply = true
        harness.core.reply = ChatReply(message_id: "m1", quote: "Done.")
        try await leaveDraft("", in: harness)
        let error = try await share(staged([3]), "Look at this", in: harness)
        XCTAssertNil(error)
        XCTAssertTrue(submitted(harness.core).isEmpty)
        XCTAssertEqual(drafts(harness.core).last?.text, "Look at this")
        XCTAssertEqual(harness.core.reply?.message_id, "m1")
        XCTAssertTrue(toldChat())
        await harness.close()
    }

    @MainActor
    func testAShareThatDoesNotFitLeavesTheDraftAlone() async throws {
        let harness = try await launched()
        try await leaveDraft("Mine", (0..<15).map { "mine-\($0)" }, in: harness)
        let error = try await share(staged([3, 3]), "Look at this", in: harness)
        XCTAssertEqual(error?.contains("15 of the 16"), true)
        XCTAssertTrue(submitted(harness.core).isEmpty)
        XCTAssertEqual(drafts(harness.core).count, 1)
        XCTAssertFalse(toldChat())
        await harness.close()
    }

    /// The core itself may refuse, for the draft or for a file's bytes: an error, and the host stays usable.
    @MainActor
    func testARefusedShareLeavesTheDraftAndTheHostAlone() async throws {
        let harness = try await launched()
        try await leaveDraft("Mine", ["mine-0"], in: harness)
        harness.core.rejectChunks = true
        let large = try await share(staged([SharedAttachmentSupport.inlineThresholdBytes + 1]), "Look at this", in: harness)
        XCTAssertNotNil(large)
        XCTAssertEqual(drafts(harness.core).count, 1)
        harness.core.rejectDraft = true
        let small = try await share(staged([3]), "Look at this", in: harness)
        XCTAssertEqual(small, "Draft is too large.")
        XCTAssertTrue(submitted(harness.core).isEmpty)
        XCTAssertFalse(toldChat())
        await harness.close()
    }

    /// A share that couldn't be sent stays behind as the draft; trying again sends it, not a second copy.
    @MainActor
    func testTryingAgainAfterAFailedSendStillSends() async throws {
        let harness = try await launched()
        let core = harness.core, batch = try staged([3]), leftover = ShareLeftover()
        for attempt in 1...2 {
            let sharing = Task { await share(batch, "Look at this", in: harness, leftover: leftover) }
            try await waitUntil("send \(attempt)") { submitted(core).count == attempt }
            core.completeSend(attempt == 1 ? "failed" : "succeeded", attempt == 1 ? LocalError(code: "offline", message: "No answer.") : nil)
            let error = await sharing.value
            XCTAssertEqual(error, attempt == 1 ? "No answer." : nil)
        }
        XCTAssertEqual(drafts(core).map(\.text), ["Look at this", "Look at this"])
        XCTAssertEqual(drafts(core).last?.attachments.map(\.local_id), ["shared-0"])
        await harness.close()
    }

    /// Until the host answers, the draft is the message on its way: sharing waits for it.
    @MainActor
    func testSharingWaitsForAMessageOnItsWay() async throws {
        let harness = try await launched()
        let core = harness.core, batch = try staged([3])
        let first = Task { await share(batch, "First", in: harness) }
        try await waitUntil("first send") { submitted(core).count == 1 }
        let second = Task { await share(batch, "Second", in: harness) }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(drafts(core).map(\.text), ["First"])
        core.completeSend()
        _ = await first.value
        try await waitUntil("second send") { submitted(core).count == 2 }
        core.completeSend()
        let error = await second.value
        XCTAssertNil(error)
        XCTAssertEqual(drafts(core).last?.text, "Second")
        await harness.close()
    }
}
