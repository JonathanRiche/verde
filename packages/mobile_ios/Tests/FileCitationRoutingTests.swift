import CryptoKit
import XCTest
@testable import VerdeApp

/// Cross-host file citation routing, access-boundary preservation, ambiguous-path handling,
/// pinned BrowseModel propagation, and universal open -> edit -> save -> reopen parity
/// (Android FileCitationRoutingTest parity).
final class FileCitationRoutingTests: XCTestCase {
    private func workspace(_ id: String, _ label: String, _ path: String, bindings: [RepositoryBinding] = []) -> Workspace {
        Workspace(
            workspace_id: id,
            label: label,
            path: path,
            open: true,
            panes: [],
            threads: [],
            repositories: bindings.isEmpty ? [] : [Repository(repository_id: "primary", label: "Primary", vcs_identity: nil, default_branch: nil, bindings: bindings)]
        )
    }

    private func slice(
        id: String,
        label: String,
        index: Int,
        runtimeID: String,
        workspaces: [Workspace],
        authState: String = "paired",
        phase: String = "ready",
        scopes: [String] = ["chat:read", "repository:read", "chat:write"]
    ) -> DeviceSlice {
        let host = HostView(
            host_id: id,
            label: label,
            https_url: "https://\(id).example",
            runtime_id: runtimeID,
            instance_id: "inst-\(id)",
            phase: phase,
            lifecycle: .foreground,
            auth_state: authState,
            sync_state: phase == "ready" ? "ready" : "loading",
            capabilities: ["workspace.files.write.v1"],
            scopes: scopes,
            retry_at_ms: nil,
            trust_proposal: nil,
            update_required: false,
            error: nil
        )
        let state = BrowseState(
            hostID: id,
            row: HostRow(saved: SavedHost(id: id, label: label), view: host, operation: nil),
            home: nil,
            workspaces: WorkspacesView(
                items: workspaces,
                loading: false,
                stale: false,
                error: nil,
                history: HistoryView(query: "", items: [], next_cursor: nil, loading: false, error: nil)
            ),
            hasSynced: true
        )
        return DeviceSlice(id: id, label: label, index: index, state: state, hidden: [])
    }

    private var lightning: DeviceSlice {
        slice(
            id: "lightning",
            label: "Lightning",
            index: 0,
            runtimeID: "rt-lightning",
            workspaces: [
                workspace(companionsWorkspaceID, "Companions", "/home/volt/.local/share/verde/Native/companions"),
                workspace("dd1e48af92e33f49", "verde_workspace", "/home/volt/development/verde_workspace"),
            ]
        )
    }

    private var sls: DeviceSlice {
        slice(
            id: "sls",
            label: "SLS",
            index: 1,
            runtimeID: "rt-sls",
            workspaces: [
                workspace(
                    "b9fb95249045d321",
                    "mirage",
                    "/home/rtg/development/clients/mirage",
                    bindings: [RepositoryBinding(runtime_id: "rt-sls", root_path: "/home/rtg/development/clients/mirage", availability: "available")]
                ),
                workspace("baaa819e66d8f3be", "verde", "/home/rtg/development/verde"),
            ]
        )
    }

    func testMossOnLightningResolvesAllMirageBundleCitationsDirectlyToSLS() {
        let base = "/home/rtg/development/clients/mirage/bi-platform/report-bundles/2026-fall"
        for file in ["README.md", "manifest.json", "Fall-2026-Report-Bundle-Guide.docx", "mirage_bundled_reports_fall_2026.zip"] {
            let res = resolveFileCitation(
                FileCitation(path: "\(base)/\(file)"),
                originHostID: "lightning",
                originWorkspaceID: companionsWorkspaceID,
                slices: [lightning, sls]
            )
            XCTAssertEqual(res, .direct(hostID: "sls", workspaceID: "b9fb95249045d321", hostLabel: "SLS"), file)
        }
    }

