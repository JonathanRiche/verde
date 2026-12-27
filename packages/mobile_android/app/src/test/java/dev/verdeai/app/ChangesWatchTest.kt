package dev.verdeai.app

import android.os.Looper
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.lifecycle.ViewModel
import androidx.lifecycle.ViewModelProvider
import androidx.lifecycle.ViewModelStore
import dev.verdeai.core.*
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.asCoroutineDispatcher
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.withContext
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import org.junit.After
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

/** The host refreshes the workspace whose Changes list is open: leaving that screen must always end it. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35])
class ChangesWatchTest {
    @get:Rule val compose = createComposeRule()
    private val models = ViewModelStore()
    private val core = Executors.newSingleThreadExecutor()
    private val connection = Connection()

    /** Like a real host: every event runs on its one core thread. */
    private inner class Connection : ExplorerConnection {
        private val dispatcher = core.asCoroutineDispatcher()
        val events = CopyOnWriteArrayList<Event>()
        override val views = MutableStateFlow<Map<String, JsonElement>>(emptyMap())
        override suspend fun query(selector: String): JsonElement = JsonObject(emptyMap())
        override suspend fun send(event: (Long, Long) -> Event) { withContext(dispatcher) { events.add(event(0, 0)) } }
        val watch get() = events.map { when (it) { is EventWorkspaceChangesOpen -> "open"; is EventWorkspaceChangesClose -> "close"; else -> "other" } }
    }

    private fun model(connect: suspend () -> ExplorerConnection?): ExplorerModel = compose.runOnUiThread {
        ViewModelProvider(models, object : ViewModelProvider.Factory {
            @Suppress("UNCHECKED_CAST")
            override fun <T : ViewModel> create(modelClass: Class<T>): T = ExplorerModel("w", connect) as T
        })[ExplorerModel::class.java]
    }

    private fun await(condition: () -> Boolean) = compose.waitUntil(5000) { shadowOf(Looper.getMainLooper()).idle(); condition() }

    @After fun cleanup() {
        try { compose.runOnUiThread { models.clear() } } finally { core.shutdownNow() }
    }

    @Test fun closingTheAppWhileChangesIsStillConnectingDoesNotCrash() {
        val host = CompletableDeferred<ExplorerConnection?>()
        val model = model { host.await() }
        compose.runOnUiThread {
            model.openChanges()
            // The activity ends with the screen still up, so the model goes before the screen does.
            models.clear()
            model.closeChanges()
            host.complete(connection)
        }
        shadowOf(Looper.getMainLooper()).idle()
        core.submit {}.get(5, TimeUnit.SECONDS)
        assertEquals(emptyList<String>(), connection.watch)
    }

    @Test fun leavingChangesStopsTheWatchEvenWhileTheHostIsBusy() {
        val model = model { connection }
        compose.runOnUiThread { model.openChanges() }
        await { connection.watch == listOf("open") }
        val busy = CountDownLatch(1)
        core.execute { busy.await(5, TimeUnit.SECONDS) }
        try {
            // Back: the screen closes the watch and its model is cleared right after.
            compose.runOnUiThread { model.closeChanges(); models.clear() }
        } finally { busy.countDown() }
        await { connection.watch.size > 1 }
        assertEquals(listOf("open", "close"), connection.watch)
    }

    @Test fun endingTheActivityOnChangesStopsTheWatchOnce() {
        val model = model { connection }
        compose.runOnUiThread { model.openChanges() }
        await { connection.watch == listOf("open") }
        compose.runOnUiThread { models.clear(); model.closeChanges() }
        await { connection.watch.size > 1 }
        core.submit {}.get(5, TimeUnit.SECONDS)
        assertEquals(listOf("open", "close"), connection.watch)
    }
}
