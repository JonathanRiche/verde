package dev.verdeai.app

import dev.verdeai.core.*
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.serialization.Serializable
import kotlinx.serialization.decodeFromString
import kotlinx.serialization.encodeToString

/** Last live core projections for one host, shown only until that host's core has synced. */
@Serializable
internal data class CachedViews(val version: Int = 1, val saved_at_ms: Long, val home: HomeView, val workspaces: WorkspacesView)

/**
 * Warm-start cache in its own encrypted, no-backup store. Content (titles, paths) is never
 * logged. Sign-out and removal clear it; unreadable or oversized entries are discarded.
 */
internal class ViewCache(private val store: SecureStore) {
    private val lock = Mutex()
    suspend fun load(hostId: String): CachedViews? = try {
        val raw = store.get(key(hostId)) ?: return null
        withContext(Dispatchers.Default) {
            CoreJson.decodeFromString<CachedViews>(raw).takeIf { it.version == 1 }
        }
    } catch (e: CancellationException) { throw e } catch (_: Exception) { null }

    /**
     * Returns false when [allowed] no longer holds, the bounded copy is still too large, or the
     * store rejects it. Writes and [clear] are serialized, so a save that races sign-out either
     * observes the wipe in [allowed] or lands before the clear that removes it.
     */
    suspend fun save(hostId: String, views: CachedViews, allowed: () -> Boolean = { true }): Boolean = try {
        val encoded = withContext(Dispatchers.Default) { encodeFitting(views) } ?: return false
        lock.withLock { if (!allowed()) false else { store.put(key(hostId), encoded); true } }
    } catch (e: CancellationException) { throw e } catch (_: Exception) { false }

    suspend fun clear(hostId: String) {
        try { lock.withLock { store.delete(key(hostId)) } } catch (e: CancellationException) { throw e } catch (_: Exception) { }
    }

    private fun encodeFitting(views: CachedViews): String? {
        val initial = CoreJson.encodeToString(bounded(views))
        if (initial.length <= MAX_BYTES) return initial
        // Large hosts (many workspaces/threads) still need a warm-start sidebar cache:
        // drop redundant history/repositories first, then trim closed and older threads.
        val emptyHistory = views.workspaces.history.copy(items = emptyList(), next_cursor = null)
        val openFirst = views.workspaces.items.sortedWith(compareByDescending<Workspace> { it.open }.thenBy { it.recency_rank })
        for ((maxWorkspaces, maxThreads) in COMPACT_STEPS) {
            val compacted = views.copy(
                home = views.home.copy(items = views.home.items.take(MAX_ITEMS)),
                workspaces = views.workspaces.copy(
                    items = openFirst.take(maxWorkspaces).map { ws ->
                        val openIds = ws.panes.mapNotNull { it.thread_id }.toSet()
                        val keptThreads = if (!ws.open) emptyList() else {
                            val openThreads = ws.threads.filter { !it.archived && it.thread_id in openIds }
                            val others = ws.threads.filter { !it.archived && it.thread_id !in openIds }
                            (openThreads + others).take(maxThreads)
                        }
                        ws.copy(
                            panes = if (ws.open) ws.panes.take(maxThreads) else emptyList(),
                            threads = keptThreads,
                            repositories = emptyList(),
                        )
                    },
                    history = emptyHistory,
                ),
            )
            val candidate = CoreJson.encodeToString(compacted)
            if (candidate.length <= MAX_BYTES) return candidate
        }
        return null
    }

    private fun bounded(views: CachedViews) = views.copy(
        home = views.home.copy(items = views.home.items.take(MAX_ITEMS)),
        workspaces = views.workspaces.copy(
            items = views.workspaces.items.take(MAX_ITEMS).map { it.copy(panes = it.panes.take(MAX_ITEMS), threads = it.threads.take(MAX_ITEMS)) },
            history = views.workspaces.history.copy(items = views.workspaces.history.items.take(MAX_ITEMS), next_cursor = null)))

    companion object {
        const val MAX_BYTES = 512 * 1024
        const val MAX_ITEMS = 200
        private val COMPACT_STEPS = listOf(200 to 60, 100 to 30, 50 to 15, 25 to 8, 12 to 4)
        fun key(hostId: String) = "android/1/views/$hostId"
    }
}
