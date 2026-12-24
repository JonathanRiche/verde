package dev.verdeai.app

import android.app.ApplicationExitInfo
import android.app.job.JobParameters
import android.net.Uri
import android.os.Looper
import androidx.compose.material3.MaterialTheme
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.semantics.SemanticsProperties
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.lifecycle.LifecycleOwner
import androidx.lifecycle.LifecycleRegistry
import androidx.lifecycle.ViewModel
import androidx.lifecycle.ViewModelProvider
import androidx.lifecycle.ViewModelStore
import androidx.lifecycle.compose.LocalLifecycleOwner
import dev.verdeai.core.*
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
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
import org.robolectric.shadows.ShadowToast
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.IOException
import java.io.OutputStream
import java.nio.file.Files
import java.time.Duration
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import kotlin.coroutines.CoroutineContext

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
    /** Runs the center's disk work, or holds it back to change the order in which it finishes. */
    private val disk = object : CoroutineDispatcher() {
        private val waiting = ArrayDeque<Runnable>()
        @Volatile var held = false
        override fun dispatch(context: CoroutineContext, block: Runnable) {
            synchronized(waiting) { if (held) { waiting.addLast(block); return } }
            Dispatchers.IO.dispatch(context, block)
        }
        val count get() = synchronized(waiting) { waiting.size }
        /** The newest first, one after the other. */
        fun releaseBackwards() { while (true) (synchronized(waiting) { waiting.removeLastOrNull() ?: run { held = false; null } } ?: return).run() }
    }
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
        /** What a document holds that the user had before; null: its provider doesn't say. */
        val existing = HashMap<Uri, Long?>()
        /** Accepts this many bytes, then fails like a full phone. */
        @Volatile var space = Int.MAX_VALUE
        /** Says so only when asked, as shared storage does. */
        @Volatile var late = false
        /** Called with every chunk. */
        @Volatile var writing: () -> Unit = {}
        override fun keep(uri: Uri) { kept += uri }
        override fun open(uri: Uri): OutputStream { if (uri in refuse) throw IOException("fixture"); return object : ByteArrayOutputStream() {
            override fun write(b: ByteArray, off: Int, len: Int) {
                writing()
                if (!late && size() + len > space) { super.write(b, off, space - size()); throw full() }
                super.write(b, off, len)
            }
        }.also { written[uri] = it } }
        private fun full() = IOException("write failed", android.system.ErrnoException("write", android.system.OsConstants.ENOSPC))
        override fun sync(output: OutputStream) { if (late && (output as ByteArrayOutputStream).size() > space) throw full() }
        override fun size(uri: Uri): Long? = written[uri]?.size()?.toLong() ?: if (uri in existing) existing[uri] else 0
        override fun release(uri: Uri) { kept -= uri }
        override fun delete(uri: Uri) { deleted += uri }
    }

    /** Accepts every intent and shows whatever the test put into [items]. */
    private class ScriptedCore(private val saved: SavedHost) : CoreBridge {
        val events = CopyOnWriteArrayList<Event>()
        @Volatile var items = emptyList<Download>()
        @Volatile var auth = "paired"
        /** What it answers to Cancel and Dismiss, as for a download it doesn't know. */
        @Volatile var unknown = false
        private val operations = ConcurrentHashMap<String, Operation>()
        private var seq = 0
        private val row get() = HostView(saved.id, saved.label, "https://${saved.id}.example", "rt", null, "ready", Lifecycle.foreground, auth, "ready",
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
            val refused = unknown && (decoded is EventDownloadCancel || decoded is EventDownloadDismiss)
            if (intent != null) operations[intent] = if (refused) Operation(intent, "failed", LocalError("file", "not_found", "This download is no longer here.", retryable = false)) else Operation(intent, "succeeded", null)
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
    private inner class Process(stopped: Boolean = false, open: Boolean = true, private val unreadable: Boolean = false) {
        lateinit var center: DownloadCenter
        lateinit var hosts: HostsModel
        lateinit var core: ScriptedCore
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate).also { scopes += it }
        init {
            secure.values[HostsModel.CATALOG_KEY] = CoreJson.encodeToString(HostCatalog(listOf(SavedHost("alpha", "Studio")), "alpha"))
            compose.runOnUiThread {
                center = DownloadCenter(DownloadStore(root), targets, scope, disk, userStopped = { stopped }, tapped = { taps.incrementAndGet() }, ended = { ended += it })
                if (open) open()
            }
        }
        fun open() {
            hosts = ViewModelProvider(ViewModelStore().also { models += it }, object : ViewModelProvider.Factory {
                @Suppress("UNCHECKED_CAST")
                override fun <T : ViewModel> create(modelClass: Class<T>): T = HostsModel(secure) { saved ->
                    if (unreadable) throw IOException("fixture")
                    core = ScriptedCore(saved)
                    CoreHost.create(dev.verdeai.core.Config(1, saved.id, saved.label, null, null, 1, "", 0uL), EffectExecutor(secure, saved.id), core)
                } as T
            })[HostsModel::class.java]
            center.attach(hosts)
        }
        fun start(path: String = "/w/app.apk", to: Uri = destination): String {
            fun starts() = if (::core.isInitialized) core.events.filterIsInstance<EventDownloadStart>().map { it.download_id } else emptyList()
            val before = starts()
            compose.runOnUiThread { center.start("alpha", "w", path, path.substringAfterLast('/'), to) }
            await { (starts() - before.toSet()).isNotEmpty() }
            return (starts() - before.toSet()).single()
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
        fun finish(id: String, content: String = "bytes") {
            partial(id, content.toByteArray())
            show(download(id, DownloadState.finished, content.length.toLong(), content.length.toLong()))
        }
        fun auth(state: String) { core.auth = state; compose.runOnUiThread { scope.launch { hosts.currentCoreOrNull("alpha")!!.send { n, w -> EventForeground(now_ms = n, wall_time_ms = w) } } } }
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
        await { app.item(id)?.phase == DownloadPhase.Saved }
        assertEquals("original", targets.written[destination].toString())
        await { app.core.events.any { it is EventDownloadDismiss && it.download_id == id } }
        assertEquals(DownloadPhase.Saved, ended.single().phase)
        // It waits for whoever tells the user, and only one does.
        assertTrue(app.center.take(id))
        assertFalse(app.center.take(id))
        assertNull(app.item(id))
        await { File(root, "alpha").listFiles().orEmpty().isEmpty() && targets.kept.isEmpty() }
        assertTrue(targets.deleted.isEmpty())
        // Nothing the app does by itself asks for a job.
        assertEquals(1, taps.get())
    }

    @Test fun onlyAFileScreenInFrontShowsTheResultItself() {
        val app = Process()
        val id = app.start()
        val lock = androidx.test.core.app.ApplicationProvider.getApplicationContext<VerdeApplication>().appLock
        await { lock.state.value.loaded }
        val owner = Owner()
        val model = compose.runOnUiThread<FileViewerModel> {
            ViewModelProvider(ViewModelStore().also { models += it }, object : ViewModelProvider.Factory {
                @Suppress("UNCHECKED_CAST")
                override fun <T : ViewModel> create(modelClass: Class<T>): T = FileViewerModel(app.hosts, "alpha", "/w/app.apk", downloads = app.center, workspaceId = "w") as T
            })[FileViewerModel::class.java]
        }
        compose.setContent { MaterialTheme { CompositionLocalProvider(LocalLifecycleOwner provides owner) { FileViewerScreen(model, null, {}, {}) } } }
        await { app.center.watched("alpha", "/w/app.apk") }
        // Verde was left: the screen still exists, but nobody looks at it.
        compose.runOnUiThread { owner.lifecycle.currentState = androidx.lifecycle.Lifecycle.State.CREATED }
        await { !app.center.watched("alpha", "/w/app.apk") }
        app.finish(id)
        await { ended.singleOrNull()?.phase == DownloadPhase.Saved }
        assertEquals(DownloadPhase.Saved, app.item(id)?.phase)
        // Back in front, the screen says it, once.
        compose.runOnUiThread { owner.lifecycle.currentState = androidx.lifecycle.Lifecycle.State.RESUMED }
        await { app.item(id) == null }
        assertEquals("Saved app.apk", ShadowToast.getTextOfLatestToast())
        assertEquals(1, ended.size)

        // Seen on its screen: nothing else is told.
        val second = app.start()
        app.show(download(second, DownloadState.failed, 0, error = LocalError("file", "timeout", "The host stopped sending data.", retryable = true)))
        await { app.item(second)?.phase == DownloadPhase.Failed }
        assertEquals(1, ended.size)
    }

    @Test fun aHostThatCannotBeOpenedKeepsItsDownloads() {
        val first = Process()
        targets.refuse += destination
        val id = first.start()
        first.finish(id)
        await { first.item(id)?.phase == DownloadPhase.SaveFailed }
        first.kill()
        val app = Process(unreadable = true)
        await { app.item(id) != null && !app.hosts.state.value.loading }
        repeat(10) { pump() }
        assertNotNull(app.item(id))
        assertEquals(setOf("$id.json", "$id.part", "$id.version"), File(root, "alpha").list()!!.toSet())
        assertTrue(targets.deleted.isEmpty())
    }

    @Test fun cancelNeverDeletesAFileTheUserAlreadyHad() {
        val app = Process()
        val full = Uri.parse("content://picked/full")
        val unknown = Uri.parse("content://picked/unknown")
        targets.existing[full] = 12; targets.existing[unknown] = null
        for ((index, place) in listOf(full, unknown, destination).withIndex()) {
            val id = app.start("/w/$index.apk", place)
            compose.runOnUiThread { app.center.cancel(id) }
            await { app.item(id) == null && place !in targets.kept }
        }
        assertEquals(listOf(destination), targets.deleted)
    }

    @Test fun aCopyThatFailsLeavesNoHalfFileAndSaysWhenSpaceIsMissing() {
        val app = Process()
        targets.space = 3
        for (late in listOf(false, true)) {
            targets.late = late
            targets.deleted.clear()
            val id = app.start()
            app.finish(id)
            await { app.item(id)?.phase == DownloadPhase.SaveFailed }
            assertTrue(app.item(id)!!.message!!, app.item(id)!!.message!!.contains("needs another 5 B of free space"))
            assertEquals(0, targets.written[destination]!!.size())
            assertEquals(5, app.center.files("alpha").file(id).length())
            compose.runOnUiThread { app.center.cancel(id) }
            await { targets.deleted == listOf(destination) }
        }
    }

    @Test fun cancelDuringTheCopyLeavesNothing() {
        val app = Process()
        val copying = CountDownLatch(1); val go = CountDownLatch(1)
        targets.writing = { copying.countDown(); go.await(5, TimeUnit.SECONDS) }
        val id = app.start()
        app.partial(id, ByteArray(600_000))
        app.show(download(id, DownloadState.finished, 600_000, 600_000))
        await { copying.count == 0L }
        compose.runOnUiThread { app.center.cancelRunning() }
        go.countDown()
        await { targets.deleted == listOf(destination) && File(root, "alpha").listFiles().orEmpty().isEmpty() }
        assertEquals(0, targets.written[destination]!!.size())
        assertTrue(ended.isEmpty())
    }

    @Test fun aCancelWhileTheRecordIsWrittenIsFinal() {
        fun gone() = File(root, "alpha").listFiles().orEmpty().isEmpty() && targets.kept.isEmpty()
        /** Lets the deletion overtake the write that [act] caused, the worst order there is. */
        fun Process.cancelled(id: () -> String, act: () -> Unit) {
            disk.held = true
            compose.runOnUiThread(act)
            await { disk.count > 0 }
            compose.runOnUiThread { center.cancel(id()) }
            disk.releaseBackwards()
            await { gone() }
            repeat(5) { pump() }
            assertTrue(gone())
        }
        val app = Process()
        await { !app.hosts.state.value.loading }
        app.cancelled({ app.center.items.value.keys.last() }) { app.center.start("alpha", "w", "/w/app.apk", "app.apk", destination) }
        assertEquals(0, taps.get())

        // The same for Retry of a stopped one, and for another place.
        val first = app.start(); app.partial(first, ByteArray(40), 100); app.kill()
        val stopped = Process(stopped = true)
        await { stopped.item(first)?.phase == DownloadPhase.Failed }
        stopped.cancelled({ first }) { stopped.center.retry(first) }
        assertTrue(stopped.core.events.none { it is EventDownloadStart })
        targets.refuse += destination
        val second = stopped.start(); stopped.finish(second)
        await { stopped.item(second)?.phase == DownloadPhase.SaveFailed }
        val other = Uri.parse("content://picked/2")
        stopped.cancelled({ second }) { stopped.center.saveTo(second, other) }
        assertNull(targets.written[other])
        stopped.kill()
        val last = Process()
        await { !last.hosts.state.value.loading }
        assertTrue(last.center.items.value.isEmpty())
    }

    @Test fun onAFullPhoneNothingRunsWithoutItsRecord() {
        val app = Process()
        // Nothing can be written for this host.
        val blocked = File(root, "alpha").apply { writeText("") }
        compose.runOnUiThread { app.center.start("alpha", "w", "/w/app.apk", "app.apk", destination) }
        await { app.center.items.value.values.singleOrNull()?.phase == DownloadPhase.Failed }
        val id = app.center.items.value.keys.single()
        assertTrue(app.item(id)!!.message!!.contains("Free up some space"))
        compose.runOnUiThread { app.center.retry(id) }
        await { ended.size == 2 }
        assertEquals(DownloadPhase.Failed, app.item(id)?.phase)
        assertTrue(app.core.events.none { it is EventDownloadStart })
        assertEquals(0, taps.get())
        blocked.delete()
        compose.runOnUiThread { app.center.retry(id) }
        await { app.core.events.any { it is EventDownloadStart } }
        assertTrue(File(root, "alpha/$id.json").exists())
        assertEquals(1, taps.get())
    }

    @Test fun onAFullPhoneTheDownloadsOfTheLastProcessAreStillThere() {
        val first = Process()
        val ids = listOf(first.start("/w/a.apk", Uri.parse("content://picked/a")), first.start("/w/b.apk", Uri.parse("content://picked/b")))
        ids.forEach { first.partial(it, ByteArray(40), 100) }
        first.kill()
        val dir = File(root, "alpha")
        assertTrue(dir.setWritable(false))
        try {
            val app = Process(stopped = true)
            await { ids.all { app.item(it)?.phase == DownloadPhase.Failed } }
            assertTrue(ids.all { app.item(it)!!.canResume })
        } finally { dir.setWritable(true) }
    }

    @Test fun aRevokedPhoneLosesItsDownloadsAtOnceEvenTheOnesWaitingForAPlace() {
        for (state in listOf("repair_required", "unpaired")) {
            val app = Process()
            targets.refuse += destination
            val waiting = app.start("/w/a.apk")
            app.partial(waiting, "bytes".toByteArray())
            app.show(download(waiting, DownloadState.finished, 5, 5, path = "/w/a.apk"))
            await { app.item(waiting)?.phase == DownloadPhase.SaveFailed }
            val running = app.start("/w/b.apk", Uri.parse("content://picked/b"))
            app.partial(running, ByteArray(40), 100)
            ended.clear()
            // The core gives up its downloads in the same step.
            app.core.items = listOf(download(running, DownloadState.failed, 40, error = LocalError("file", "unauthorized", "This phone is no longer paired with the host.", retryable = false), path = "/w/b.apk"))
            val seen = CopyOnWriteArrayList<String?>()
            val host = app.hosts.currentCoreOrNull("alpha")!!
            val before = host.downloads.value
            val watcher = CoroutineScope(Dispatchers.Unconfined).also { scopes += it }.launch {
                host.downloads.collect { if (it != before) seen += host.hosts.value?.data?.items?.single()?.auth_state }
            }
            app.auth(state)
            await { app.center.items.value.isEmpty() && File(root, "alpha").listFiles().orEmpty().isEmpty() }
            assertTrue(state, ended.isEmpty())
            // Whoever sees the downloads end already sees why.
            assertEquals(listOf(state), seen)
            watcher.cancel()
            app.kill()
        }
    }

    @Test fun aCoreThatForgotTheDownloadChangesNothing() {
        val app = Process()
        app.core.unknown = true
        val id = app.start()
        app.finish(id)
        await { app.core.events.any { it is EventDownloadDismiss } }
        repeat(5) { pump() }
        assertEquals(DownloadPhase.Saved, app.item(id)?.phase)
        assertEquals(listOf(DownloadPhase.Saved), ended.map { it.phase })

        // Finished in an earlier connection, saved in this one.
        targets.refuse += destination
        val second = app.start("/w/b.apk")
        app.partial(second, "bytes".toByteArray())
        app.show(download(second, DownloadState.finished, 5, 5, path = "/w/b.apk"))
        await { app.item(second)?.phase == DownloadPhase.SaveFailed }
        compose.runOnUiThread { app.center.detach(app.hosts); app.open() }
        compose.runOnUiThread { app.center.saveTo(second, Uri.parse("content://picked/2")) }
        await { app.item(second)?.phase == DownloadPhase.Saved }
    }

    @Test fun aTappedNotificationLeadsToItsFile() {
        val context = androidx.test.core.app.ApplicationProvider.getApplicationContext<android.content.Context>()
        val app = Process()
        val id = app.start()
        val progress = DownloadNotices.progress(context, listOf(app.item(id)!!), hidden = false)
        val intent = shadowOf(progress.contentIntent).savedIntent
        assertEquals(id, DownloadNotices.tappedDownload(intent))
        // An ID only: the path stays in verde's own files.
        assertTrue(intent.extras!!.keySet().none { intent.getStringExtra(it)!!.contains("app.apk") })
        assertNull(DownloadNotices.tappedDownload(android.content.Intent().putExtra(intent.extras!!.keySet().single(), "../x")))
        fun target(id: String) = kotlinx.coroutines.runBlocking { app.center.target(id) }?.let { (host, file) -> Triple(host, file.workspaceId, file.path) }
        assertEquals(Triple("alpha", "w", "/w/app.apk"), target(id))
        app.finish(id)
        await { app.item(id)?.phase == DownloadPhase.Saved }
        app.center.take(id)
        assertEquals(Triple("alpha", "w", "/w/app.apk"), target(id))
        assertNull(target("gone"))
        // Several at once: no single file to open.
        val two = listOf(FileDownload("a", "alpha", "/w/a", "a"), FileDownload("b", "alpha", "/w/b", "b"))
        assertNull(DownloadNotices.tappedDownload(shadowOf(DownloadNotices.progress(context, two, hidden = false).contentIntent).savedIntent))
        val one = DownloadNotices.progress(context, two.take(1), hidden = true)
        assertEquals("Downloading a file", one.extras.getCharSequence(android.app.Notification.EXTRA_TITLE).toString())
    }

    @Test fun theJobFollowsDownloadsUntilNothingArrives() {
        val app = Process()
        val id = app.start()
        app.show(download(id, DownloadState.downloading, 10))
        await { app.item(id)?.phase == DownloadPhase.Downloading }
        var now = 0L
        val updates = AtomicInteger()
        fun follow() = compose.runOnUiThread<Job> { app.scope.launch { DownloadJobs.follow(app.center, inFront = { false }, clock = { now }) { updates.incrementAndGet() } } }
        fun later(minutes: Long) { now += TimeUnit.MINUTES.toNanos(minutes); shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(2)) }

        // Nothing arrives: it gives up, and the download is paused.
        var job = follow()
        assertTrue(app.center.background.value)
        later(9)
        assertTrue(job.isActive && updates.get() > 1)
        later(2)
        await { job.isCompleted }
        assertFalse(app.center.background.value)
        assertEquals(listOf(id), app.center.unfinished().map { it.id })
        assertTrue(app.center.pausesInBackground)

        // A long copy isn't silence, and the job ends with it.
        job = follow()
        val copying = CountDownLatch(1); val go = CountDownLatch(1)
        targets.writing = { copying.countDown(); go.await(5, TimeUnit.SECONDS) }
        app.finish(id)
        await { copying.count == 0L }
        later(1); later(30)
        assertTrue(job.isActive && app.center.background.value)
        assertFalse(app.center.pausesInBackground)
        go.countDown()
        await { shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(1)); job.isCompleted }
        assertFalse(app.center.background.value)

        // Verde swiped away: nothing can arrive.
        app.start("/w/b.apk")
        job = follow()
        assertTrue(app.center.background.value)
        compose.runOnUiThread { app.center.detach(app.hosts) }
        await { shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(1)); job.isCompleted }
        assertTrue(app.center.pausesInBackground)
    }

    @Test fun aTapStartsAJobUnlessOneIsFollowing() {
        val context = androidx.test.core.app.ApplicationProvider.getApplicationContext<android.content.Context>()
        val scheduler = context.getSystemService(android.app.job.JobScheduler::class.java)
        DownloadJobs.schedule(context, following = true)
        assertFalse(DownloadJobs.pending(context))
        DownloadJobs.schedule(context, following = false)
        assertTrue(DownloadJobs.pending(context))
        // Also while the system still lists one that is just ending.
        val before = scheduler.getPendingJob(DownloadJobs.JOB_ID)
        DownloadJobs.schedule(context, following = false)
        assertNotSame(before, scheduler.getPendingJob(DownloadJobs.JOB_ID))
        scheduler.cancelAll()
    }

    @Test fun onlyStopCountsAsStoppedByTheUser() {
        assertTrue(DownloadCenter.stoppedByUser(ApplicationExitInfo.REASON_USER_REQUESTED, "stop dev.verdeai.app due to from TaskManager"))
        assertTrue(DownloadCenter.stoppedByUser(ApplicationExitInfo.REASON_USER_REQUESTED, null))
        assertFalse(DownloadCenter.stoppedByUser(ApplicationExitInfo.REASON_USER_REQUESTED, "remove task"))
        assertFalse(DownloadCenter.stoppedByUser(ApplicationExitInfo.REASON_USER_REQUESTED, "kill background"))
        assertFalse(DownloadCenter.stoppedByUser(ApplicationExitInfo.REASON_LOW_MEMORY, null))
    }

    /** A download's job keeps the core in the foreground, so the chat itself has to say that nobody reads it. */
    @Test fun aChatIsOnDisplayOnlyWhileVerdeIs() {
        val app = Process()
        await { app.hosts.currentCoreOrNull("alpha") != null }
        val model = compose.runOnUiThread<TranscriptModel> {
            ViewModelProvider(ViewModelStore().also { models += it }, object : ViewModelProvider.Factory {
                @Suppress("UNCHECKED_CAST")
                override fun <T : ViewModel> create(modelClass: Class<T>): T = TranscriptModel(app.hosts, MutableStateFlow(BrowseState(hostId = "alpha")), "w", "t") as T
            })[TranscriptModel::class.java]
        }
        val owner = Owner()
        fun focused() = app.core.events.filterIsInstance<EventFocus>().lastOrNull()?.thread_id
        compose.setContent { CompositionLocalProvider(LocalLifecycleOwner provides owner) { ChatVisibility(model) } }
        await { focused() == "t" }
        compose.runOnUiThread { owner.lifecycle.currentState = androidx.lifecycle.Lifecycle.State.CREATED }
        await { shadowOf(Looper.getMainLooper()).idleFor(Duration.ofMillis(600)); focused() == null }
        compose.runOnUiThread { owner.lifecycle.currentState = androidx.lifecycle.Lifecycle.State.RESUMED }
        await { focused() == "t" }
    }

    private class Owner : LifecycleOwner {
        override val lifecycle = LifecycleRegistry.createUnsafe(this).apply { currentState = androidx.lifecycle.Lifecycle.State.RESUMED }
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
        fun record(id: String) = File(dir, "$id.json").writeText(CoreJson.encodeToString(DownloadRecord(id, "w", "/w/$id", id, "content://picked/$id")))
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
