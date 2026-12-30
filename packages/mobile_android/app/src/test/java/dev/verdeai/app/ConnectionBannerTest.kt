package dev.verdeai.app

import dev.verdeai.core.*
import org.junit.Assert.*
import org.junit.Test

/** Connection status on Home, the transcript and the title line follows the core's notice. */
class ConnectionBannerTest {
    private val saved = SavedHost("primary", "Desk")

    private fun view(phase: String, connection: String, notice: Boolean, lifecycle: Lifecycle = Lifecycle.foreground,
        sync: String = "stale", error: LocalError? = null) =
        HostView("primary", "Desk", null, null, null, phase, lifecycle, "paired", sync, emptyList(), emptyList(), null, null,
            false, error, connection, notice)

    private fun browse(view: HostView, network: Boolean = true, saved: Long? = null) =
        BrowseState(hostId = "primary", row = HostRow(this.saved, view), networkAvailable = network, savedAtMs = saved)

    @Test fun aQuickResumeShowsNothingAndKeepsTheConnectedLabel() {
        // Held through the background: still ready.
        val held = view("ready", "ready", false, Lifecycle.background)
        assertNull(browseBanner(browse(held), 0))
        assertEquals("Connected", hostStatus(HostRow(saved, held)))
        // Reconnecting, but inside the core's ~2 s quiet window.
        val resuming = view("connecting", "resuming", false)
        assertNull(browseBanner(browse(resuming), 0))
        assertNull(transcriptBanner(TranscriptState("w", "t", browse(resuming)), 0))
        assertEquals("Connected", hostStatus(HostRow(saved, resuming)))
        // A transient retry error is not shown before the notice either.
        val retrying = view("reconnecting", "resuming", false,
            error = LocalError(domain = "auth", code = "network_unavailable", message = "", retryable = true))
        assertNull(browseBanner(browse(retrying), 0))
    }

    @Test fun aNoticedReconnectIsOneSlimNonErrorLine() {
        val resuming = view("handshaking", "resuming", true)
        val banner = browseBanner(browse(resuming, saved = 0), 60_000)!!
        assertTrue(banner.slim)
        assertFalse(banner.error)
        assertFalse(banner.busy)
        assertEquals("Reconnecting…", banner.text)
        assertEquals("Reconnecting", hostStatus(HostRow(saved, resuming)))
        // The transcript shows the same slim line.
        val state = TranscriptState("w", "t", browse(resuming))
        assertTrue(transcriptBanner(state, 0)!!.slim)
    }

    @Test fun aDelayedOrUnsavedReplyIsNotAChatThatCouldNotLoad() {
        for (code in listOf("turn_updates_delayed", "reply_save_failed")) {
            val thread = ChatThreadView(
                thread = ThreadSummary("w", "t", "T", "codex", null, "", true, false, null, "idle", "Today"),
                rows = emptyList(), page = ChatPage(false, null, false), turn = null, approval = null, usage = null, stale = false,
                error = LocalError(domain = "chat", code = code, message = "What happened."))
            val banner = transcriptBanner(TranscriptState("w", "t", browse(view("ready", "ready", false)), thread), 0)!!
            assertEquals("What happened.", banner.text)
            assertEquals(BannerAction.Retry, banner.action)
            assertTrue(banner.error)
        }
    }

    @Test fun lastingLossOfflineAndFailuresAreRed() {
        val lasting = browseBanner(browse(view("reconnecting", "reconnecting", true)), 0)!!
        assertTrue(lasting.error && !lasting.slim)
        assertEquals(BannerAction.Retry, lasting.action)
        assertTrue(lasting.text.startsWith("Can't reach Desk"))
        assertEquals("Unreachable — is Tailscale on?", hostStatus(HostRow(saved, view("reconnecting", "reconnecting", true))))

        val offline = browseBanner(browse(view("disabled", "offline", true), network = false), 0)!!
        assertTrue(offline.error)
        assertTrue(offline.text.startsWith("You're offline."))
        assertEquals("Offline", hostStatus(HostRow(saved, view("disabled", "offline", true))))

        // A failure the core will not retry is shown at once (the core raises the notice immediately).
        val failed = browseBanner(browse(view("failed", "failed", true,
            error = LocalError(domain = "auth", code = "tls_rejected", message = "", retryable = false))), 0)!!
        assertTrue(failed.error)

        // Offline before the notice is still quiet: Android can report a brief network loss on unlock.
        assertNull(browseBanner(browse(view("disabled", "offline", false), network = false), 0))
    }

    @Test fun userActionBannersAndSyncErrorsDoNotWaitForTheNotice() {
        val repair = view("failed", "failed", true).copy(auth_state = "repair_required")
        assertEquals(BannerAction.Hosts, browseBanner(browse(repair), 0)!!.action)
        val stateWithError = browse(view("ready", "ready", false)).copy(
            home = HomeView(emptyList(), loading = false, stale = false, incomplete_scopes = emptyList(),
                error = LocalError(domain = "rpc", code = "invalid_sync_response", message = "")))
        assertTrue(browseBanner(stateWithError, 0)!!.error)
    }

    @Test fun aFreshStartWithoutDataSaysConnectingNotConnected() {
        assertEquals("Connecting", hostStatus(HostRow(saved, view("connecting", "resuming", false, sync = "empty"))))
    }

    @Test fun pairingErrorsNeverEchoPeerMessages() {
        assertFalse(pairingError(LocalError(code = "unknown", message = "untrusted fixture")).contains("untrusted fixture"))
    }

    @Test fun fatalHostAndStalledThreadExposeRetryActionInsteadOfDeadEnd() {
        val fatalBrowse = BrowseState(hostId = "primary", row = HostRow(saved, null, fatal = true), fatal = true)
        val bBanner = browseBanner(fatalBrowse, 0)!!
        assertTrue(bBanner.error)
        assertEquals(BannerAction.Retry, bBanner.action)
        assertFalse(bBanner.text.contains("reopen verde", ignoreCase = true))
        assertEquals("Connection unavailable — tap Retry", hostStatus(HostRow(saved, null, fatal = true)))

        val fatalTranscript = TranscriptState("w", "t", fatalBrowse, fatal = true)
        val tBanner = transcriptBanner(fatalTranscript, 0)!!
        assertTrue(tBanner.error)
        assertEquals(BannerAction.Retry, tBanner.action)
        assertEquals(TranscriptPlaceholder.Offline, transcriptPlaceholder(fatalTranscript))

        // When thread has not loaded yet, workspace sync failure must surface as Error + Retry instead of infinite Loading.
        val syncErrBrowse = browse(view("ready", "ready", false)).copy(
            workspaces = WorkspacesView(emptyList(), loading = false, stale = false,
                error = LocalError(domain = "rpc", code = "timeout", message = "Timed out"),
                history = HistoryView("", emptyList(), null, false, null))
        )
        val stalledState = TranscriptState("w", "t", syncErrBrowse, thread = null, composer = null)
        assertEquals(TranscriptPlaceholder.Error, transcriptPlaceholder(stalledState))
        val stalledBanner = transcriptBanner(stalledState, 0)!!
        assertTrue(stalledBanner.error)
        assertEquals(BannerAction.Retry, stalledBanner.action)
    }
}
