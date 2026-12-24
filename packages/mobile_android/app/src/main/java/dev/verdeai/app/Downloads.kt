package dev.verdeai.app

import android.app.ActivityManager
import android.app.ApplicationExitInfo
import android.content.ContentResolver
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.provider.DocumentsContract
import dev.verdeai.core.*
import kotlinx.coroutines.*
import kotlinx.coroutines.flow.*
import kotlinx.serialization.Serializable
import kotlinx.serialization.decodeFromString
import kotlinx.serialization.encodeToString
import java.io.File
import java.io.IOException
import java.io.OutputStream
import java.util.UUID

internal enum class DownloadPhase {
    Waiting, Downloading, Reconnecting,
    /** Every byte is on the phone and is being copied to the place the user picked. */
    Saving,
    Saved, Failed,
    /** Complete, but the picked place can't be written; the private copy is kept. */
    SaveFailed;
    val running get() = this == Waiting || this == Downloading || this == Reconnecting || this == Saving
}

/** One download as the file screen and the notification show it. */
internal data class FileDownload(
    val id: String,
    val hostId: String,
    val path: String,
    val name: String,
    val phase: DownloadPhase = DownloadPhase.Waiting,
    val received: Long = 0,
    val total: Long? = null,
    val waitingFor: DownloadWaiting? = null,
    val message: String? = null,
    val retryable: Boolean = false,
    val canResume: Boolean = false,
) {
    val fraction: Float? get() = total?.takeIf { it > 0 }?.let { (received.toDouble() / it).coerceIn(0.0, 1.0).toFloat() }
}

/** The document the user picked in the system file picker. Injected so tests need no provider. */
internal interface DownloadTargets {
    /** Keeps access after the activity (which received the grant) is gone. */
    fun keep(uri: Uri)
    fun open(uri: Uri): OutputStream
    fun release(uri: Uri)
    fun delete(uri: Uri)
}

internal class AndroidDownloadTargets(private val resolver: ContentResolver) : DownloadTargets {
    private val access = Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION
    override fun keep(uri: Uri) = resolver.takePersistableUriPermission(uri, access)
    override fun open(uri: Uri): OutputStream = resolver.openOutputStream(uri, "wt") ?: throw IOException("unwritable")
    override fun release(uri: Uri) = resolver.releasePersistableUriPermission(uri, access)
    override fun delete(uri: Uri) { DocumentsContract.deleteDocument(resolver, uri) }
}

/**
 * What the app remembers of a download, next to its partial file, so it goes on after the process
 * ended. App-private, excluded from backup, never logged, and gone once the file is saved.
 */
@Serializable internal data class DownloadRecord(val id: String, val path: String, val name: String, val destination: String,
    /** The user stopped verde while this ran: it waits for Retry instead of going on by itself. */
    val stopped: Boolean = false)

/** `<root>/<host>/`: partial files ([DownloadFiles]) and one record each. */
internal class DownloadStore(private val root: File) {
    private val hosts = HashMap<String, DownloadFiles>()
    private fun dir(hostId: String): File { require(hostId.matches(HOST)) { "invalid_host_id" }; return File(root, hostId) }
    /** One instance per host, shared by reopened connections, so two never write the same file. */
    @Synchronized fun files(hostId: String): DownloadFiles = hosts.getOrPut(hostId) { DownloadFiles(dir(hostId)) }

    fun put(hostId: String, record: DownloadRecord) {
        val dir = dir(hostId).apply { mkdirs() }
        val temporary = File(dir, record.id + ".tmp")
        temporary.writeText(CoreJson.encodeToString(record))
        if (!temporary.renameTo(File(dir, record.id + RECORD))) throw IOException("download_record")
    }

    fun remove(hostId: String, id: String) {
        File(dir(hostId), id + RECORD).delete()
        files(hostId).delete(id)
    }

