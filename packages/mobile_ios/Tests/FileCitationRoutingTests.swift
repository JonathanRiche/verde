import XCTest
@testable import VerdeApp

/// Cross-host file citation routing, access-boundary preservation, ambiguous-path handling, and
/// pinned BrowseModel propagation (Android FileCitationRoutingTest parity).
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
        scopes: [String] = ["chat:read", "repository:read"]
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
            capabilities: [],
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

    func testPreservesAccessBoundariesScopesRevocationSiblingPrefixAndRelativePaths() {
        let readme = "/home/rtg/development/clients/mirage/bi-platform/report-bundles/2026-fall/README.md"

        // Sibling prefix must never match `/home/rtg/development/clients/mirage`.
        XCTAssertFalse(pathWithinRoot("/home/rtg/development/clients/mirage-other/README.md", root: "/home/rtg/development/clients/mirage"))
        XCTAssertEqual(
            resolveFileCitation(FileCitation(path: "/home/rtg/development/clients/mirage-other/README.md"), originHostID: "lightning", originWorkspaceID: companionsWorkspaceID, slices: [lightning, sls]),
            .direct(hostID: "lightning", workspaceID: companionsWorkspaceID, hostLabel: nil)
        )

        // Out-of-workspace, traversal, and relative paths stay strictly on origin.
        for path in ["/etc/passwd", "/home/rtg/development/clients/mirage/../../.ssh/id_rsa", "README.md", "./manifest.json"] {
            XCTAssertEqual(
                resolveFileCitation(FileCitation(path: path), originHostID: "lightning", originWorkspaceID: companionsWorkspaceID, slices: [lightning, sls]),
                .direct(hostID: "lightning", workspaceID: companionsWorkspaceID, hostLabel: nil),
                path
            )
        }

        // Missing repository:read scope or revoked host is never routed to.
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

        // Foreign-runtime and unavailable repository bindings are excluded.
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

        // Nested workspaces on the same host pick the longest root deterministically.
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
    func testPinnedBrowseModelDelegatesCrossHostPinnedLookupToRoot() async throws {
        let storage = MemoryStorage()
        storage.set(HostsModel.catalogKey, try encoded(HostCatalog(hosts: [
            SavedHost(id: "lightning", label: "Lightning"),
            SavedHost(id: "sls", label: "SLS"),
        ], active: "lightning")))
        let hosts = HostsModel(storage: storage, cache: nil, deviceLabel: "Test phone") { saved, store in
            CoreHost(core: ChatCore(saved), store: store, transport: NullTransport(), storage: HostScopedStorage(base: storage, hostID: saved.id))
        }
        let root = BrowseModel(hosts: hosts)
        hosts.foreground(true)
        hosts.network(NetworkState(available: true, id: "net-1"))
        hosts.begin()
        try await waitUntil("both devices ready", timeout: 10) {
            hosts.rows.count == 2 && hosts.rows.allSatisfy { $0.view?.phase == "ready" }
        }
        let pinnedLightning = root.pinned("lightning")
        let pinnedSLSFromRoot = root.pinned("sls")
        let pinnedSLSFromLightning = pinnedLightning.pinned("sls")
        XCTAssertTrue(pinnedSLSFromRoot === pinnedSLSFromLightning, "Pinned companion browse model must share the root's live SLS child")
        XCTAssertEqual(deviceSlices(pinnedLightning).map(\.id), ["lightning", "sls"])
        await hosts.close()
    }
}
