package dev.verdeai.app

import android.app.ActivityManager
import android.app.ApplicationExitInfo
import android.content.ContentResolver
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.provider.DocumentsContract
import android.provider.OpenableColumns
import android.system.ErrnoException
import android.system.Os
import android.system.OsConstants
import dev.verdeai.core.*
import kotlinx.coroutines.*
import kotlinx.coroutines.flow.*
import kotlinx.serialization.Serializable
import kotlinx.serialization.decodeFromString
import kotlinx.serialization.encodeToString
import java.io.File
import java.io.FileOutputStream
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
    /** Returns once everything written to [output] is stored; throws when it couldn't be. */
    fun sync(output: OutputStream)
    fun release(uri: Uri)
    /** True only for a document that certainly holds nothing; may throw. */
    fun empty(uri: Uri): Boolean
    fun delete(uri: Uri)
}

internal class AndroidDownloadTargets(private val resolver: ContentResolver) : DownloadTargets {
    private val access = Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION
    override fun keep(uri: Uri) = resolver.takePersistableUriPermission(uri, access)
    override fun open(uri: Uri): OutputStream = resolver.openOutputStream(uri, "wt") ?: throw IOException("unwritable")
    /** Shared storage and SD cards accept writes they have no room for, and only say so here. */
    override fun sync(output: OutputStream) {
        val file = (output as? FileOutputStream) ?: return
        try { Os.fsync(file.fd) }
        // A pipe to a provider that stores the file itself, for example in a cloud.
        catch (e: ErrnoException) { if (e.errno != OsConstants.EINVAL && e.errno != OsConstants.EROFS) throw IOException("sync", e) }
    }
    override fun release(uri: Uri) = resolver.releasePersistableUriPermission(uri, access)
    /** Some providers report 0 for a size they don't know, so a first byte must be missing as well. */
    override fun empty(uri: Uri): Boolean {
        val size = resolver.query(uri, arrayOf(OpenableColumns.SIZE), null, null, null)?.use { if (it.moveToFirst() && !it.isNull(0)) it.getLong(0) else null }
        return size == 0L && resolver.openInputStream(uri)?.use { it.read() } == -1
    }
    override fun delete(uri: Uri) { DocumentsContract.deleteDocument(resolver, uri) }
}

/**
 * What the app remembers of a download, next to its partial file, so it goes on after the process
 * ended. App-private, excluded from backup, never logged, and gone once the file is saved.
 */