    /**
     * Every remembered download by host. Files without a record are deleted, and so are downloads
     * nobody came back to within [KEEP_MS]; [expired] gets those.
     */
    fun restore(now: Long = System.currentTimeMillis(), expired: (DownloadRecord) -> Unit = {}): Map<String, List<DownloadRecord>> = root.listFiles().orEmpty().filter { it.isDirectory && it.name.matches(HOST) }.associate { dir ->
        val records = dir.listFiles().orEmpty().filter { it.name.endsWith(RECORD) }.mapNotNull { file ->
            try { CoreJson.decodeFromString<DownloadRecord>(file.readText()).takeIf { it.id + RECORD == file.name && it.id.matches(DownloadFiles.ID) } }
            catch (_: Exception) { null }
        }.filter { record ->
            val touched = dir.listFiles().orEmpty().filter { it.name.substringBeforeLast('.') == record.id }.maxOf { it.lastModified() }
            (now - touched <= KEEP_MS).also { if (!it) expired(record) }
        }
        val kept = records.map { it.id }.toSet()
        dir.listFiles().orEmpty().filter { it.name.substringBeforeLast('.') !in kept || it.name.endsWith(".tmp") }.forEach { it.delete() }
        if (records.isEmpty()) dir.delete()
        dir.name to records
    }.filterValues { it.isNotEmpty() }

    internal companion object {
        const val RECORD = ".json"
        const val KEEP_MS = 7L * 24 * 60 * 60 * 1000
        val HOST = Regex("[A-Za-z0-9_-]{1,128}")
    }
}

/**
 * Downloads to a place the user picked, for the whole process: they outlive the file's screen, the
 * activity and a reopened host. The core decides about resuming, retrying and failing; this keeps
 * the user's choice of destination, copies the finished file there, and tells the rest of the app.
 */