    func testResolveWorkspaceFileTargetHandlesHomeExtraRootsAndExtensionlessFiles() {
        let slsWorkspaces = sls.state.workspaces!.items
        XCTAssertEqual(
            resolveWorkspaceFileTarget(
                absPath: "/home/rtg/development/clients/mirage/bi-platform/report-bundles/2026-fall/README.md",
                preferredWorkspaceID: "b9fb95249045d321",
                workspaces: slsWorkspaces
            ),
            FileEditTarget(workspaceID: "b9fb95249045d321", root: homeRoot, path: "bi-platform/report-bundles/2026-fall/README.md")
        )
        XCTAssertEqual(
            resolveWorkspaceFileTarget(
                absPath: "/home/rtg/development/clients/mirage/Makefile",
                preferredWorkspaceID: "b9fb95249045d321",
                workspaces: slsWorkspaces
            ),
            FileEditTarget(workspaceID: "b9fb95249045d321", root: homeRoot, path: "Makefile")
        )
        XCTAssertEqual(
            resolveWorkspaceFileTarget(
                absPath: "/home/rtg/development/clients/mirage/.env",
                preferredWorkspaceID: "b9fb95249045d321",
                workspaces: slsWorkspaces
            ),
            FileEditTarget(workspaceID: "b9fb95249045d321", root: homeRoot, path: ".env")
        )
        let extra = [
            ExplorerRoot(id: "home", name: "mirage", path: "/home/rtg/development/clients/mirage", home: true),
            ExplorerRoot(id: "shared-docs", name: "shared-docs", path: "/srv/shared-docs", home: false),
        ]
        XCTAssertEqual(
            resolveWorkspaceFileTarget(
                absPath: "/srv/shared-docs/notes/guide.md",
                preferredWorkspaceID: "b9fb95249045d321",
                workspaces: slsWorkspaces,
                explorerRoots: extra
            ),
            FileEditTarget(workspaceID: "b9fb95249045d321", root: "shared-docs", path: "notes/guide.md")
        )
        XCTAssertNil(resolveWorkspaceFileTarget(absPath: "/home/rtg/development/clients/mirage-other/README.md", preferredWorkspaceID: "b9fb95249045d321", workspaces: slsWorkspaces))
        XCTAssertNil(resolveWorkspaceFileTarget(absPath: "/home/rtg/development/clients/mirage", preferredWorkspaceID: "b9fb95249045d321", workspaces: slsWorkspaces))
        XCTAssertNil(resolveWorkspaceFileTarget(absPath: "/etc/passwd", preferredWorkspaceID: "b9fb95249045d321", workspaces: slsWorkspaces))
        XCTAssertNil(resolveWorkspaceFileTarget(absPath: "/home/rtg/development/clients/mirage/../secret", preferredWorkspaceID: "b9fb95249045d321", workspaces: slsWorkspaces))
    }

