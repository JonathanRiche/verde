import XCTest
@testable import VerdeApp

/// Connection status on Home, the transcript and the host line follows the core's notice
/// (mirrors Android's ConnectionBannerTest).
@MainActor
final class ConnectionBannerTests: XCTestCase {
    private let saved = SavedHost(id: "primary", label: "Desk")

    private func view(_ phase: String, _ connection: String, notice: Bool, lifecycle: Lifecycle = .foreground,
                      sync: String = "stale", error: LocalError? = nil) -> HostView {
        var view = hostView("primary", "Desk", phase: phase, lifecycle: lifecycle, sync: sync)
        view.connection = connection
        view.connection_notice = notice
        view.error = error
        return view
    }

    private func browse(_ view: HostView, network: Bool = true, saved savedAt: Int64? = nil) -> BrowseState {
        BrowseState(hostID: "primary", row: HostRow(saved: saved, view: view), savedAtMs: savedAt, networkAvailable: network)
    }

    private func status(_ view: HostView) -> String { hostStatus(HostRow(saved: saved, view: view)) }

    func testAQuickResumeShowsNothingAndKeepsTheConnectedLabel() {
        // Held through the background: still ready.
        let held = view("ready", "ready", notice: false, lifecycle: .background)
        XCTAssertNil(browseBanner(browse(held), 0))
        XCTAssertEqual(status(held), "Connected")
        // Reconnecting, but inside the core's ~2 s quiet window.
        let resuming = view("connecting", "resuming", notice: false)
        XCTAssertNil(browseBanner(browse(resuming), 0))
        XCTAssertNil(transcriptBanner(TranscriptState(browse: browse(resuming)), 0))
        XCTAssertEqual(status(resuming), "Connected")
        // A transient retry error is not shown before the notice either.
        let retrying = view("reconnecting", "resuming", notice: false,
                            error: LocalError(domain: "auth", code: "network_unavailable", message: "", retryable: true))
        XCTAssertNil(browseBanner(browse(retrying), 0))
    }

    func testANoticedReconnectIsOneSlimNonErrorLine() throws {
        let resuming = view("handshaking", "resuming", notice: true)
        let banner = try XCTUnwrap(browseBanner(browse(resuming, saved: 0), 60_000))
        XCTAssertTrue(banner.slim)
        XCTAssertFalse(banner.error)
        XCTAssertFalse(banner.busy)
        XCTAssertEqual(banner.text, "Reconnecting…")
        XCTAssertEqual(status(resuming), "Reconnecting")
        // The transcript shows the same slim line.
        XCTAssertEqual(transcriptBanner(TranscriptState(browse: browse(resuming)), 0)?.slim, true)
    }

    func testAThreadErrorWinsOverTheSlimLine() throws {
        var state = TranscriptState(browse: browse(view("handshaking", "resuming", notice: true)))
        state.thread = ChatThreadView(thread: ThreadSummary(workspace_id: "w", thread_id: "t", title: "T", provider: "codex", model: nil, cwd: "",
                                                            open: true, archived: false, last_activity_at_ms: nil, status: "idle", history_bucket: "Today"),
                                      rows: [], page: ChatPage(has_older: false, cursor: nil, loading: false), turn: nil, approval: nil, usage: nil,
                                      stale: false, error: LocalError(domain: "rpc", code: "thread_unavailable", message: "Gone."))
        let banner = try XCTUnwrap(transcriptBanner(state, 0))
        XCTAssertFalse(banner.slim)
        XCTAssertTrue(banner.error)
        XCTAssertEqual(banner.action, .retry)
    }

    func testDelayedOrUnsavedReplyIsNotAChatThatCouldNotLoad() {
        for code in ["turn_updates_delayed", "reply_save_failed"] {
            var state = TranscriptState(browse: browse(view("ready", "ready", notice: false)))
            state.thread = ChatThreadView(thread: ThreadSummary(workspace_id: "w", thread_id: "t", title: "T", provider: "codex", model: nil, cwd: "",
                                                                open: true, archived: false, last_activity_at_ms: nil, status: "idle", history_bucket: "Today"),
                                          rows: [], page: ChatPage(has_older: false, cursor: nil, loading: false), turn: nil, approval: nil, usage: nil,
                                          stale: false, error: LocalError(domain: "chat", code: code, message: "What happened."))
            XCTAssertEqual(transcriptBanner(state, 0), Banner(text: "What happened.", action: .retry, error: true))
        }
    }