internal class DownloadCenter(
    private val store: DownloadStore,
    private val targets: DownloadTargets,
    private val scope: CoroutineScope,
    private val io: CoroutineDispatcher = Dispatchers.IO,
    /** The last process ended because the user stopped verde. */
    private val userStopped: () -> Boolean = { false },
    /** The user just tapped Download or Retry: the only moment a background job may be asked for. */
    private val tapped: () -> Unit = {},
    /** A download ended ([DownloadPhase.Saved], Failed or SaveFailed); with true its screen is open and shows it. */
    private val ended: (FileDownload, Boolean) -> Unit = { _, _ -> },
) {
    private class Item(val hostId: String, val record: DownloadRecord) { var started = false; var export: Job? = null }
    private val records = LinkedHashMap<String, Item>()
    private val mutableItems = MutableStateFlow<Map<String, FileDownload>>(emptyMap())
    val items: StateFlow<Map<String, FileDownload>> = mutableItems.asStateFlow()
    /** At least one download still has something to do. */
    val active: StateFlow<Boolean> = items.map { all -> all.values.any { it.phase.running } }
        .stateIn(scope, SharingStarted.Eagerly, false)
    private val mutableBackground = MutableStateFlow(false)
    /** The system lets verde continue in the background: hosts stay connected ([CallAwareSignals]). */
    val background: StateFlow<Boolean> = mutableBackground.asStateFlow()
    private val followed = HashMap<String, Job>()
    private val watching = HashMap<String, Int>()
    private var hosts: HostsModel? = null
    private val restored = scope.async {
        val saved = try { withContext(io) {
            val stopped = userStopped()
            store.restore(expired = { drop(Uri.parse(it.destination)) }).flatMap { (hostId, list) -> list.map { record ->
                val now = if (stopped && !record.stopped) record.copy(stopped = true).also { store.put(hostId, it) } else record
                Triple(hostId, now, store.files(hostId).resume(record.id))
            } }
        } } catch (e: CancellationException) { throw e } catch (_: Exception) { emptyList() }
        saved.forEach { (hostId, record, partial) ->
            add(hostId, record)
            update(record.id, announce = false) {
                val known = it.copy(received = partial?.received ?: 0, total = partial?.total)
                if (!record.stopped) known
                else known.copy(phase = DownloadPhase.Failed, message = "The download was stopped.", retryable = true, canResume = partial != null)
            }
        }
    }

    /** Returns once the downloads of an earlier process are known. */
    suspend fun ready() { restored.join() }

    /** The private partial files a host's connection writes to. */
    fun files(hostId: String): DownloadFiles = store.files(hostId)

    /** Something is still arriving, and no job lets it go on once verde is left. */
    val pausesInBackground get() = !background.value && mutableItems.value.values.any { it.phase.running && it.phase != DownloadPhase.Saving }

    fun setBackground(running: Boolean) { mutableBackground.value = running }

    /** False once verde was swiped away: its host connections are closed, so nothing can arrive. */
    val attached get() = hosts != null

    /** The activity's hosts are here: continue what an earlier activity or process left. */
    fun attach(model: HostsModel) {
        if (hosts === model) return
        hosts = model
        followed.values.forEach { it.cancel() }; followed.clear()
        scope.launch {
            restored.await()
            val known = model.state.first { !it.loading }.rows.map { it.saved.id }.toSet()
            if (hosts !== model) return@launch
            records.values.filter { it.hostId !in known }.forEach { forget(it) }
            records.values.map { it.hostId }.toSet().forEach(::follow)
        }
    }

    fun detach(model: HostsModel) {
        if (hosts !== model) return
        hosts = null
        followed.values.forEach { it.cancel() }; followed.clear()
        records.values.forEach { item ->
            item.started = false
            update(item.record.id) { if (it.phase.running && it.phase != DownloadPhase.Saving) it.copy(phase = DownloadPhase.Waiting, waitingFor = DownloadWaiting.app) else it }
        }
    }

    /** The newest download of this file, if it has one. */
    fun of(hostId: String?, path: String?): Flow<FileDownload?> =
        items.map { all -> all.values.lastOrNull { it.hostId == hostId && it.path == path } }.distinctUntilChanged()

    fun start(hostId: String, path: String, name: String, destination: Uri) {
        scope.launch {
            restored.await()
            val record = DownloadRecord(UUID.randomUUID().toString(), path, name, destination.toString())
            val item = add(hostId, record)
            // An earlier attempt at this file that already ended makes room for the new one.
            records.values.filter { it !== item && it.hostId == hostId && it.record.path == path && !running(it.record.id) }.forEach { discard(it) }
            try {
                withContext(io) {
                    try { targets.keep(destination) } catch (_: Exception) { /* Some providers grant access only while verde runs. */ }
                    store.put(hostId, record)
                }
            } catch (e: CancellationException) { throw e }
            catch (_: Exception) {
                fail(record.id, "The phone couldn't save this file. Free up some space, then try again.")
                return@launch
            }
            if (records[record.id] !== item) return@launch
            tapped()
            follow(hostId)
        }
    }

    fun retry(id: String) {
        val item = records[id] ?: return
        val now = mutableItems.value[id] ?: return
        when (now.phase) {
            DownloadPhase.SaveFailed -> export(item)
            DownloadPhase.Failed -> {
                update(id) { it.copy(phase = if (it.received > 0) DownloadPhase.Reconnecting else DownloadPhase.Waiting, message = null, waitingFor = null) }
                val known = core(item)?.downloads?.value?.items.orEmpty().any { it.download_id == id }
                tapped()
                if (item.started && known) intent(item) { n, w, intent -> EventDownloadRetry(now_ms = n, wall_time_ms = w, intent_id = intent, download_id = id) }
                else scope.launch {
                    val next = Item(item.hostId, item.record.copy(stopped = false))
                    records[id] = next
                    if (item.record.stopped) try { withContext(io) { store.put(next.hostId, next.record) } }
                        catch (e: CancellationException) { throw e } catch (_: Exception) { /* It would only wait for another Retry after a restart. */ }
                    if (records[id] === next) follow(next.hostId)
                }
            }
            else -> Unit
        }
    }

    /** Ends the download and deletes its bytes and the empty document made for it. */
    fun cancel(id: String) { records[id]?.let { discard(it) } }
    fun cancelRunning() = records.values.filter { running(it.record.id) }.forEach { discard(it) }

    /** The picked place couldn't be written: the finished file goes to another one instead. */
    fun saveTo(id: String, destination: Uri) {
        val item = records[id] ?: return
        if (mutableItems.value[id]?.phase != DownloadPhase.SaveFailed) return
        val old = Uri.parse(item.record.destination)
        val next = Item(item.hostId, item.record.copy(destination = destination.toString())).also { it.started = item.started }
        records[id] = next
        update(id) { it.copy(phase = DownloadPhase.Saving, message = null) }
        scope.launch(io) {
            try { targets.keep(destination) } catch (_: Exception) { }
            try { store.put(next.hostId, next.record) } catch (_: Exception) { }
            if (old != destination) drop(old)
            withContext(Dispatchers.Main.immediate) { export(next) }
        }
    }

    /** The screen showed the result. */
    fun shown(id: String) {
        when (mutableItems.value[id]?.phase) {
            DownloadPhase.Saved -> mutableItems.update { it - id }
            DownloadPhase.Failed, DownloadPhase.SaveFailed -> cancel(id)
            else -> Unit
        }
    }

    /** While a file's screen is open it shows the result itself. */
    suspend fun watch(hostId: String?, path: String?): Nothing {
        val key = "$hostId\u0000$path"
        watching[key] = (watching[key] ?: 0) + 1
        try { awaitCancellation() } finally { watching[key] = (watching[key] ?: 1) - 1 }
    }

    private fun watched(hostId: String, path: String) = (watching["$hostId\u0000$path"] ?: 0) > 0

    private fun running(id: String) = mutableItems.value[id]?.phase?.running == true

    private fun add(hostId: String, record: DownloadRecord): Item {
        val item = Item(hostId, record)
        records[record.id] = item
        mutableItems.update { it + (record.id to FileDownload(record.id, hostId, record.path, record.name)) }
        return item
    }

    private fun update(id: String, announce: Boolean = true, change: (FileDownload) -> FileDownload) {
        val before = mutableItems.value[id] ?: return
        val after = change(before)
        if (after == before) return
        mutableItems.update { it + (id to after) }
        if (announce && after.phase != before.phase && !after.phase.running) ended(after, watched(after.hostId, after.path))
    }

    private fun fail(id: String, message: String) = update(id) { it.copy(phase = DownloadPhase.Failed, message = message, retryable = true, waitingFor = null) }

    private fun core(item: Item): CoreHost? = hosts?.currentCoreOrNull(item.hostId)

    /** Follows one host's downloads through every connection the app opens to it. */
    private fun follow(hostId: String) {
        if (followed[hostId]?.isActive == true) {
            // Already connected: only the new download has to be handed over.
            hosts?.currentCoreOrNull(hostId)?.let { core -> scope.launch { begin(hostId, core) } }
            return
        }
        val model = hosts ?: return
        followed[hostId] = scope.launch {
            model.sessionVersions.map { it[hostId] ?: 0 }.distinctUntilChanged().collectLatest {
                val core = try { model.core(hostId) } catch (e: CancellationException) { throw e } catch (_: Exception) { null }
                if (core == null) { ofHost(hostId).forEach(::forget); return@collectLatest }
                ofHost(hostId).forEach { it.started = false }
                val auth = core.hosts.map { q -> q?.data?.items?.firstOrNull()?.auth_state }
                    .first { it != null && it != "loading" }
                if (auth in HostsModel.WIPED) { ofHost(hostId).forEach(::forget); return@collectLatest }
                begin(hostId, core)
                // Signing out or removing the host already deleted the bytes in the core.
                launch { core.hosts.first { q -> q?.data?.items?.firstOrNull()?.auth_state in HostsModel.WIPED }; ofHost(hostId).forEach(::forget) }
                core.downloads.collect { view -> view?.items.orEmpty().forEach { apply(hostId, it) } }
            }
        }
    }

    private fun ofHost(hostId: String) = records.values.filter { it.hostId == hostId }

    /** Hands this host's downloads that the core doesn't know yet to it, with what is already on disk. */
    private suspend fun begin(hostId: String, core: CoreHost) {
        for (item in ofHost(hostId)) {
            val id = item.record.id
            if (item.started || !running(id)) continue
            item.started = true
            val saved = withContext(io) { store.files(hostId).resume(id) }
            if (records[id] !== item || !item.started) continue
            send(item, core) { n, w, intent -> EventDownloadStart(now_ms = n, wall_time_ms = w, intent_id = intent,
                download_id = id, path = item.record.path, transport = DownloadTransport.app, resume = saved) }
        }
    }

    private fun intent(item: Item, event: (Long, Long, String) -> Event) {
        val core = core(item) ?: return
        scope.launch { send(item, core, event) }
    }

    /** Sends one intent; a refused start or retry becomes this download's failure. */
    private suspend fun send(item: Item, core: CoreHost, event: (Long, Long, String) -> Event) {
        val intent = UUID.randomUUID().toString()
        val error = try {
            core.send { n, w -> event(n, w, intent) }
            core.operations.value?.data?.items?.find { it.intent_id == intent }?.takeIf { it.state == "failed" }?.error?.message ?: return
        } catch (e: CancellationException) { throw e }
        catch (_: Exception) { "The host isn't connected. Reconnect, then try again." }
        item.started = false
        fail(item.record.id, error)
    }

    private fun apply(hostId: String, core: Download) {
        val item = records[core.download_id]?.takeIf { it.hostId == hostId && it.started } ?: return
        val now = mutableItems.value[core.download_id] ?: return
        if (now.phase == DownloadPhase.Saving || now.phase == DownloadPhase.Saved || now.phase == DownloadPhase.SaveFailed) return
        when (core.state) {
            DownloadState.finished -> { update(core.download_id) { it.copy(received = core.received, total = core.total) }; export(item) }
            DownloadState.cancelled -> forget(item)
            else -> update(core.download_id) { it.copy(
                phase = when (core.state) {
                    DownloadState.downloading -> DownloadPhase.Downloading
                    DownloadState.reconnecting -> DownloadPhase.Reconnecting
                    DownloadState.failed -> DownloadPhase.Failed
                    else -> DownloadPhase.Waiting
                },
                received = core.received, total = core.total ?: it.total, waitingFor = core.waiting_for,
                message = core.error?.message, retryable = core.error?.retryable == true, canResume = core.can_resume,
            ) }
        }
        // Final (deleted on the host, another host identity): nothing to continue at the next start.
        if (core.state == DownloadState.failed && core.error?.retryable != true) scope.launch(io) {
            store.remove(hostId, core.download_id)
            drop(Uri.parse(item.record.destination))
        }
    }

    /** Copies the finished file to the picked document. The private copy goes only after that worked. */
    private fun export(item: Item) {
        if (item.export?.isActive == true) return
        val id = item.record.id
        update(id) { it.copy(phase = DownloadPhase.Saving, waitingFor = null, message = null) }
        val destination = Uri.parse(item.record.destination)
        item.export = scope.launch {
            val saved = withContext(io) {
                try {
                    val source = store.files(item.hostId).file(id)
                    val size = source.length()
                    val copied = source.inputStream().use { input -> targets.open(destination).use { input.copyTo(it, 256 * 1024) } }
                    copied == size
                } catch (e: CancellationException) { throw e } catch (_: Exception) { false }
            }
            if (records[id] !== item) return@launch
            if (!saved) {
                update(id) { it.copy(phase = DownloadPhase.SaveFailed, retryable = true, canResume = true,
                    message = "The file is downloaded, but it couldn't be saved in the place you chose. Choose another place.") }
                return@launch
            }
            records.remove(id)
            withContext(io + NonCancellable) {
                store.remove(item.hostId, id)
                try { targets.release(destination) } catch (_: Exception) { }
            }
            intent(item) { n, w, intent -> EventDownloadDismiss(now_ms = n, wall_time_ms = w, intent_id = intent, download_id = id) }
            update(id) { it.copy(phase = DownloadPhase.Saved) }
            // Its screen shows the result and clears it; nobody else needs it any more.
            if (!watched(item.hostId, item.record.path)) mutableItems.update { it - id }
        }
    }

    /** The user ended it: stop the core's work, then remove every trace. */
    private fun discard(item: Item) {
        val id = item.record.id
        if (item.started) {
            intent(item) { n, w, intent -> EventDownloadCancel(now_ms = n, wall_time_ms = w, intent_id = intent, download_id = id) }
            intent(item) { n, w, intent -> EventDownloadDismiss(now_ms = n, wall_time_ms = w, intent_id = intent, download_id = id) }
        }
        forget(item)
    }

    /** Removes the private file, the record and the document that never got its content. */
    private fun forget(item: Item) {
        val id = item.record.id
        if (records[id] !== item) return
        records.remove(id)
        item.export?.cancel()
        mutableItems.update { it - id }
        // The user may have picked the same document again for a newer download.
        val shared = records.values.any { it.record.destination == item.record.destination }
        scope.launch(io) {
            item.export?.join()
            store.remove(item.hostId, id)
            if (!shared) drop(Uri.parse(item.record.destination))
        }
    }

    private fun drop(destination: Uri) {
        try { targets.delete(destination) } catch (_: Exception) { }
        try { targets.release(destination) } catch (_: Exception) { }
    }

    companion object {
        fun create(context: Context, scope: CoroutineScope, tapped: () -> Unit, ended: (FileDownload, Boolean) -> Unit) = DownloadCenter(
            DownloadStore(File(context.noBackupFilesDir, "downloads")), AndroidDownloadTargets(context.contentResolver), scope,
            userStopped = { stoppedByUser(context) }, tapped = tapped, ended = ended)

        /**
         * Stop in the system's list of active apps (or Force stop) kills the process without a word to
         * the job. Swiping verde away has the same reason, but doesn't mean the download is unwanted.
         */
        private fun stoppedByUser(context: Context): Boolean {
            if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) return false
            val last = context.getSystemService(ActivityManager::class.java)?.getHistoricalProcessExitReasons(null, 0, 1)?.firstOrNull()
            return last?.reason == ApplicationExitInfo.REASON_USER_REQUESTED && last.description?.contains("remove task") != true
        }
    }
}
