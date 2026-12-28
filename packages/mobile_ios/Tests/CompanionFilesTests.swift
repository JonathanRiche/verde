import XCTest
@testable import VerdeApp

/// The Files tab: words, which rows show and what they open, states, paging and the filter.
@MainActor
final class CompanionFilesTests: XCTestCase {
    private let now: Int64 = 1_800_000_000_000
    private let hour: Int64 = 3_600_000
    private let attachment = "0123456789abcdef0123456789abcdef"

    /// Answers file calls from a scripted core; `hold` keeps a method's call waiting until `release`.
    @MainActor private final class Core {
        var view = CompanionFilesView(companion_id: "m", loaded: true, supported: true)
        var calls: [(method: CompanionMethod, params: [String: JSONValue])] = []
        var codes: [CompanionMethod: String] = [:]
        /// What a successful call does to the view.
        var effect: (CompanionMethod) -> Void = { _ in }
        var hold: CompanionMethod?
        private var waiting: CheckedContinuation<Void, Never>?

        func state() -> CompanionFilesState {
            let state = CompanionFilesState(companionID: "m", step: .milliseconds(5), patience: .seconds(2), perform: { method, params in
                await self.perform(method, params)
            }, read: { self.view })
            state.appeared()
            return state
        }

        private func perform(_ method: CompanionMethod, _ params: [String: JSONValue]) async -> String? {
            calls.append((method, params))
            if hold == method { await withCheckedContinuation { waiting = $0 } }
            if let code = codes[method] { return code }
            effect(method)
            return nil
        }

        var held: Bool { waiting != nil }
        func release() { hold = nil; waiting?.resume(); waiting = nil }
        func count(_ method: CompanionMethod) -> Int { calls.filter { $0.method == method }.count }
    }

    private func text(_ value: JSONValue?) -> String? {
        if case .string(let text)? = value { return text }
        return nil
    }

    private func file(_ name: String, kind: String = "path", mime: String = "", by: String = "companion", sender: String = "",
                      earlier: Bool = false, state: String = "available") -> CompanionSharedFile {
        CompanionSharedFile(key: name, kind: kind, name: name, path: kind == "path" ? "/w/garden/" + name : "", mime: mime, size: 2048,
                            shared_by: by, sender_name: sender, shared_at_ms: now - 2 * hour, earlier: earlier,
                            workspace_id: companionsWorkspaceID, local_thread_id: "t", message_id: "msg",
                            image_index: kind == "image" ? 1 : nil, attachment_id: kind == "attachment" ? attachment : "", state: state)
    }

    /// A paired device that serves one workspace, `garden`, at `root`.
    private func device(_ id: String, root: String = "/w/garden", phase: String = "ready") -> DeviceSlice {
        let garden = Workspace(workspace_id: "garden", label: "Garden", path: root, open: true, panes: [], threads: [])
        let state = BrowseState(hostID: id, row: HostRow(saved: SavedHost(id: id, label: id), view: hostView(id, id, phase: phase), operation: nil),
                                workspaces: WorkspacesView(items: [garden], loading: false, stale: false, error: nil,
                                                           history: HistoryView(query: "", items: [], next_cursor: nil, loading: false, error: nil)))
        return DeviceSlice(id: id, label: id.capitalized, index: 0, state: state)
    }

    private func rows(_ files: [CompanionSharedFile], devices: [DeviceSlice] = []) -> [CompanionFileRow] {
        companionFileRows(files, hostID: "studio", workspaceID: companionsWorkspaceID) {
            companionFileElsewhere($0, hostID: "studio", workspaceID: companionsWorkspaceID, slices: devices)
        }
    }

    private func row(_ file: CompanionSharedFile) throws -> CompanionFileRow { try XCTUnwrap(rows([file]).first) }

    // MARK: Words

    func testFilesSitsRightAfterActivity() throws {
        let more = CompanionMainTab.more
        let activity = try XCTUnwrap(more.firstIndex(of: .activity))
        XCTAssertEqual(more[activity + 1], .files)
        XCTAssertEqual(CompanionMainTab.files.label, "Files")
    }