    func testPreservesAccessBoundariesScopesRevocationSiblingPrefixAndRelativePaths() {
        let readme = "/home/rtg/development/clients/mirage/bi-platform/report-bundles/2026-fall/README.md"

        XCTAssertFalse(pathWithinRoot("/home/rtg/development/clients/mirage-other/README.md", root: "/home/rtg/development/clients/mirage"))
        XCTAssertEqual(
            resolveFileCitation(FileCitation(path: "/home/rtg/development/clients/mirage-other/README.md"), originHostID: "lightning", originWorkspaceID: companionsWorkspaceID, slices: [lightning, sls]),
            .direct(hostID: "lightning", workspaceID: companionsWorkspaceID, hostLabel: nil)
        )

        for path in ["/etc/passwd", "/home/rtg/development/clients/mirage/../../.ssh/id_rsa", "README.md", "./manifest.json"] {
            XCTAssertEqual(
                resolveFileCitation(FileCitation(path: path), originHostID: "lightning", originWorkspaceID: companionsWorkspaceID, slices: [lightning, sls]),
                .direct(hostID: "lightning", workspaceID: companionsWorkspaceID, hostLabel: nil),
                path
            )
        }

        let noRepoRead = slice(id: "sls", label: "SLS", index: 1, runtimeID: "rt-sls", workspaces: sls.state.workspaces!.items, scopes: ["chat:read"])
        XCTAssertEqual(
            resolveFileCitation(FileCitation(path: readme), originHostID: "lightning", originWorkspaceID: companionsWorkspaceID, slices: [lightning, noRepoRead]),
            .direct(hostID: "lightning", workspaceID: companionsWorkspaceID, hostLabel: nil)
        )
        let revoked = slice(id: "sls", label: "SLS", index: 1, runtimeID: "rt-sls", workspaces: sls.state.workspaces!.items, authState: "revoked")
        XCTAssertEqual(
            resolveFileCitation(FileCitation(path: readme), originHostID: "lightning", originWorkspaceID: companionsWorkspaceID, slices: [lightning, revoked]),
            .direct(hostID: "lightning", workspaceID: companionsWorkspaceID, hostLabel: nil)
        )

        let foreign = slice(
            id: "other",
            label: "Other",
            index: 2,
            runtimeID: "rt-other",
            workspaces: [
                workspace("ws-other", "proxy", "/home/other/local", bindings: [
                    RepositoryBinding(runtime_id: "rt-sls", root_path: "/home/rtg/development/clients/mirage", availability: "available"),
                    RepositoryBinding(runtime_id: "rt-other", root_path: "/home/rtg/development/clients/mirage", availability: "unavailable"),
                ])
            ]
        )
        XCTAssertEqual(
            resolveFileCitation(FileCitation(path: readme), originHostID: "lightning", originWorkspaceID: companionsWorkspaceID, slices: [lightning, foreign]),
            .direct(hostID: "lightning", workspaceID: companionsWorkspaceID, hostLabel: nil)
        )

        let nested = slice(
            id: "sls",
            label: "SLS",
            index: 1,
            runtimeID: "rt-sls",
            workspaces: [
                workspace("b9fb95249045d321", "mirage", "/home/rtg/development/clients/mirage"),
                workspace("382cddf88ec72c98", "ad_assets", "/home/rtg/development/clients/mirage/ad_assets"),
            ]
        )
        XCTAssertEqual(
            resolveFileCitation(
                FileCitation(path: "/home/rtg/development/clients/mirage/ad_assets/banner.png"),
                originHostID: "lightning",
                originWorkspaceID: companionsWorkspaceID,
                slices: [lightning, nested]
            ),
            .direct(hostID: "sls", workspaceID: "382cddf88ec72c98", hostLabel: "SLS")
        )
    }

    func testAmbiguousPathsPromptInCompanionChatAndStayDirectInOwnWorkspace() {
        let shared = "/home/shared/mirage/report/README.md"
        let hostA = slice(id: "sls", label: "SLS", index: 1, runtimeID: "rt-sls", workspaces: [workspace("ws-sls", "mirage", "/home/shared/mirage")])
        let hostB = slice(id: "mac", label: "Mac Studio", index: 2, runtimeID: "rt-mac", workspaces: [workspace("ws-mac", "mirage-mac", "/home/shared/mirage")])

        let companion = resolveFileCitation(FileCitation(path: shared), originHostID: "lightning", originWorkspaceID: companionsWorkspaceID, slices: [lightning, hostA, hostB])
        guard case .ambiguous(_, let candidates) = companion else { return XCTFail("Expected ambiguous resolution") }
        XCTAssertEqual(candidates.map(\.hostID), ["sls", "mac"])

        let ownProject = resolveFileCitation(FileCitation(path: shared), originHostID: "sls", originWorkspaceID: "ws-sls", slices: [lightning, hostA, hostB])
        XCTAssertEqual(ownProject, .direct(hostID: "sls", workspaceID: "ws-sls", hostLabel: nil))
    }