    func testLastingLossOfflineAndFailuresAreRed() throws {
        let lostView = view("reconnecting", "reconnecting", notice: true)
        let lasting = try XCTUnwrap(browseBanner(browse(lostView), 0))
        XCTAssertTrue(lasting.error && !lasting.slim)
        XCTAssertEqual(lasting.action, .retry)
        XCTAssertTrue(lasting.text.hasPrefix("Can't reach Desk"))
        XCTAssertEqual(status(lostView), "Unreachable — is Tailscale on?")

        let offlineView = view("disabled", "offline", notice: true)
        let offline = try XCTUnwrap(browseBanner(browse(offlineView, network: false), 0))
        XCTAssertTrue(offline.error)
        XCTAssertTrue(offline.text.hasPrefix("You're offline."))
        XCTAssertEqual(status(offlineView), "Offline")

        // A failure the core will not retry is shown at once (the core raises the notice immediately).
        let failed = browseBanner(browse(view("failed", "failed", notice: true,
            error: LocalError(domain: "auth", code: "tls_rejected", message: "", retryable: false))), 0)
        XCTAssertEqual(failed?.error, true)

        // Offline before the notice is still quiet (a brief network loss on unlock).
        XCTAssertNil(browseBanner(browse(view("disabled", "offline", notice: false), network: false), 0))
    }

    func testUserActionBannersAndSyncErrorsDoNotWaitForTheNotice() throws {
        var repair = view("failed", "failed", notice: true)
        repair.auth_state = "repair_required"
        XCTAssertEqual(browseBanner(browse(repair), 0)?.action, .hosts)
        var withError = browse(view("ready", "ready", notice: false))
        withError.home = HomeView(items: [], loading: false, stale: false, incomplete_scopes: [],
                                  error: LocalError(domain: "rpc", code: "invalid_sync_response", message: ""))
        XCTAssertEqual(browseBanner(withError, 0)?.error, true)
    }

    func testLoadingShowsNoBusyCard() {
        var loading = view("connecting", "resuming", notice: false)
        loading.auth_state = "loading"
        XCTAssertNil(browseBanner(browse(loading, saved: 0), 60_000))
        var none = BrowseState(hostID: "primary")
        none.savedAtMs = 0
        XCTAssertNil(browseBanner(none, 60_000))
    }

    func testAFreshStartWithoutDataSaysConnectingNotConnected() {
        XCTAssertEqual(status(view("connecting", "resuming", notice: false, sync: "empty")), "Connecting")
    }

    func testFatalHostAndStalledThreadExposeRetryActionAndAccurateComposerPlaceholder() throws {
        let fatalRow = HostRow(saved: saved, view: nil, operation: nil, busy: false, fatal: true)
        let fatalBrowse = BrowseState(hostID: "primary", row: fatalRow, fatal: true)
        let bBanner = try XCTUnwrap(browseBanner(fatalBrowse, 0))
        XCTAssertTrue(bBanner.error)
        XCTAssertEqual(bBanner.action, .retry)
        XCTAssertFalse(bBanner.text.localizedCaseInsensitiveContains("reopen verde"))
        XCTAssertEqual(hostStatus(fatalRow), "Connection unavailable — tap Retry")

        let fatalTranscript = TranscriptState(browse: fatalBrowse, fatal: true)
        let tBanner = try XCTUnwrap(transcriptBanner(fatalTranscript, 0))
        XCTAssertTrue(tBanner.error)
        XCTAssertEqual(tBanner.action, .retry)
        XCTAssertEqual(transcriptPlaceholder(fatalTranscript), .offline)
        XCTAssertEqual(composerFieldPlaceholder(view: nil, state: fatalTranscript, followup: nil), "Offline — reconnect to send.")

        // When thread has not loaded yet, workspace sync failure must surface as Error + Retry instead of infinite Loading.
        var syncErrBrowse = browse(view("ready", "ready", notice: false))
        syncErrBrowse.workspaces = WorkspacesView(
            items: [], loading: false, stale: false,
            error: LocalError(domain: "rpc", code: "timeout", message: "Timed out"),
            history: HistoryView(query: "", items: [], next_cursor: nil, loading: false, error: nil)
        )
        let stalledState = TranscriptState(browse: syncErrBrowse, thread: nil, composer: nil)
        XCTAssertEqual(transcriptPlaceholder(stalledState), .error)
        let stalledBanner = try XCTUnwrap(transcriptBanner(stalledState, 0))
        XCTAssertTrue(stalledBanner.error)
        XCTAssertEqual(stalledBanner.action, .retry)
        XCTAssertEqual(composerFieldPlaceholder(view: nil, state: stalledState, followup: nil), "Couldn't load composer — retry above.")
    }
}