@Serializable internal data class DownloadRecord(val id: String,
    /** Only to open the file's screen from a notification. */
    val workspaceId: String,
    val path: String, val name: String, val destination: String,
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
    /**
     * A download ended ([DownloadPhase.Saved], Failed or SaveFailed) and no screen in front shows it.
     * A saved one stays in [items] until somebody [took][take] it over to tell the user.
     */
    private val ended: (FileDownload) -> Unit = {},
    /** What was told about this download's end no longer holds: it runs again, or is gone. */
    private val outdated: (id: String) -> Unit = {},
) {
    private class Item(val hostId: String, val record: DownloadRecord) {
        /** The record is on disk; nothing starts before. */
        var written = false
        /** This connection's core has it. */
        var started = false
        /** Asked for by a tap, with no byte yet. If the pairing turns out to be over, the user hears why. */
        var fresh = false
        /** It was refused for that reason, and waits for Retry. */
        var refused = false
        var export: Job? = null
    }
    private val records = LinkedHashMap<String, Item>()
    private val mutableItems = MutableStateFlow<Map<String, FileDownload>>(emptyMap())
    val items: StateFlow<Map<String, FileDownload>> = mutableItems.asStateFlow()
    /** At least one download still has something to do. */
    val active: StateFlow<Boolean> = items.map { all -> all.values.any { it.phase.running } }
        .stateIn(scope, SharingStarted.Eagerly, false)
    private val mutableBackground = MutableStateFlow(false)
    /** The system lets verde continue in the background: hosts stay connected ([CallAwareSignals]). */
    val background: StateFlow<Boolean> = mutableBackground.asStateFlow()
    private val finished = HashMap<String, Pair<String, DownloadRecord>>()
    private val mutableRequested = MutableStateFlow<String?>(null)
    /** The download whose notification was tapped, until its file's screen opens. */
    val requested: StateFlow<String?> = mutableRequested.asStateFlow()
    private val followed = HashMap<String, Job>()
    private val watching = HashMap<String, Int>()
    private var hosts: HostsModel? = null
    private val restored = scope.async {
        val saved = try { withContext(io) {
            val stopped = userStopped()
            val expired = ArrayList<DownloadRecord>()
            val kept = store.restore(expired = expired::add)
            expired.map { it.destination }.toSet().minus(kept.values.flatten().map { it.destination }.toSet()).forEach { drop(Uri.parse(it)) }
            kept.flatMap { (hostId, list) -> list.map { record ->
                val now = if (stopped && !record.stopped) record.copy(stopped = true) else record
                // On a full phone it is still stopped now; only the next start doesn't know.
                if (now !== record) try { store.put(hostId, now) } catch (_: Exception) { }
                Triple(hostId, now, store.files(hostId).resume(record.id))
            } }
        } } catch (e: CancellationException) { throw e } catch (_: Exception) { emptyList() }
        saved.forEach { (hostId, record, partial) ->
            add(hostId, record).written = true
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
    val pausesInBackground get() = !background.value && unfinished().isNotEmpty()

    /** Downloads with bytes still to come. */
    fun unfinished() = mutableItems.value.values.filter { it.phase.running && it.phase != DownloadPhase.Saving }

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

    fun start(hostId: String, workspaceId: String, path: String, name: String, destination: Uri) {
        scope.launch {
            restored.await()
            val record = DownloadRecord(UUID.randomUUID().toString(), workspaceId, path, name, destination.toString())
            val item = add(hostId, record).also { it.fresh = true }
            // An earlier attempt at this file that already ended makes room for the new one.
            records.values.filter { it !== item && it.hostId == hostId && it.record.path == path && !running(it.record.id) }.forEach { discard(it) }
            if (!write(item)) return@launch
            hand(item)
        }
    }

    fun retry(id: String) {
        val item = records[id] ?: return
        val now = mutableItems.value[id] ?: return
        when (now.phase) {
            DownloadPhase.SaveFailed -> export(item)
            DownloadPhase.Failed -> {
                update(id) { it.copy(phase = if (it.received > 0) DownloadPhase.Reconnecting else DownloadPhase.Waiting, message = null, waitingFor = null) }
                val known = core(item)?.downloads?.value?.items.orEmpty().any { it.download_id == id && it.state == DownloadState.failed }
                if (known) {
                    item.started = true
                    tapped()
                    intent(item) { n, w, intent -> EventDownloadRetry(now_ms = n, wall_time_ms = w, intent_id = intent, download_id = id) }
                } else scope.launch {
                    val next = Item(item.hostId, item.record.copy(stopped = false)).also { it.fresh = item.fresh }
                    records[id] = next
                    // Always: the first attempt may have failed for want of space to write it.
                    if (!write(next)) return@launch
                    hand(next)
                }
            }
            else -> Unit
        }
    }

    /** After a tap: asks for a job and hands the download to its host. */
    private fun hand(item: Item) {
        if (gone(core(item))) refuse(item) else tapped()
        follow(item.hostId)
    }

    /**
     * Puts the record on disk before anything else happens; false when that isn't possible or the user
     * cancelled meanwhile. Cancel deletes what is on disk at that moment, so a record written after it
     * has to go too, or the download would come back at the next start.
     */
    private suspend fun write(item: Item): Boolean {
        val written = withContext(io) {
            try { targets.keep(Uri.parse(item.record.destination)) } catch (_: Exception) { /* Some providers grant access only while verde runs. */ }
            try { store.put(item.hostId, item.record); true } catch (_: Exception) { false }
        }
        val now = records[item.record.id]
        if (now == null) clean(item)
        if (now !== item) return false
        item.written = written
        if (!written) fail(item.record.id, "The phone couldn't save this file. Free up some space, then try again.")
        return written
    }

    /** Ends the download and deletes its bytes and the empty document made for it. */
    fun cancel(id: String) { records[id]?.let { discard(it) } }
    fun cancelRunning() = records.values.filter { running(it.record.id) }.forEach { discard(it) }

    /** The picked place couldn't be written: the finished file goes to another one instead. */
    fun saveTo(id: String, destination: Uri) {
        val item = records[id] ?: return
        if (mutableItems.value[id]?.phase != DownloadPhase.SaveFailed) return
        val old = item.record.destination
        val next = Item(item.hostId, item.record.copy(destination = destination.toString())).also { it.started = item.started; it.written = true }
        records[id] = next
        val needed = old == next.record.destination || shared(id, old)
        update(id) { it.copy(phase = DownloadPhase.Saving, message = null) }
        scope.launch {
            withContext(io) {
                try { targets.keep(destination) } catch (_: Exception) { }
                // The copy goes on without it: only another restart would try the old place again.
                try { store.put(next.hostId, next.record) } catch (_: Exception) { }
                if (!needed) drop(Uri.parse(old))
            }
            if (records[id] === next) export(next) else if (records[id] == null) clean(next)
        }
    }

    /** True for the one caller that tells the user this download was saved; nobody else will. */
    fun take(id: String): Boolean {
        if (mutableItems.value[id]?.phase != DownloadPhase.Saved) return false
        mutableItems.update { it - id }
        return true
    }

    fun request(id: String) { mutableRequested.value = id }

    /** The host and file of a tapped notification; null once the download is gone. */
    suspend fun target(id: String): Pair<String, DownloadRecord>? {
        ready()
        return records[id]?.let { it.hostId to it.record } ?: finished[id]
    }
    fun requestDone(id: String) { mutableRequested.compareAndSet(id, null) }

    /** While a file's screen is in front it shows the result itself. */
    suspend fun watch(hostId: String?, path: String?): Nothing {
        val key = "$hostId\u0000$path"
        watching[key] = (watching[key] ?: 0) + 1
        try { awaitCancellation() } finally { watching[key] = (watching[key] ?: 1) - 1 }
    }

    fun watched(hostId: String, path: String) = (watching["$hostId\u0000$path"] ?: 0) > 0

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
        if (after.phase.running && !before.phase.running) outdated(id)
        if (announce && after.phase != before.phase && !after.phase.running && !watched(after.hostId, after.path)) ended(after)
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
                // A host that can't be opened now is still paired: its downloads wait for the next try.
                val core = try { model.core(hostId) } catch (e: CancellationException) { throw e } catch (_: Exception) { return@collectLatest }
                if (core == null) { ofHost(hostId).forEach(::forget); return@collectLatest }
                ofHost(hostId).forEach { it.started = false }
                coroutineScope {
                    // Pairing again keeps the core, so this goes on after the pairing is over.
                    launch { core.hosts.map(::auth).distinctUntilChanged().collect { auth ->
                        if (auth in GONE) lose(hostId)
                        else if (auth != null && auth != "loading") launch { begin(hostId, core) }
                    } }
                    core.downloads.collect { view -> if (gone(core)) lose(hostId) else view?.items.orEmpty().forEach { apply(hostId, it) } }
                }
            }
        }
    }

    private fun auth(hosts: HostsQuery?) = hosts?.data?.items?.firstOrNull()?.auth_state
    private fun gone(core: CoreHost?) = auth(core?.hosts?.value) in GONE

    /** The pairing is over: everything from that host goes, also finished files that wait for another place. */
    private fun lose(hostId: String) = ofHost(hostId).forEach { item ->
        if (item.refused) return@forEach
        // Never handed over, so there is nothing to delete, only a tap to answer.
        if (item.fresh && !item.started) { if (item.written && running(item.record.id)) refuse(item) } else forget(item)
    }

    private fun refuse(item: Item) {
        item.refused = true
        fail(item.record.id, "This phone has to pair with the host again before it can download files. Pair again, then retry.")
    }

    private fun ofHost(hostId: String) = records.values.filter { it.hostId == hostId }

    /** Hands this host's downloads that the core doesn't know yet to it, with what is already on disk. */
    private suspend fun begin(hostId: String, core: CoreHost) {
        for (item in ofHost(hostId)) {
            val id = item.record.id
            if (item.started || !item.written || !running(id)) continue
            item.started = true
            item.fresh = false
            // Of an earlier process: its notification may still be there.
            outdated(id)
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
        // Cancelled or replaced meanwhile.
        if (records[item.record.id] !== item) return
        item.started = false
        fail(item.record.id, error)
    }

    /** Tells the core to let go of a download. If it doesn't know it any more, that is as good. */
    private fun release(item: Item, cancel: Boolean) {
        val core = core(item) ?: return
        val id = item.record.id
        scope.launch {
            try {
                if (cancel) core.send { n, w -> EventDownloadCancel(now_ms = n, wall_time_ms = w, intent_id = UUID.randomUUID().toString(), download_id = id) }
                core.send { n, w -> EventDownloadDismiss(now_ms = n, wall_time_ms = w, intent_id = UUID.randomUUID().toString(), download_id = id) }
            } catch (e: CancellationException) { throw e } catch (_: Exception) { }
        }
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
        if (core.state == DownloadState.failed && core.error?.retryable != true) clean(item)
    }

    /** Copies the finished file to the picked document. The private copy goes only after that worked. */
    private fun export(item: Item) {
        val id = item.record.id
        if (item.export?.isActive == true || records[id] !== item) return
        update(id) { it.copy(phase = DownloadPhase.Saving, waitingFor = null, message = null) }
        val destination = Uri.parse(item.record.destination)
        item.export = scope.launch {
            val source = store.files(item.hostId).file(id)
            val problem = withContext(io) { copy(source, destination) }
            if (records[id] !== item) return@launch
            if (problem != null) {
                update(id) { it.copy(phase = DownloadPhase.SaveFailed, retryable = true, canResume = true,
                    message = if (problem.isFull()) "The file is downloaded, but saving it needs another ${entrySize(source.length())} of free space. Free up some space or choose another place."
                        else "The file is downloaded, but it couldn't be saved in the place you chose. Choose another place.") }
                return@launch
            }
            records.remove(id)
            finished[id] = item.hostId to item.record
            withContext(io + NonCancellable) {
                store.remove(item.hostId, id)
                try { targets.release(destination) } catch (_: Exception) { }
            }
            if (item.started) release(item, cancel = false)
            update(id) { it.copy(phase = DownloadPhase.Saved) }
        }
    }

    /** Returns why it failed, or null. The document never keeps half of the file. */
    private suspend fun copy(source: File, destination: Uri): Exception? {
        var opened = false
        try {
            targets.open(destination).use { output ->
                opened = true
                source.inputStream().use { input ->
                    val buffer = ByteArray(256 * 1024)
                    var copied = 0L
                    while (true) {
                        currentCoroutineContext().ensureActive()
                        val count = input.read(buffer)
                        if (count < 0) break
                        output.write(buffer, 0, count)
                        copied += count
                    }
                    if (copied != source.length()) throw IOException("short_copy")
                    output.flush()
                    targets.sync(output)
                }
            }
            return null
        } catch (e: Exception) {
            // Emptying it also lets Cancel delete it. A document that never opened may still hold the user's own content.
            if (opened) try { targets.open(destination).close() } catch (_: Exception) { }
            if (e is CancellationException) throw e
            return e
        }
    }

    private fun Throwable.isFull(): Boolean = generateSequence(this) { it.cause }.take(8).any { it is ErrnoException && it.errno == OsConstants.ENOSPC }

    /** The user ended it: stop the core's work, then remove every trace. */
    private fun discard(item: Item) {
        if (item.started) release(item, cancel = true)
        forget(item)
    }

    /** Removes the private file, the record and the document that never got its content. */
    private fun forget(item: Item) {
        val id = item.record.id
        if (records[id] !== item) return
        records.remove(id)
        outdated(id)
        item.export?.cancel()
        mutableItems.update { it - id }
        clean(item)
    }

    /** Deletes what a download left on disk. */
    private fun clean(item: Item) {
        val record = item.record
        val needed = shared(record.id, record.destination)
        scope.launch(io) {
            item.export?.join()
            store.remove(item.hostId, record.id)
            if (!needed) drop(Uri.parse(record.destination))
        }
    }

    /** The user may have picked the same document for another download. */
    private fun shared(id: String, destination: String) = records.values.any { it.record.id != id && it.record.destination == destination }

    /** Deletes the document only while it is empty: the picker also offers to overwrite a file the user already had. */
    private fun drop(destination: Uri) {
        try { if (targets.empty(destination)) targets.delete(destination) } catch (_: Exception) { }
        try { targets.release(destination) } catch (_: Exception) { }
    }

    companion object {
        /** The pairing is over, so what came from that host goes. */
        private val GONE = HostsModel.WIPED + "repair_required"

        fun create(context: Context, scope: CoroutineScope, tapped: () -> Unit, ended: (FileDownload) -> Unit, outdated: (String) -> Unit) = DownloadCenter(
            DownloadStore(File(context.noBackupFilesDir, "downloads")), AndroidDownloadTargets(context.contentResolver), scope,
            userStopped = { stoppedByUser(context) }, tapped = tapped, ended = ended, outdated = outdated)

        /**
         * Stop in the system's list of active apps (or Force stop) kills the process without a word to
         * the job. Swiping verde away and apps that clean up the background have the same reason, but
         * don't mean the download is unwanted.
         */
        private fun stoppedByUser(context: Context): Boolean {
            if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) return false
            val last = context.getSystemService(ActivityManager::class.java)?.getHistoricalProcessExitReasons(null, 0, 1)?.firstOrNull() ?: return false
            return stoppedByUser(last.reason, last.description)
        }
        internal fun stoppedByUser(reason: Int, description: String?) =
            reason == ApplicationExitInfo.REASON_USER_REQUESTED && listOf("remove task", "kill background").none { description?.contains(it) == true }
    }
}