    @MainActor
    func testPinnedBrowseModelCrossHostAndSameHostOpenEditSaveReopenConflictAndReadOnly() async throws {
        let readmePath = "/home/rtg/development/clients/mirage/bi-platform/report-bundles/2026-fall/README.md"
        let makefilePath = "/home/volt/development/verde_workspace/Makefile"
        let truncatedPath = "/home/rtg/development/clients/mirage/bi-platform/report-bundles/2026-fall/huge.log"
        let imagePath = "/home/rtg/development/clients/mirage/bi-platform/report-bundles/2026-fall/chart.png"

        let lightningCore = EditableHostCore(
            saved: SavedHost(id: "lightning", label: "Lightning"),
            workspaces: [
                workspace(companionsWorkspaceID, "Companions", "/home/volt/.local/share/verde/Native/companions"),
                workspace("dd1e48af92e33f49", "verde_workspace", "/home/volt/development/verde_workspace"),
            ],
            files: [makefilePath: .init(text: "build:\n\tzig build\n")]
        )
        let slsCore = EditableHostCore(
            saved: SavedHost(id: "sls", label: "SLS"),
            workspaces: [workspace("b9fb95249045d321", "mirage", "/home/rtg/development/clients/mirage")],
            files: [
                readmePath: .init(text: "# Mirage Fall 2026\n\nInitial guide."),
                truncatedPath: .init(text: "leading bytes\n", truncated: true, totalSize: 900_000),
                imagePath: .init(text: "", kind: "image"),
            ]
        )

        let storage = MemoryStorage()
        storage.set(HostsModel.catalogKey, try encoded(HostCatalog(hosts: [
            SavedHost(id: "lightning", label: "Lightning"),
            SavedHost(id: "sls", label: "SLS"),
        ], active: "lightning")))
        let hosts = HostsModel(storage: storage, cache: nil, deviceLabel: "Test phone") { saved, store in
            let core: HostCore = saved.id == "lightning" ? lightningCore : slsCore
            return CoreHost(core: core, store: store, transport: NullTransport(), storage: HostScopedStorage(base: storage, hostID: saved.id))
        }
        let root = BrowseModel(hosts: hosts)
        hosts.foreground(true)
        hosts.network(NetworkState(available: true, id: "net-1"))
        hosts.begin()
        try await waitUntil("both devices ready", timeout: 10) {
            hosts.rows.count == 2 && hosts.rows.allSatisfy { $0.view?.phase == "ready" }
        }

        // Pinned companion browse model shares root's live SLS child.
        let pinnedLightning = root.pinned("lightning")
        let pinnedSLS = pinnedLightning.pinned("sls")
        XCTAssertTrue(root.pinned("sls") === pinnedSLS)

        // 1. Cross-host README.md from Moss on Lightning resolves to SLS and supports open -> edit -> save -> reopen.
        let resolution = resolveFileCitation(FileCitation(path: readmePath), originHostID: "lightning", originWorkspaceID: companionsWorkspaceID, slices: deviceSlices(pinnedLightning))
        XCTAssertEqual(resolution, .direct(hostID: "sls", workspaceID: "b9fb95249045d321", hostLabel: "SLS"))
        let slsTarget = try XCTUnwrap(resolveWorkspaceFileTarget(absPath: readmePath, preferredWorkspaceID: "b9fb95249045d321", workspaces: pinnedSLS.state.workspaces?.items ?? []))
        XCTAssertEqual(slsTarget, FileEditTarget(workspaceID: "b9fb95249045d321", root: homeRoot, path: "bi-platform/report-bundles/2026-fall/README.md"))

        if let session = pinnedSLS.session { await session.start() }
        let slsHost = try XCTUnwrap(pinnedSLS.session?.host)
        let viewer = FileViewerModel()
        await viewer.load(host: slsHost, path: readmePath) { host in
            try await host.readWorkspaceFile(workspaceID: slsTarget.workspaceID, root: slsTarget.root, path: slsTarget.path, limit: ViewerKind.of(slsTarget.path).limit)
        }
        XCTAssertEqual(viewer.text, "# Mirage Fall 2026\n\nInitial guide.")
        let initialBase = try XCTUnwrap(viewer.editBase)
        XCTAssertTrue(lightningCore.reads.isEmpty, "Cross-host read must never touch Lightning")

        let editor = FileEditor(browse: pinnedSLS, target: slsTarget)
        XCTAssertTrue(editor.canBegin(path: readmePath, text: viewer.text, base: initialBase, partial: viewer.partial != nil))
        editor.begin(text: try XCTUnwrap(viewer.text), base: initialBase)
        editor.draft = "# Mirage Fall 2026\n\nUpdated from iPhone."
        // Unsaved cancel prompts before discarding.
        editor.cancel()
        XCTAssertTrue(editor.confirmDiscard)
        XCTAssertTrue(editor.editing)
        let savedResult = await editor.save()
        let saved = try XCTUnwrap(savedResult)
        await viewer.applySaved(saved, path: readmePath)
        XCTAssertEqual(viewer.text, "# Mirage Fall 2026\n\nUpdated from iPhone.")
        XCTAssertEqual(slsCore.saves.count, 1)
        XCTAssertTrue(lightningCore.saves.isEmpty)

        // Reopen reads persisted bytes + updated hash from SLS.
        let reopened = FileViewerModel()
        await reopened.load(host: slsHost, path: readmePath) { host in
            try await host.readWorkspaceFile(workspaceID: slsTarget.workspaceID, root: slsTarget.root, path: slsTarget.path, limit: ViewerKind.of(slsTarget.path).limit)
        }
        XCTAssertEqual(reopened.text, "# Mirage Fall 2026\n\nUpdated from iPhone.")
        XCTAssertEqual(reopened.editBase, saved.sha256)

        // 2. Concurrent edit conflict -> conflict alert -> Overwrite persists.
        editor.begin(text: try XCTUnwrap(reopened.text), base: try XCTUnwrap(reopened.editBase))
        editor.draft = "# Mirage Fall 2026\n\nResolved conflict."
        slsCore.setText(readmePath, "# Mirage Fall 2026\n\nExternal SLS edit.")
        let conflictSave = await editor.save()
        XCTAssertNil(conflictSave)
        XCTAssertTrue(editor.conflict)
        let overwrittenResult = await editor.overwrite()
        let overwritten = try XCTUnwrap(overwrittenResult)
        XCTAssertEqual(overwritten.text, "# Mirage Fall 2026\n\nResolved conflict.")
        XCTAssertEqual(slsCore.text(readmePath), "# Mirage Fall 2026\n\nResolved conflict.")

        // 3. Same-host extensionless Makefile opens, edits, saves, and reopens on Lightning.
        let makeTarget = try XCTUnwrap(resolveWorkspaceFileTarget(absPath: makefilePath, preferredWorkspaceID: "dd1e48af92e33f49", workspaces: pinnedLightning.state.workspaces?.items ?? []))
        if let session = pinnedLightning.session { await session.start() }
        let lightningHost = try XCTUnwrap(pinnedLightning.session?.host)
        let makeViewer = FileViewerModel()
        await makeViewer.load(host: lightningHost, path: makefilePath) { host in
            try await host.readWorkspaceFile(workspaceID: makeTarget.workspaceID, root: makeTarget.root, path: makeTarget.path, limit: ViewerKind.of(makeTarget.path).limit)
        }
        let makeEditor = FileEditor(browse: pinnedLightning, target: makeTarget)
        XCTAssertTrue(makeEditor.canBegin(path: makefilePath, text: makeViewer.text, base: makeViewer.editBase, partial: makeViewer.partial != nil))
        makeEditor.begin(text: try XCTUnwrap(makeViewer.text), base: try XCTUnwrap(makeViewer.editBase))
        makeEditor.draft = "build:\n\tzig build --release=safe\n"
        let makeSavedResult = await makeEditor.save()
        let makeSaved = try XCTUnwrap(makeSavedResult)
        XCTAssertEqual(makeSaved.text, "build:\n\tzig build --release=safe\n")
        XCTAssertEqual(lightningCore.text(makefilePath), "build:\n\tzig build --release=safe\n")

        // 4. Truncated preview (> 512 KiB) and read-only device grant never offer Edit.
        let truncTarget = try XCTUnwrap(resolveWorkspaceFileTarget(absPath: truncatedPath, preferredWorkspaceID: "b9fb95249045d321", workspaces: pinnedSLS.state.workspaces?.items ?? []))
        let truncViewer = FileViewerModel()
        await truncViewer.load(host: slsHost, path: truncatedPath) { host in
            try await host.readWorkspaceFile(workspaceID: truncTarget.workspaceID, root: truncTarget.root, path: truncTarget.path, limit: ViewerKind.of(truncTarget.path).limit)
        }
        XCTAssertNotNil(truncViewer.partial)
        XCTAssertNil(truncViewer.editBase)
        XCTAssertFalse(FileEditor.offers(path: truncatedPath, text: truncViewer.text, base: truncViewer.editBase, partial: truncViewer.partial != nil))

        slsCore.canEdit = false
        let roViewer = FileViewerModel()
        await roViewer.load(host: slsHost, path: readmePath) { host in
            try await host.readWorkspaceFile(workspaceID: slsTarget.workspaceID, root: slsTarget.root, path: slsTarget.path, limit: ViewerKind.of(slsTarget.path).limit)
        }
        XCTAssertEqual(roViewer.text, "# Mirage Fall 2026\n\nResolved conflict.")
        XCTAssertNil(roViewer.editBase)
        XCTAssertFalse(FileEditor.offers(path: readmePath, text: roViewer.text, base: roViewer.editBase, partial: roViewer.partial != nil))
        XCTAssertFalse(FileEditor.offers(path: imagePath, text: "x", base: saved.sha256, partial: false))

        await hosts.close()
    }
}