    func testWordsMatchTheOtherClients() {
        XCTAssertEqual(CompanionFilesFilter.allCases.map { $0.label("Hazel") }, ["All", "From Hazel", "From you"])
        XCTAssertEqual(CompanionFilesFilter.allCases.map(\.rawValue), ["", "companion", "user"])
        XCTAssertEqual(CompanionFilesFilter.all.emptyText("Hazel").title, "No files yet")
        XCTAssertEqual(CompanionFilesFilter.all.emptyText("Hazel").detail, "Files and media shared in this chat show up here.")
        XCTAssertEqual(CompanionFilesFilter.companion.emptyText("Hazel").title, "Nothing from Hazel yet")
        XCTAssertEqual(CompanionFilesFilter.user.emptyText("Hazel").title, "Nothing from you yet")
        XCTAssertNil(CompanionFilesFilter.user.emptyText("Hazel").detail)
        XCTAssertEqual(companionFilesErrorText("unsupported"), "Update Verde on this machine to see shared files.")
        XCTAssertEqual(companionFilePictureProblem(.unavailable), "Preview unavailable")
        XCTAssertNil(companionFilePictureProblem(.loading))
    }

    func testSecondLineLeavesOutWhatIsUnknown() throws {
        func line(_ file: CompanionSharedFile) throws -> String { companionFileDetail(try row(file), name: "Hazel", nowMs: now) }
        XCTAssertEqual(try line(file("bed.png")), "Hazel · PNG · 2 KB · 2 h ago")
        XCTAssertEqual(try line(file("plan.pdf", by: "user")), "You · PDF · 2 KB · 2 h ago")
        XCTAssertEqual(try line(file("a.md", by: "other", sender: "Wren", earlier: true)), "Wren · MD · 2 KB · 2 h ago · Earlier conversation")
        var bare = file("LICENSE")
        bare.size = nil
        bare.shared_at_ms = nil
        XCTAssertEqual(try line(bare), "Hazel")
        XCTAssertEqual(try line(file("gone.md", earlier: true, state: "missing")), "Hazel · No longer available")
    }

    func testSpokenLabels() throws {
        func label(_ file: CompanionSharedFile) throws -> String { companionFileLabel(try row(file), name: "Hazel", nowMs: now) }
        XCTAssertEqual(try label(file("x.png")), "Image x.png, from Hazel, 2 hours ago")
        XCTAssertEqual(try label(file("x.mp4", by: "user")), "Video x.mp4, from you, 2 hours ago")
        XCTAssertEqual(try label(file("x.md", by: "other", earlier: true)), "File x.md, 2 hours ago, earlier conversation")
        XCTAssertEqual(try label(file("x.png", state: "missing")), "Image x.png, from Hazel, no longer available")
        XCTAssertEqual(companionFileSpokenAgo(now, now), "just now")
        XCTAssertEqual(companionFileSpokenAgo(now - 60_000, now), "1 minute ago")
        XCTAssertEqual(companionFileSpokenAgo(now - 75 * hour, now), "3 days ago")
    }

    func testIntents() throws {
        let params: [String: JSONValue] = ["id": .string("m"), "shared_by": .string("user")]
        let first = try CompanionIntent.make(.filesRefresh, intentID: "i", params: JSONEncoder().encode(JSONValue.object(params)))
        XCTAssertEqual(first.0, "companion_files_refresh")
        XCTAssertEqual(text(first.1["id"]), "m")
        XCTAssertEqual(text(first.1["shared_by"]), "user")
        XCTAssertEqual(CompanionIntent.tag(.filesMore), "companion_files_more")
    }

    // MARK: Rows

    func testEachKindOpensWhatTheChatOpens() throws {
        XCTAssertEqual(try row(file("a.md")).open,
                       .viewer(path: "/w/garden/a.md", target: MediaTarget(hostID: "studio", workspaceID: companionsWorkspaceID, hostLabel: nil)))
        XCTAssertEqual(try row(file("p.png", kind: "image")).open,
                       .picture(workspaceID: companionsWorkspaceID, threadID: "t", messageID: "msg", index: 1))
        let video = "verde-attachment:" + companionsWorkspaceID + "/t/" + attachment + "/trip.mp4"
        XCTAssertEqual(try row(file("trip.mp4", kind: "attachment", mime: "video/mp4")).open,
                       .viewer(path: video, target: MediaTarget(hostID: "studio", workspaceID: companionsWorkspaceID, hostLabel: nil)))
        // The chat has no viewer for other attachments, and a file that is gone opens nothing.
        XCTAssertNil(try row(file("a.pdf", kind: "attachment", mime: "application/pdf")).open)
        XCTAssertNil(try row(file("a.md", state: "missing")).open)
        XCTAssertTrue(try row(file("a.md", state: "missing")).missing)
        XCTAssertNil(try row(file("p.png", kind: "image", state: "missing")).open)
    }

