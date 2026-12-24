package dev.verdeai.app

import android.app.job.JobParameters
import android.net.Uri
import android.os.Looper
import androidx.compose.material3.MaterialTheme
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.semantics.SemanticsProperties
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.lifecycle.ViewModel
import androidx.lifecycle.ViewModelProvider
import androidx.lifecycle.ViewModelStore
import dev.verdeai.core.*
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.launch
import kotlinx.serialization.decodeFromString
import kotlinx.serialization.encodeToString
import org.junit.After
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.IOException
import java.io.OutputStream
import java.nio.file.Files
import java.time.Duration
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.atomic.AtomicInteger

/**
 * The app's side of resumable downloads over a scripted core: what survives the screen, the activity and
 * the process, where the finished file goes, and when a background job may be asked for. The transfer
 * itself is covered with the real core in DownloadsJniTest.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], qualifiers = "w411dp-h900dp")
class DownloadCenterTest {
    @get:Rule val compose = createComposeRule()
    private val root: File = Files.createTempDirectory("downloads").toFile()
    private val models = CopyOnWriteArrayList<ViewModelStore>()
    private val scopes = CopyOnWriteArrayList<CoroutineScope>()
    private val secure = MemoryStore()
    private val targets = Targets()
    private val taps = AtomicInteger()
    private val ended = CopyOnWriteArrayList<FileDownload>()
    private val shown = CopyOnWriteArrayList<Boolean>()
    private val destination = Uri.parse("content://picked/1")

    @After fun cleanup() {
        compose.runOnUiThread { models.forEach { it.clear() }; scopes.forEach { it.cancel() } }
        pump()
        root.deleteRecursively()
    }

    private fun pump() = shadowOf(Looper.getMainLooper()).idleFor(Duration.ofMillis(20))
    private fun await(condition: () -> Boolean) = compose.waitUntil(5000) { pump(); condition() }

    private class MemoryStore : SecureStore {
        val values = ConcurrentHashMap<String, String>()
        override suspend fun get(key: String) = values[key]
        override suspend fun put(key: String, value: String) { values[key] = value }
        override suspend fun delete(key: String) { values.remove(key) }
    }

    private class Targets : DownloadTargets {
        val written = ConcurrentHashMap<Uri, ByteArrayOutputStream>()
        val kept = CopyOnWriteArrayList<Uri>()
        val deleted = CopyOnWriteArrayList<Uri>()
        val refuse = ConcurrentHashMap.newKeySet<Uri>()
        override fun keep(uri: Uri) { kept += uri }
        override fun open(uri: Uri): OutputStream { if (uri in refuse) throw IOException("fixture"); return ByteArrayOutputStream().also { written[uri] = it } }
        override fun release(uri: Uri) { kept -= uri }
        override fun delete(uri: Uri) { deleted += uri }
    }

    /** Accepts every intent and shows whatever the test put into [items]. */
    private class ScriptedCore(private val saved: SavedHost) : CoreBridge {
        val events = CopyOnWriteArrayList<Event>()
        @Volatile var items = emptyList<Download>()
        private val operations = ConcurrentHashMap<String, Operation>()
        private var seq = 0
        private val row = HostView(saved.id, saved.label, "https://${saved.id}.example", "rt", null, "ready", Lifecycle.foreground, "paired", "ready",
            emptyList(), listOf("repository:read"), null, null, false, null)
        override fun create(config: ByteArray) = 1L
        override fun handle(host: Long, event: ByteArray): ByteArray {
            val decoded = CoreJson.decodeFromString<Event>(event.decodeToString())
            events += decoded
            val intent = when (decoded) {
                is EventDownloadStart -> decoded.intent_id
                is EventDownloadRetry -> decoded.intent_id
                is EventDownloadCancel -> decoded.intent_id
                is EventDownloadDismiss -> decoded.intent_id
                else -> null
            }
            if (intent != null) operations[intent] = Operation(intent, "succeeded", null)
            return CoreJson.encodeToString(EffectBatch(1, "1", listOf<Effect>(EffectStateChanged("s${seq++}", "1", "1", listOf("hosts", "operations", "downloads"))))).encodeToByteArray()
        }
        override fun query(host: Long, selector: String): ByteArray = when (selector) {
            "hosts" -> CoreJson.encodeToString(HostsQuery(1, "1", HostsView(listOf(row), emptyList()), null))
            "operations" -> CoreJson.encodeToString(OperationsQuery(1, "1", OperationsView(operations.values.toList()), null))
            "downloads" -> CoreJson.encodeToString(DownloadsQuery(1, "1", DownloadsView(items), null))
            else -> """{"api_version":1,"revision":"1","selector":"$selector","data":null,"error":null}"""
        }.encodeToByteArray()
        override fun free(host: Long) = Unit
    }

    /** One process: its own center over the same disk, with verde open. */
    private inner class Process(stopped: Boolean = false, open: Boolean = true) {
        lateinit var center: DownloadCenter
        lateinit var hosts: HostsModel
        lateinit var core: ScriptedCore
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate).also { scopes += it }
        init {
            secure.values[HostsModel.CATALOG_KEY] = CoreJson.encodeToString(HostCatalog(listOf(SavedHost("alpha", "Studio")), "alpha"))
            compose.runOnUiThread {
                center = DownloadCenter(DownloadStore(root), targets, scope, userStopped = { stopped }, tapped = { taps.incrementAndGet() }, ended = { download, watched -> ended += download; shown += watched })
                if (open) open()
            }
        }
        fun open() {
            hosts = ViewModelProvider(ViewModelStore().also { models += it }, object : ViewModelProvider.Factory {
                @Suppress("UNCHECKED_CAST")
                override fun <T : ViewModel> create(modelClass: Class<T>): T = HostsModel(secure) { saved ->
                    core = ScriptedCore(saved)
                    CoreHost.create(dev.verdeai.core.Config(1, saved.id, saved.label, null, null, 1, "", 0uL), EffectExecutor(secure, saved.id), core)
                } as T
            })[HostsModel::class.java]
            center.attach(hosts)
        }
        fun start(path: String = "/w/app.apk", to: Uri = destination): String {
            val before = center.items.value.keys
            compose.runOnUiThread { center.start("alpha", path, path.substringAfterLast('/'), to) }
            await { ::core.isInitialized && core.events.any { it is EventDownloadStart && it.download_id !in before } }
            return core.events.filterIsInstance<EventDownloadStart>().last().download_id
        }
        fun show(vararg downloads: Download) {
            core.items = downloads.toList()
            compose.runOnUiThread { scope.launch { hosts.currentCoreOrNull("alpha")!!.send { n, w -> EventForeground(now_ms = n, wall_time_ms = w) } } }
        }
        fun item(id: String) = center.items.value[id]
        /** What the executor leaves on disk after some bytes. */
        fun partial(id: String, bytes: ByteArray, total: Long = bytes.size.toLong()) {
            val writer = center.files("alpha").open(id, 0, total, "\"v1\"")
            writer.write(bytes, bytes.size); writer.close()
        }
        /** Ends like a killed process: nothing is told to anyone. */
        fun kill() = compose.runOnUiThread { scope.cancel() }
    }

    private fun download(id: String, state: DownloadState, received: Long, total: Long? = 100, error: LocalError? = null, resume: Boolean = false, path: String = "/w/app.apk") =
        Download(download_id = id, path = path, state = state, received = received, total = total, transport = DownloadTransport.app, can_resume = resume, error = error)

    @Test fun aFinishedDownloadIsCopiedToThePickedPlaceWithoutItsScreen() {
        val app = Process()
        val id = app.start("/w/Guide.docx")
        assertEquals("/w/Guide.docx", app.core.events.filterIsInstance<EventDownloadStart>().single().path)
        assertEquals(1, taps.get())
        assertEquals(listOf(destination), targets.kept)
        app.show(download(id, DownloadState.downloading, 40, path = "/w/Guide.docx"))
        await { app.item(id)?.phase == DownloadPhase.Downloading }
        assertEquals(0.4f, app.item(id)!!.fraction!!, 0.001f)
        assertTrue(app.center.active.value && app.center.pausesInBackground)
        app.center.setBackground(true)
        assertFalse(app.center.pausesInBackground)
        app.center.setBackground(false)
        app.partial(id, "original".toByteArray())
        app.show(download(id, DownloadState.finished, 8, 8, path = "/w/Guide.docx"))
        await { targets.written[destination]?.size() == 8 && app.item(id) == null }
        assertEquals("original", targets.written[destination].toString())
        await { app.core.events.any { it is EventDownloadDismiss && it.download_id == id } }
        assertEquals(DownloadPhase.Saved, ended.single().phase)
        assertEquals(listOf(false), shown)
        await { File(root, "alpha").listFiles().orEmpty().isEmpty() && targets.kept.isEmpty() }
        assertTrue(targets.deleted.isEmpty())
        // Nothing the app does by itself asks for a job.
        assertEquals(1, taps.get())
    }

    @Test fun anOpenScreenKeepsTheResultUntilItWasShown() {
        val app = Process()
        val watch = compose.runOnUiThread<kotlinx.coroutines.Job> { app.scope.launch { app.center.watch("alpha", "/w/app.apk") } }
        val id = app.start()
        app.partial(id, "bytes".toByteArray())
        app.show(download(id, DownloadState.finished, 5, 5))
        await { app.item(id)?.phase == DownloadPhase.Saved }
        // Still announced, so a notification can tell when verde itself is in the background.
        assertEquals(listOf(true), shown)
        compose.runOnUiThread { app.center.shown(id); watch.cancel() }
        assertNull(app.item(id))
    }

    @Test fun anUnwritablePlaceKeepsTheFileUntilAnotherOneIsChosen() {
        val app = Process()
        targets.refuse += destination
        val id = app.start()
        app.partial(id, "bytes".toByteArray())
        app.show(download(id, DownloadState.finished, 5, 5))
        await { app.item(id)?.phase == DownloadPhase.SaveFailed }
        assertEquals(5, app.center.files("alpha").file(id).length())
        val other = Uri.parse("content://picked/2")
        compose.runOnUiThread { app.center.saveTo(id, other) }
        await { targets.written[other]?.toString() == "bytes" && !app.center.files("alpha").file(id).exists() }
        // The empty document made in the first place goes.
        assertEquals(listOf(destination), targets.deleted)
    }

    @Test fun aLostProcessContinuesByItselfButAStoppedOneWaitsForRetry() {
        val first = Process()
        val id = first.start()
        first.partial(id, ByteArray(40), 100)
        first.kill()

        // Killed by the system: it goes on when verde is opened, without asking for a job.
        val second = Process()
        await { second.item(id) != null && second.core.events.any { it is EventDownloadStart } }
        val again = second.core.events.filterIsInstance<EventDownloadStart>().single()
        assertEquals(id, again.download_id)
        assertEquals(DownloadResume(received = 40, total = 100, validator = "\"v1\""), again.resume)
        assertEquals(1, taps.get())
        second.kill()

        // Stopped by the user: shown as stopped, and nothing runs.
        val third = Process(stopped = true)
        await { third.item(id)?.phase == DownloadPhase.Failed }
        pump()
        val shown = third.item(id)!!
        assertEquals(40L, shown.received)
        assertEquals(100L, shown.total)
        assertTrue(shown.retryable && shown.canResume)
        assertFalse(third.center.active.value)
        assertTrue(third.core.events.none { it is EventDownloadStart })
        assertTrue(ended.isEmpty())
        third.kill()

        // Still so after another start, whatever ended the last one.
        val fourth = Process()
        await { fourth.item(id)?.phase == DownloadPhase.Failed }
        compose.runOnUiThread { fourth.center.retry(id) }
        await { fourth.core.events.any { it is EventDownloadStart } }
        assertEquals(40L, fourth.core.events.filterIsInstance<EventDownloadStart>().single().resume?.received)
        assertEquals(2, taps.get())
        fourth.kill()
        val fifth = Process()
        await { fifth.core.events.any { it is EventDownloadStart } }
    }

    @Test fun retryOfOneDownloadLeavesAnotherAlone() {
        val first = Process()
        val stopped = first.start("/w/a.apk")
        first.partial(stopped, ByteArray(10), 100)
        first.kill()
        val app = Process(stopped = true)
        await { app.item(stopped)?.phase == DownloadPhase.Failed }
        val running = app.start("/w/b.apk", Uri.parse("content://picked/b"))
        app.show(download(running, DownloadState.downloading, 50, path = "/w/b.apk"))
        await { app.item(running)?.phase == DownloadPhase.Downloading }
        compose.runOnUiThread { app.center.retry(stopped) }
        await { app.core.events.any { it is EventDownloadStart && it.download_id == stopped } }
        assertEquals(1, app.core.events.count { it is EventDownloadStart && it.download_id == running })
    }

    @Test fun aFailureGoesBackToTheCoreOnRetryAndCancelRemovesEveryTrace() {
        val app = Process()
        val id = app.start()
        app.partial(id, ByteArray(30), 100)
        app.show(download(id, DownloadState.failed, 30, error = LocalError("file", "timeout", "The host stopped sending data.", retryable = true), resume = true))
        await { app.item(id)?.phase == DownloadPhase.Failed }
        assertEquals("The host stopped sending data.", ended.single().message)
        compose.runOnUiThread { app.center.retry(id) }
        await { app.core.events.any { it is EventDownloadRetry && it.download_id == id } }
        compose.runOnUiThread { app.center.cancel(id) }
        await { app.core.events.any { it is EventDownloadCancel } && File(root, "alpha").listFiles().orEmpty().isEmpty() && targets.deleted == listOf(destination) }
        assertNull(app.item(id))
    }

    @Test fun startupRemovesOnlyWhatNoResumableDownloadNeeds() {
        val now = System.currentTimeMillis()
        val dir = File(root, "alpha").apply { mkdirs() }
        fun record(id: String) = File(dir, "$id.json").writeText(CoreJson.encodeToString(DownloadRecord(id, "/w/$id", id, "content://picked/$id")))
        record("fresh"); File(dir, "fresh.part").writeBytes(ByteArray(3)); File(dir, "fresh.version").writeText("{}")
        record("old"); File(dir, "old.part").writeBytes(ByteArray(3))
        dir.listFiles()!!.filter { it.name.startsWith("old.") }.forEach { it.setLastModified(now - DownloadStore.KEEP_MS - 60_000) }
        // Started long ago, but bytes arrived yesterday.
        record("slow"); File(dir, "slow.json").setLastModified(now - DownloadStore.KEEP_MS - 60_000); File(dir, "slow.part").writeBytes(ByteArray(3))
        File(dir, "orphan.part").writeBytes(ByteArray(3))
        File(dir, "broken.json").writeText("nonsense"); File(dir, "broken.part").writeBytes(ByteArray(3))
        val expired = ArrayList<String>()
        val restored = DownloadStore(root).restore(now) { expired += it.id }
        assertEquals(setOf("fresh", "slow"), restored["alpha"]!!.map { it.id }.toSet())
        assertEquals(listOf("old"), expired)
        assertEquals(setOf("fresh.json", "fresh.part", "fresh.version", "slow.json", "slow.part"), dir.list()!!.toSet())
    }

    @Test fun aClosedAppPausesAndTheNextOneContinues() {
        val app = Process()
        val id = app.start()
        app.show(download(id, DownloadState.downloading, 50))
        await { app.item(id)?.phase == DownloadPhase.Downloading }
        // Swiped away while the process lives on: the connections are gone.
        compose.runOnUiThread { app.center.detach(app.hosts) }
        assertFalse(app.center.attached)
        assertEquals(DownloadWaiting.app, app.item(id)!!.waitingFor)
        app.partial(id, ByteArray(50), 100)
        compose.runOnUiThread { app.open() }
        await { app.core.events.any { it is EventDownloadStart && it.resume?.received == 50L } }
    }

    @Test fun theJobIsUserInitiatedAndNeverRunsAgainAgainstTheUser() {
        val context = androidx.test.core.app.ApplicationProvider.getApplicationContext<android.content.Context>()
        val info = DownloadJobs.info(context)
        assertTrue(info.isUserInitiated)
        assertNotNull(info.requiredNetwork)
        assertFalse(info.isPersisted)
        assertTrue(DownloadJobService.again(JobParameters.STOP_REASON_CONSTRAINT_CONNECTIVITY, active = true))
        assertFalse(DownloadJobService.again(JobParameters.STOP_REASON_CONSTRAINT_CONNECTIVITY, active = false))
        assertFalse(DownloadJobService.again(JobParameters.STOP_REASON_USER, active = true))
        assertFalse(DownloadJobService.again(JobParameters.STOP_REASON_CANCELLED_BY_APP, active = true))
    }

    @Test fun hostsStayConnectedWhileTheJobRuns() {
        val base = object : AppSignals {
            override val foreground = MutableStateFlow(true)
            override val network = MutableStateFlow(NetworkState(true, "1"))
        }
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Unconfined).also { scopes += it }
        val job = MutableStateFlow(false)
        val signals = CallAwareSignals(base, scope, job)
        job.value = true
        base.foreground.value = false
        assertTrue(signals.foreground.value)
        job.value = false
        assertFalse(signals.foreground.value)
    }

    @Test fun theBannerSaysHowFarItIsAndWhyItStopped() {
        var shown by mutableStateOf(FileDownload("d", "alpha", "/w/app.apk", "app.apk", DownloadPhase.Downloading, 12L shl 20, 94L shl 20))
        var alone by mutableStateOf(false)
        val clicks = CopyOnWriteArrayList<String>()
        compose.setContent { MaterialTheme { DownloadBanner(shown, alone, { clicks += "retry" }, { clicks += "choose" }, { clicks += "cancel" }) } }
        compose.onNodeWithText("12%", substring = true).assertIsDisplayed()
        val bar = compose.onNodeWithTag(FILE_DOWNLOAD_PROGRESS_TAG).fetchSemanticsNode().config
        assertEquals("Download progress", bar[SemanticsProperties.ContentDescription].single())
        assertTrue(bar[SemanticsProperties.StateDescription].contains("12%"))
        assertEquals(12f / 94f, bar[SemanticsProperties.ProgressBarRangeInfo].current, 0.001f)
        compose.onNodeWithText("Keep verde open", substring = true).assertDoesNotExist()
        alone = true
        compose.onNodeWithText("Keep verde open", substring = true).assertIsDisplayed()
        compose.onNodeWithText("Cancel").performClick()
        shown = shown.copy(phase = DownloadPhase.Reconnecting, waitingFor = DownloadWaiting.network)
        compose.onNodeWithText("Waiting for a network connection", substring = true).assertIsDisplayed()
        shown = shown.copy(phase = DownloadPhase.Failed, waitingFor = null, message = "The host stopped sending data.", retryable = true, canResume = true)
        compose.onNodeWithText("The host stopped sending data.").assertIsDisplayed()
        compose.onNodeWithText("Retry continues from there.", substring = true).assertIsDisplayed()
        compose.onNodeWithText("Retry").performClick()
        shown = shown.copy(phase = DownloadPhase.SaveFailed, message = "Choose another place.")
        compose.onNodeWithText("Choose").performClick()
        assertEquals(listOf("cancel", "retry", "choose"), clicks)
    }
}
