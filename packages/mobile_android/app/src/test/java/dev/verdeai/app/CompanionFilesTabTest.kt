package dev.verdeai.app

import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Paint
import android.os.Looper
import android.util.LruCache
import android.view.WindowManager
import android.view.inspector.WindowInspector
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.material3.Surface
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.StateRestorationTester
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.test.core.app.ApplicationProvider
import dev.verdeai.core.*
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.serialization.json.JsonElement
import org.junit.After
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode
import java.io.File
import java.util.concurrent.CopyOnWriteArrayList

/** The companion Files tab against a scripted core: states, paging, and what each row opens. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], qualifiers = "w412dp-h870dp-night-xhdpi")
class CompanionFilesTabTest {
    @get:Rule val compose = createComposeRule()
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Unconfined)
    private val hazel = CompanionEntry("hazel", "Hazel", thread_id = "t1", workspace_id = COMPANIONS_WORKSPACE_ID)
    private val hour = 3_600_000L
    private val now = 1_790_000_000_000L
    private val attachment = "0123456789abcdef0123456789abcdef"
    private val cacheDir get() = ApplicationProvider.getApplicationContext<android.content.Context>().cacheDir

    private val core = FilesCore()
    private lateinit var companion: CompanionModel
    private lateinit var previews: MediaPreviews
    private val opened = mutableListOf<MediaTarget>()
    private val cited = mutableListOf<FileCitation>()
    private var devices by mutableStateOf(listOf(filesDevice("studio")))
    private var online by mutableStateOf(true)
    private var shown by mutableStateOf(true)

    @After fun tearDown() { scope.cancel(); File(cacheDir, ATTACHMENT_CACHE_DIR).deleteRecursively() }

    // ---- States ----

    @Test fun asksForAllFilesAndShowsThemAsGiven() {
        open()
        assertEquals(listOf("hazel" to ""), core.refreshes.map { it.id to it.shared_by }.distinct())
        compose.onNodeWithTag("files-loading").assertExists()
        core.show(files = listOf(file("z.md"), file("a.png", by = "user"), file("m.pdf", by = "other").copy(sender_name = "Wren")))
        val tops = listOf("z.md", "a.png", "m.pdf").map { row(it).fetchSemanticsNode().boundsInRoot.top }
        assertEquals(tops.sorted(), tops)
        compose.onNodeWithContentDescription("File z.md, from Hazel, 2 hours ago").assertExists()
        compose.onNodeWithContentDescription("Image a.png, from you, 2 hours ago").assertExists()
        compose.onNodeWithContentDescription("File m.pdf, from Wren, 2 hours ago").assertExists()
        assertTrue(core.mores.isEmpty())
    }

    @Test fun emptyTextsFollowTheFilter() {
        open()
        core.show()
        compose.onNodeWithText("No files yet").assertExists()
        compose.onNodeWithText("Files and media shared in this chat show up here.").assertExists()
        compose.onNodeWithTag("files-filter-Companion").assertTextEquals("From Hazel").performClick()
        // The other filter's rows never show under this one.
        compose.onNodeWithTag("files-loading").assertExists()
        assertEquals("companion", core.refreshes.last().shared_by)
        core.show(by = "companion")
        compose.onNodeWithText("Nothing from Hazel yet").assertExists()
        compose.onNodeWithTag("files-filter-User").performClick()
        core.show(by = "user")
        compose.onNodeWithText("Nothing from you yet").assertExists()
    }

    @Test fun anErrorOffersRetryAndAnOldHostSaysWhatToDo() {
        open()
        core.show(loaded = false, error = LocalError(code = "timeout", message = "x"))
        compose.onNodeWithText("The computer didn't answer in time. Try again.").assertExists()
        val before = core.refreshes.size
        compose.onNodeWithTag("files-retry").performClick()
        compose.waitForIdle()
        assertEquals(before + 1, core.refreshes.size)
        core.show(loaded = false, supported = false)
        compose.onNodeWithText("Update Verde on this machine to see shared files.").assertExists()
        compose.onNodeWithTag("files-filters").assertDoesNotExist()
        // Updating the host brings the list without leaving the screen.
        core.show(loaded = false)
        compose.waitUntil(5_000) { core.refreshes.size > before + 1 }
    }

    @Test fun offlineSaysSoAndReadsOnceConnected() {
        online = false
        open()
        compose.onNodeWithText("Connect to the computer to see shared files.").assertExists()
        assertTrue(core.refreshes.isEmpty())
        compose.runOnIdle { online = true }
        compose.waitForIdle()
        assertTrue(core.refreshes.isNotEmpty())
    }

    // ---- Paging ----

    @Test fun aPageOfOnlyHiddenRowsLoadsTheNextOne() {
        open()
        val hidden = List(3) { file("else-$it.md", state = "elsewhere") }
        core.show(files = hidden, more = true)
        compose.onNodeWithText("No files yet").assertDoesNotExist()
        compose.onNodeWithTag("files-loading").assertExists()
        assertEquals("hazel", core.mores.first().id)
        val asked = core.mores.size
        core.show(files = hidden, more = true, loadingMore = true)
        core.show(files = hidden + file("notes.md"))
        row("notes.md").assertExists()
        row("else-0.md").assertDoesNotExist()
        compose.mainClock.advanceTimeBy(10_000)
        assertEquals(asked, core.mores.size)
        // Pairing the device that has them shows them.
        compose.runOnIdle { devices = listOf(filesDevice("studio"), filesDevice("lab")) }
        row("else-0.md").performClick()
        assertEquals(MediaTarget("lab", "garden", "/w/garden/else-0.md", true), opened.single())
    }

    @Test fun moreLoadsAtTheEndOnlyAndAFailedPageWaitsForRetry() {
        open()
        val files = List(40) { file("f$it.md") }
        core.show(files = files, more = true)
        assertTrue("the end isn't in view", core.mores.isEmpty())
        compose.onNodeWithTag(COMPANION_FILES).performScrollToIndex(39)
        compose.waitForIdle()
        assertTrue(core.mores.isNotEmpty())
        core.show(files = files, more = true, error = LocalError(code = "timeout", message = "x"))
        val asked = core.mores.size
        compose.mainClock.advanceTimeBy(10_000)
        assertEquals("no retry by itself", asked, core.mores.size)
        compose.onNodeWithTag(COMPANION_FILES).performScrollToNode(hasTestTag("files-retry"))
        val refreshed = core.refreshes.size
        compose.onNodeWithTag("files-retry").performClick()
        compose.waitForIdle()
        assertEquals(asked + 1, core.mores.size)
        assertEquals(refreshed, core.refreshes.size)
        // The next page is laid out below: nothing more until it is scrolled to.
        core.show(files = files, more = true, loadingMore = true)
        core.show(files = files + List(40) { file("g$it.md") }, more = true)
        val after = core.mores.size
        compose.mainClock.advanceTimeBy(10_000)
        assertEquals(after, core.mores.size)
    }

    @Test fun comingBackToALoadedListKeepsItButReopeningTheTabReadsAgain() {
        val restore = StateRestorationTester(compose)
        open(restore)
        core.show(files = listOf(file("a.md")))
        val asked = core.refreshes.size
        restore.emulateSavedInstanceStateRestore()
        compose.waitForIdle()
        row("a.md").assertExists()
        assertEquals(asked, core.refreshes.size)
        compose.runOnIdle { shown = false }
        compose.runOnIdle { shown = true }
        compose.waitForIdle()
        row("a.md").assertExists()
        assertEquals(asked + 1, core.refreshes.size)
    }

    // ---- Opening ----

    @Test fun rowsOpenTheChatsViewers() {
        devices = listOf(filesDevice("studio"), filesDevice("lab"), filesDevice("shed"))
        open()
        val image = file("sketch.png", kind = "image", by = "user")
        cacheImage(image, picture(1))
        core.show(files = listOf(file("notes.md"), file("trip.mp4", kind = "attachment", by = "user").copy(mime = "video/mp4"),
            image, file("far.md", state = "elsewhere"), file("gone.md", state = "missing"), file("a.pdf", kind = "attachment")))
        row("notes.md").performClick()
        assertEquals(MediaTarget("studio", "garden", "/w/garden/notes.md", true), opened.single())
        row("trip.mp4").performClick()
        val video = "verde-attachment:$COMPANIONS_WORKSPACE_ID/t1/$attachment/trip.mp4"
        assertEquals(video, opened.last().path)
        assertTrue("the player starts by itself, as from the chat", previews.takePlay(video))
        // Two other devices have it: the chat's link rules ask which.
        row("far.md").performClick()
        assertEquals(listOf(FileCitation("/w/garden/far.md")), cited)
        for (name in listOf("gone.md", "a.pdf")) row(name).assertHasNoClickAction().performClick()
        assertEquals(2, opened.size)
        row("sketch.png").performClick()
        compose.waitUntil(5_000) { shadowOf(Looper.getMainLooper()).idle(); compose.onAllNodesWithContentDescription("Share image").fetchSemanticsNodes().isNotEmpty() }
        compose.onNodeWithContentDescription("Close image").performClick()
        compose.onNodeWithContentDescription("Close image").assertDoesNotExist()
    }

    @Test fun anImageThatCannotLoadSaysWhyOnItsRow() {
        open()
        core.show(files = listOf(file("lost.png", kind = "image")))
        // No host connection in this test, so the image can't be fetched.
        row("lost.png").performClick()
        compose.waitUntil(5_000) { shadowOf(Looper.getMainLooper()).idle()
            compose.onAllNodesWithContentDescription("Couldn't load image", substring = true).fetchSemanticsNodes().isNotEmpty() }
        compose.onNodeWithContentDescription("Close image").assertDoesNotExist()
    }

    // ---- Pictures for a reviewer (build/reports/companion-files) ----

    @Test @GraphicsMode(GraphicsMode.Mode.NATIVE) fun screenshotOfFiles() {
        openScreen()
        val files = listOf(
            file("raised-bed-plan.png").copy(size = 184_320, shared_at_ms = now - 4 * 60_000),
            file("watering-timelapse.mp4").copy(size = 25_480_000, shared_at_ms = now - hour),
            file("planting-calendar.pdf").copy(size = 96_000, shared_at_ms = now - 3 * hour),
            file("balcony.jpg", kind = "image", by = "user").copy(size = 2_400_000, shared_at_ms = now - 5 * hour, mime = "image/jpeg"),
            file("seed-list.csv", by = "other").copy(sender_name = "Wren", size = 1_800, shared_at_ms = now - 9 * hour),
            file("old-sketch.png", state = "missing").copy(shared_at_ms = now - 26 * hour),
            file("garden-notes.md").copy(size = 6_100, shared_at_ms = now - 50 * hour),
            file("first-harvest.jpg", kind = "image", by = "user").copy(size = 1_100_000, shared_at_ms = now - 21 * 24 * hour, earlier = true),
        )
        cachePreview(files[0], MediaPreview.Picture(picture(0)))
        cachePreview(files[1], MediaPreview.Video(picture(1), 42_000))
        cacheImage(files[3], picture(2)); cacheImage(files[7], picture(3))
        pickFiles()
        core.show(files = files)
        // Rows load a thumbnail only after staying on screen for a moment.
        compose.mainClock.advanceTimeBy(500)
        compose.waitUntil(5_000) { shadowOf(Looper.getMainLooper()).idle(); companion.sharedImages.files.size == 2 }
        settle()
        assertEquals(files.size, files.count { compose.onAllNodesWithTag("shared-file-${it.key}").fetchSemanticsNodes().size == 1 })
        shot("files")
    }

    @Test @GraphicsMode(GraphicsMode.Mode.NATIVE) fun screenshotOfNoFiles() {
        openScreen()
        pickFiles()
        core.show()
        settle()
        compose.onNodeWithText("No files yet").assertExists()
        shot("empty")
    }

    @Test @GraphicsMode(GraphicsMode.Mode.NATIVE) fun screenshotOfTheMoreMenu() {
        openScreen()
        compose.onNodeWithTag("companion-tab-More").performClick()
        settle()
        val order = listOf(CompanionTab.Activity, CompanionTab.Files, CompanionTab.Routines).map { compose.onNodeWithTag("companion-tab-${it.name}").fetchSemanticsNode().boundsInRoot.top }
        assertEquals(order.sorted(), order)
        shot("more-menu")
    }

    // ---- Fixture ----

    private fun row(name: String) = compose.onNodeWithTag("shared-file-$name")

    private fun file(name: String, kind: String = "path", state: String = "available", by: String = "companion") = CompanionSharedFile(
        key = name, kind = kind, name = name, path = if (kind == "path") "/w/garden/$name" else "", size = 2048, shared_by = by,
        shared_at_ms = now - 2 * hour, workspace_id = COMPANIONS_WORKSPACE_ID, local_thread_id = "t1", message_id = "m-$name", state = state,
        image_index = if (kind == "image") 0 else null, attachment_id = if (kind == "attachment") attachment else "")

    private fun open(restoration: StateRestorationTester? = null) {
        start()
        val content: @androidx.compose.runtime.Composable () -> Unit = {
            Shell { if (shown) FilesTab(companion, hazel, "studio", online, devices) { cited += it } }
        }
        if (restoration != null) restoration.setContent(content) else compose.setContent(content)
        compose.waitForIdle()
    }

    /** The whole companion screen, for its menu and the pictures. */
    private fun openScreen() {
        start()
        val browse = BrowseState(hostId = "studio", row = devices.single().row, workspaces = devices.single().workspaces)
        compose.setContent {
            Shell {
                CompanionScreen("hazel", companion, browse, companionSnapshot(companion.state.value, browse), null, voice = null, onBack = {}, onOpenChat = { _, _ -> },
                    onCitation = { _, citation -> cited += citation }, onEdit = {}, onRoutines = {})
            }
        }
        settle()
    }

    private fun pickFiles() {
        compose.onNodeWithTag("companion-tab-More").performClick()
        compose.onNodeWithTag("companion-tab-Files").performClick()
        settle()
    }

    @androidx.compose.runtime.Composable
    private fun Shell(content: @androidx.compose.runtime.Composable () -> Unit) = VerdeTheme {
        CompositionLocalProvider(LocalUiClock provides UiClock(now = { now }, ticking = false),
            LocalMediaPreviews provides MediaPreviewHost(previews, devices) { target, _ -> opened += target }) {
            Surface(Modifier.fillMaxSize(), color = VerdeColors.Background, contentColor = VerdeColors.Text) { content() }
        }
    }

    private fun start() {
        val signals = object : AppSignals {
            override val foreground = MutableStateFlow(true)
            override val network = MutableStateFlow(NetworkState(true, "n"))
        }
        val store = object : SecureStore {
            override suspend fun get(key: String): String? = null
            override suspend fun put(key: String, value: String) {}
            override suspend fun delete(key: String) {}
        }
        val hosts = HostsModel(store, signals) { error("no host expected") }
        companion = CompanionModel(hosts, MutableStateFlow(BrowseState()))
        previews = MediaPreviews(hosts) { false }
        compose.waitForIdle()
        val session = CompanionSession(core, scope)
        field("session").set(companion, session)
        flow<CompanionSession?>("sessionFlow").value = session
        flow<CompanionUiState>("mutableState").value = CompanionUiState(hostId = "studio",
            view = CompanionView(loaded = true, supported = true, can_edit = true, active_id = "hazel", companions = listOf(hazel), crew = CompanionCrew()))
    }

    private fun field(name: String) = CompanionModel::class.java.getDeclaredField(name).apply { isAccessible = true }
    @Suppress("UNCHECKED_CAST")
    private fun <T> flow(name: String): MutableStateFlow<T> = field(name).get(companion) as MutableStateFlow<T>

    private fun settle() { repeat(20) { shadowOf(Looper.getMainLooper()).idle(); compose.waitForIdle(); Thread.sleep(10) } }

    /** Puts an attached image where the chat's loader keeps the ones it fetched. */
    private fun cacheImage(file: CompanionSharedFile, bitmap: Bitmap) {
        val key = attachmentKey(file.workspace_id, file.local_thread_id, file.message_id, file.image_index!!)
        val cached = File(cacheDir, ATTACHMENT_CACHE_DIR).apply { mkdirs() }.resolve(attachmentCacheName("studio", key))
        cached.outputStream().use { bitmap.compress(Bitmap.CompressFormat.PNG, 100, it) }
        // Robolectric's native decoder aborts the JVM in a full run when a loader thread is the first to use it.
        assertNotNull(decodeImage(cached, null, 200))
    }

    @Suppress("UNCHECKED_CAST")
    private fun cachePreview(file: CompanionSharedFile, preview: MediaPreview) {
        val cache = MediaPreviews::class.java.getDeclaredField("cache").apply { isAccessible = true }.get(previews) as LruCache<String, MediaPreview>
        cache.put("studio\n${file.path}\n${file.message_id.hashCode()}", preview)
    }

    /** An invented landscape: sky, sun and hills in one of four palettes. */
    private fun picture(kind: Int): Bitmap {
        val (sky, sun, hill) = listOf(Triple(0xFF9AD1F5, 0xFFFFD54F, 0xFF4C8C4A), Triple(0xFFF6A56F, 0xFFFFF3C4, 0xFF5D4157),
            Triple(0xFF2B3A67, 0xFFE8EAF6, 0xFF1B5E5A), Triple(0xFFF8BBD0, 0xFFFF8A65, 0xFF7CB342))[kind]
        return Bitmap.createBitmap(320, 240, Bitmap.Config.ARGB_8888).also { bitmap ->
            val canvas = Canvas(bitmap); val paint = Paint(Paint.ANTI_ALIAS_FLAG)
            canvas.drawColor(sky.toInt())
            paint.color = sun.toInt(); canvas.drawCircle(220f, 80f, 38f, paint)
            paint.color = hill.toInt(); canvas.drawOval(-80f, 130f, 230f, 340f, paint); canvas.drawOval(120f, 160f, 420f, 360f, paint)
        }
    }

    /** The app window with the menus above it, kept in the build tree for a reviewer. */
    private fun shot(name: String) {
        lateinit var bitmap: Bitmap
        compose.runOnUiThread {
            val views = WindowInspector.getGlobalWindowViews()
            bitmap = Bitmap.createBitmap(views.first().width, views.first().height, Bitmap.Config.ARGB_8888)
            val canvas = Canvas(bitmap)
            views.forEachIndexed { index, view ->
                val at = view.layoutParams as WindowManager.LayoutParams
                canvas.save()
                if (index > 0) canvas.translate(at.x.toFloat(), at.y.toFloat())
                view.draw(canvas)
                canvas.restore()
            }
        }
        File("build/reports/companion-files").apply { mkdirs() }.resolve("$name.png").outputStream().use { bitmap.compress(Bitmap.CompressFormat.PNG, 100, it) }
    }

    /** Records what the tab asks for and shows the views a test gives it. */
    private inner class FilesCore : CompanionCore {
        override val views = MutableStateFlow<Map<String, JsonElement>>(emptyMap())
        override val operations = MutableStateFlow<OperationsQuery?>(null)
        val events = CopyOnWriteArrayList<Event>()
        val refreshes get() = events.filterIsInstance<EventCompanionFilesRefresh>()
        val mores get() = events.filterIsInstance<EventCompanionFilesMore>()
        override suspend fun query(selector: String) = views.value[selector] ?: error("missing")
        override suspend fun send(event: (Long, Long) -> Event) { events += event(1, 2) }

        fun show(files: List<CompanionSharedFile> = emptyList(), by: String = "", loaded: Boolean = true, supported: Boolean = true,
            more: Boolean = false, loadingMore: Boolean = false, error: LocalError? = null) {
            compose.runOnUiThread {
                views.value = mapOf("companion_files" to CoreJson.encodeToJsonElement(CompanionFilesQuery.serializer(), CompanionFilesQuery(1, "1",
                    CompanionFilesView(companion_id = "hazel", shared_by = by, loaded = loaded, loading_more = loadingMore, supported = supported,
                        has_more = more, files = files, error = error), null)))
            }
            compose.waitForIdle()
        }
    }
}