    func testViewerRequestsNameTheWorkspaceThatHoldsTheFile() {
        let target = MediaTarget(hostID: "studio", workspaceID: companionsWorkspaceID, hostLabel: nil)
        // Another device has the path too; the file's own host is never left.
        let request = companionFileRequest(path: "/w/garden/a.mp4", target: target, play: true, slices: [device("lab"), device("studio")])
        XCTAssertEqual(request.hostID, "studio")
        XCTAssertEqual(request.workspaceID, "garden")
        XCTAssertEqual(request.citation.path, "/w/garden/a.mp4")
        XCTAssertTrue(request.play)
        let own = companionFileRequest(path: "/data/companions/hazel/a.md", target: target, play: false, slices: [device("studio")])
        XCTAssertEqual(own.hostID, "studio")
        XCTAssertEqual(own.workspaceID, companionsWorkspaceID)
        let video = "verde-attachment:" + companionsWorkspaceID + "/t/" + attachment + "/trip.mp4"
        XCTAssertEqual(companionFileRequest(path: video, target: target, play: true, slices: [device("studio")]).citation.path, video)
    }

    func testElsewhereShowsOnlyWhenAnotherPairedDeviceHasThePath() throws {
        let away = file("a.md", state: "elsewhere")
        XCTAssertTrue(rows([away]).isEmpty)
        XCTAssertTrue(rows([away], devices: [device("studio"), device("lab", root: "/other")]).isEmpty)
        XCTAssertTrue(rows([file("p.png", kind: "image", state: "elsewhere")], devices: [device("lab")]).isEmpty)
        let one = rows([away, file("b.md")], devices: [device("studio"), device("lab")])
        XCTAssertEqual(one.map(\.id), ["a.md", "b.md"], "the host's order")
        XCTAssertEqual(one[0].open, .viewer(path: "/w/garden/a.md", target: MediaTarget(hostID: "lab", workspaceID: "garden", hostLabel: "Lab")))
        XCTAssertFalse(one[0].missing)
        let several = try XCTUnwrap(rows([away], devices: [device("studio"), device("lab"), device("shed")]).first)
        guard case .ask(let path, let candidates)? = several.open else { return XCTFail("asks which device") }
        XCTAssertEqual(path, "/w/garden/a.md")
        XCTAssertEqual(candidates.map(\.hostID), ["lab", "shed"])
    }

    func testPlacesFollowTheDevices() {
        let places = CompanionFilePlaces()
        places.update([device("studio")], hostID: "studio", workspaceID: companionsWorkspaceID)
        XCTAssertNil(places.open("/w/garden/a.md"))
        XCTAssertNil(places.open("/w/garden/a.md"), "remembered")
        places.update([device("studio"), device("lab")], hostID: "studio", workspaceID: companionsWorkspaceID)
        XCTAssertNotNil(places.open("/w/garden/a.md"), "a newly paired device has it")
    }

    // MARK: States

    func testPhases() {
        func phase(_ view: CompanionFilesView?, supported: Bool? = true, shown: Int = 0, ready: Bool = true, code: String? = nil) -> CompanionFilesPhase {
            companionFilesPhase(view, supported: supported, shown: shown, ready: ready, loadCode: code)
        }
        let failed = LocalError(code: "timeout", message: "x")
        XCTAssertEqual(phase(nil), .loading)
        XCTAssertEqual(phase(nil, ready: false), .error(companionFilesErrorText("offline")))
        XCTAssertEqual(phase(nil, supported: false), .unsupported)
        XCTAssertEqual(phase(nil, supported: nil, code: "unsupported"), .unsupported)
        XCTAssertNotEqual(phase(nil, supported: false, ready: false), .unsupported, "an offline host's capabilities aren't known")
        XCTAssertEqual(phase(CompanionFilesView(companion_id: "m", loading: true), code: "timeout"), .loading, "the core is still at it")
        XCTAssertEqual(phase(CompanionFilesView(companion_id: "m", error: failed)), .error(companionFilesErrorText("timeout")))
        XCTAssertEqual(phase(CompanionFilesView(companion_id: "m", loaded: true)), .empty)
        XCTAssertEqual(phase(CompanionFilesView(companion_id: "m", loaded: true, has_more: true)), .loading, "only hidden rows so far")
        XCTAssertEqual(phase(CompanionFilesView(companion_id: "m", loaded: true, has_more: true, error: failed)), .error(companionFilesErrorText("timeout")))
        XCTAssertEqual(phase(CompanionFilesView(companion_id: "m", loaded: true, error: failed), shown: 3), .list, "rows stay through a failure")
    }

    func testNextPageIsDueNearTheEndOrWithNothingToScroll() {
        XCTAssertTrue(companionFilesNearEnd(lastVisible: -1, shown: 0))
        XCTAssertTrue(companionFilesNearEnd(lastVisible: 38, shown: 40))
        XCTAssertFalse(companionFilesNearEnd(lastVisible: 9, shown: 40))
        XCTAssertFalse(companionFilesNearEnd(lastVisible: 39, shown: 80), "a new page moves the end")
    }