private final class EditableHostCore: HostCore {
    struct Entry {
        var text: String
        var truncated: Bool = false
        var totalSize: UInt64? = nil
        var kind: String? = nil
    }

    private let lock = NSLock()
    private var hostRow: HostView
    private let workspaces: [Workspace]
    private var files: [String: Entry]
    private var operations: [String: CoreOperation] = [:]
    private var lastRead: ExplorerFileView?
    private var lastSave: ExplorerSaveView?
    private var _canEdit = true
    private var _reads: [EventWorkspaceFileRead] = []
    private var _saves: [EventWorkspaceFileSave] = []
    private var sequence = 0

    init(saved: SavedHost, workspaces: [Workspace], files: [String: Entry]) {
        self.workspaces = workspaces
        self.files = files
        self.hostRow = HostView(
            host_id: saved.id,
            label: saved.label,
            https_url: "https://\(saved.id).example",
            runtime_id: "rt-\(saved.id)",
            instance_id: "inst-\(saved.id)",
            phase: "ready",
            lifecycle: .foreground,
            auth_state: "paired",
            sync_state: "ready",
            capabilities: ["workspace.files.write.v1"],
            scopes: ["chat:read", "repository:read", "chat:write"],
            retry_at_ms: nil,
            trust_proposal: nil,
            update_required: false,
            error: nil
        )
    }

    var canEdit: Bool {
        get { lock.withLock { _canEdit } }
        set { lock.withLock { _canEdit = newValue } }
    }
    var reads: [EventWorkspaceFileRead] { lock.withLock { _reads } }
    var saves: [EventWorkspaceFileSave] { lock.withLock { _saves } }
    func text(_ path: String) -> String? { lock.withLock { files[path]?.text } }
    func setText(_ path: String, _ text: String) { lock.withLock { files[path]?.text = text } }

    private func sha256Hex(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func resolveAbs(workspaceID: String, root: String, path: String) -> String? {
        guard root == homeRoot, let ws = workspaces.first(where: { $0.workspace_id == workspaceID }) else { return nil }
        let base = ws.path.hasSuffix("/") ? String(ws.path.dropLast()) : ws.path
        return base + "/" + path
    }

    func handle(_ bytes: Data) throws -> Data {
        lock.lock(); defer { lock.unlock() }
        let event = try JSONDecoder().decode(Event.self, from: bytes)
        switch event {
        case .workspace_file_read(let read):
            _reads.append(read)
            if let abs = resolveAbs(workspaceID: read.workspace_id, root: read.root, path: read.path), let entry = files[abs] {
                let kind = entry.kind ?? ((read.path as NSString).pathExtension.lowercased() == "md" ? "markdown" : "text")
                let hash = (!entry.truncated && (kind == "text" || kind == "markdown")) ? sha256Hex(entry.text) : nil
                lastRead = ExplorerFileView(
                    workspace_id: read.workspace_id,
                    root: read.root,
                    path: read.path,
                    supported: true,
                    loading: false,
                    result: ExplorerReadResult(
                        root: read.root,
                        path: read.path,
                        size: entry.totalSize ?? UInt64(entry.text.utf8.count),
                        kind: kind,
                        encoding: kind == "image" ? "none" : "utf8",
                        content: entry.text,
                        truncated: entry.truncated,
                        sha256: hash
                    ),
                    can_edit: _canEdit && !entry.truncated && hash != nil,
                    error: nil
                )
                operations[read.intent_id] = CoreOperation(intent_id: read.intent_id, state: "succeeded", error: nil)
            } else {
                operations[read.intent_id] = CoreOperation(intent_id: read.intent_id, state: "failed", error: LocalError(domain: "explorer", code: "not_found", message: "Not found."))
            }
        case .workspace_preview_close(let close):
            operations[close.intent_id] = CoreOperation(intent_id: close.intent_id, state: "succeeded", error: nil)
        case .workspace_file_save(let save):
            _saves.append(save)
            guard _canEdit else {
                operations[save.intent_id] = CoreOperation(intent_id: save.intent_id, state: "failed", error: LocalError(domain: "explorer", code: "scope_denied", message: "No write access."))
                break
            }
            guard let abs = resolveAbs(workspaceID: save.workspace_id, root: save.root, path: save.path), var entry = files[abs] else {
                operations[save.intent_id] = CoreOperation(intent_id: save.intent_id, state: "failed", error: LocalError(domain: "explorer", code: "not_found", message: "Not found."))
                break
            }
            if !save.overwrite, save.base_sha256 != sha256Hex(entry.text) {
                operations[save.intent_id] = CoreOperation(intent_id: save.intent_id, state: "failed", error: LocalError(domain: "explorer", code: "conflict", message: "Changed on host."))
                break
            }
            entry.text = save.content
            entry.truncated = false
            entry.totalSize = UInt64(save.content.utf8.count)
            files[abs] = entry
            let newHash = sha256Hex(save.content)
            lastSave = ExplorerSaveView(
                workspace_id: save.workspace_id,
                root: save.root,
                path: save.path,
                result: ExplorerWriteResult(root: save.root, path: save.path, size: UInt64(save.content.utf8.count), sha256: newHash)
            )
            operations[save.intent_id] = CoreOperation(intent_id: save.intent_id, state: "succeeded", error: nil)
        default:
            break
        }
        sequence += 1
        let batch = EffectBatch(api_version: 1, revision: "\(sequence)", effects: [
            .state_changed(EffectStateChanged(effect_id: "s\(sequence)", generation: "1", revision: "\(sequence)", scopes: ["hosts", "home", "workspaces", "operations"]))
        ])
        return try JSONEncoder().encode(batch)
    }

    func close() {}

    func query(_ selector: String) throws -> Data {
        lock.lock(); defer { lock.unlock() }
        switch selector {
        case "hosts":
            return try JSONEncoder().encode(HostsQuery(api_version: 1, revision: "\(sequence)", data: HostsView(items: [hostRow], operations: Array(operations.values)), error: nil))
        case "home":
            return try JSONEncoder().encode(HomeQuery(api_version: 1, revision: "\(sequence)", data: HomeView(items: [], loading: false, stale: false, incomplete_scopes: [], error: nil), error: nil))
        case "workspaces":
            return try JSONEncoder().encode(WorkspacesQuery(api_version: 1, revision: "\(sequence)", data: WorkspacesView(items: workspaces, loading: false, stale: false, error: nil, history: HistoryView(query: "", items: [], next_cursor: nil, loading: false, error: nil)), error: nil))
        case "operations":
            return try JSONEncoder().encode(OperationsQuery(api_version: 1, revision: "\(sequence)", data: OperationsView(items: Array(operations.values)), error: nil))
        case "workspace_file":
            return try JSONEncoder().encode(ExplorerFileQuery(api_version: 1, revision: "\(sequence)", data: lastRead, error: nil))
        case "workspace_file_save":
            return try JSONEncoder().encode(ExplorerSaveQuery(api_version: 1, revision: "\(sequence)", data: lastSave, error: nil))
        default:
            return Data("{\"api_version\":1,\"revision\":\"1\",\"data\":null,\"error\":null}".utf8)
        }
    }
}