    func testRowsOnScreen() {
        let list = rows([file("a.md"), file("b.md"), file("c.md")])
        let screen = CompanionFilesOnScreen()
        XCTAssertEqual(screen.last(in: list, visit: 0), -1)
        screen.add(list[0], visit: 0)
        screen.add(list[1], visit: 0)
        XCTAssertEqual(screen.last(in: list, visit: 0), 1)
        // The rebuilt list's row appears before the old one goes.
        screen.add(list[0], visit: 1)
        screen.remove(list[0], visit: 0)
        screen.remove(list[1], visit: 0)
        XCTAssertEqual(screen.last(in: list, visit: 1), 0)
        XCTAssertEqual(screen.last(in: list, visit: 0), -1)
    }

    // MARK: Calls

    func testFilterSwitchIgnoresTheLateAnswer() async throws {
        let core = Core()
        let state = core.state()
        core.hold = .filesRefresh
        core.codes[.filesRefresh] = "timeout"
        let first = Task { await state.load() }
        try await waitUntil("first page asked") { core.held }
        state.pick(.user)
        XCTAssertNil(state.mine(core.view), "the core still shows all files")
        core.release()
        await first.value
        XCTAssertNil(state.loadCode)

        core.codes = [:]
        await state.load()
        XCTAssertEqual(text(core.calls.last?.params["shared_by"]), "user")
        XCTAssertEqual(text(core.calls.last?.params["id"]), "m")
        core.view.shared_by = "user"
        XCTAssertNotNil(state.mine(core.view))
    }

    func testAPageOfOnlyHiddenRowsLoadsTheNextByItself() async {
        let core = Core()
        core.view.has_more = true
        core.view.files = [file("1.md", state: "elsewhere")]
        core.effect = { _ in
            let page = core.count(.filesMore)
            core.view.files.append(self.file("\(page + 1).md", state: page < 3 ? "elsewhere" : "available"))
        }
        let state = core.state()
        await state.fill { companionFilesNearEnd(lastVisible: -1, shown: self.rows($0.files).count + 5) }
        XCTAssertEqual(core.count(.filesMore), 3, "until a row shows, although there is more")
        XCTAssertTrue(state.askedMore)
    }

    func testPagesStopAtTheLastOne() async {
        let core = Core()
        core.view.has_more = true
        core.effect = { _ in core.view.has_more = core.count(.filesMore) < 2 }
        await core.state().fill { _ in true }
        XCTAssertEqual(core.count(.filesMore), 2)
    }

    func testAFailedPageWaitsForRetry() async {
        let core = Core()
        core.view.has_more = true
        core.codes[.filesMore] = "timeout"
        core.effect = { _ in core.view.has_more = false; core.view.error = nil }
        let state = core.state()
        await state.fill { _ in true }
        XCTAssertEqual(state.moreCode, "timeout")
        core.view.error = LocalError(code: "timeout", message: "x")
        await state.fill { _ in true }
        XCTAssertEqual(core.count(.filesMore), 1, "nothing is asked again by itself")
        core.codes = [:]
        await state.fill(retry: true) { _ in false }
        XCTAssertEqual(core.count(.filesMore), 2)
        XCTAssertNil(state.moreCode)
    }

    func testARefreshOvertakingAPageIsNoFailure() async throws {
        let core = Core()
        core.view.has_more = true
        core.hold = .filesMore
        core.codes[.filesMore] = "cancelled"
        let state = core.state()
        let page = Task { await state.fill { _ in true } }
        try await waitUntil("page asked") { core.held }
        await state.load()
        core.release()
        await page.value
        XCTAssertNil(state.moreCode)
        XCTAssertFalse(state.askedMore)
    }

    func testNothingLoadsOffScreenAndAnotherFilterStartsItsOwn() async throws {
        let core = Core()
        core.view.has_more = true
        let state = core.state()
        state.disappeared()
        await state.fill { _ in true }
        XCTAssertEqual(core.count(.filesMore), 0)

        state.appeared()
        core.hold = .filesMore
        core.effect = { _ in core.view.has_more = false }
        let old = Task { await state.fill { _ in true } }
        try await waitUntil("page asked") { core.held }
        await state.fill { _ in true }
        XCTAssertEqual(core.count(.filesMore), 1, "one page at a time")
        state.pick(.companion)
        core.release()
        await old.value
        XCTAssertFalse(state.askedMore)
        core.view.shared_by = "companion"
        core.view.has_more = true
        await state.fill { _ in true }
        XCTAssertEqual(core.count(.filesMore), 2)
    }
}
