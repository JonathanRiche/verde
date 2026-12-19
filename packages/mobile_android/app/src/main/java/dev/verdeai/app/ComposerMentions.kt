package dev.verdeai.app

import androidx.compose.runtime.compositionLocalOf
import dev.verdeai.core.*
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.decodeFromJsonElement
import kotlinx.serialization.json.jsonObject

/** Stateless `client_core` `@`-mention engine (`mention_search`, `mention_expand`, `mention_parse`). */
internal interface MentionEngine {
    suspend fun search(request: MentionSearchRequest): List<MentionRankedItem>
    suspend fun expand(request: MentionExpandRequest): String
    suspend fun parse(request: MentionParseRequest): List<ParsedMention>
}

internal fun buildMentionSearchSelector(request: MentionSearchRequest): String {
    val fields = CoreJson.encodeToJsonElement(MentionSearchRequest.serializer(), request).jsonObject
    return JsonObject(mapOf("utility" to JsonPrimitive("mention_search")) + fields).toString()
}

internal fun buildMentionExpandSelector(request: MentionExpandRequest): String {
    val fields = CoreJson.encodeToJsonElement(MentionExpandRequest.serializer(), request).jsonObject
    return JsonObject(mapOf("utility" to JsonPrimitive("mention_expand")) + fields).toString()
}

internal fun buildMentionParseSelector(request: MentionParseRequest): String {
    val fields = CoreJson.encodeToJsonElement(MentionParseRequest.serializer(), request).jsonObject
    return JsonObject(mapOf("utility" to JsonPrimitive("mention_parse")) + fields).toString()
}

/** Wraps stateless `renderQuery` calls for `client_core` mention utilities. */
internal class CoreMentionEngine(
    private val query: suspend (String) -> JsonElement?,
) : MentionEngine {
    override suspend fun search(request: MentionSearchRequest): List<MentionRankedItem> {
        return try {
            val raw = query(buildMentionSearchSelector(request)) ?: return emptyList()
            CoreJson.decodeFromJsonElement<MentionSearchQuery>(raw).data?.items.orEmpty()
        } catch (e: CancellationException) {
            throw e
        } catch (_: Exception) {
            emptyList()
        }
    }

    override suspend fun expand(request: MentionExpandRequest): String {
        if (request.chips.isEmpty()) return request.draft
        return try {
            val raw = query(buildMentionExpandSelector(request)) ?: return request.draft
            CoreJson.decodeFromJsonElement<MentionExpandQuery>(raw).data?.text ?: request.draft
        } catch (e: CancellationException) {
            throw e
        } catch (_: Exception) {
            request.draft
        }
    }

    override suspend fun parse(request: MentionParseRequest): List<ParsedMention> {
        if (request.text.isEmpty()) return emptyList()
        return try {
            val raw = query(buildMentionParseSelector(request)) ?: return emptyList()
            CoreJson.decodeFromJsonElement<MentionParseQuery>(raw).data?.mentions.orEmpty()
        } catch (e: CancellationException) {
            throw e
        } catch (_: Exception) {
            emptyList()
        }
    }
}

/** Direct JNI-backed stateless mention engine (safe off the serial core thread). */
internal object JniMentionEngine : MentionEngine {
    private val delegate = CoreMentionEngine { selector ->
        withContext(Dispatchers.Default) {
            CoreJson.parseToJsonElement(JniCoreBridge.renderQuery(selector).decodeToString())
        }
    }

    override suspend fun search(request: MentionSearchRequest): List<MentionRankedItem> = delegate.search(request)
    override suspend fun expand(request: MentionExpandRequest): String = delegate.expand(request)
    override suspend fun parse(request: MentionParseRequest): List<ParsedMention> = delegate.parse(request)
}

private fun isMentionWhitespace(c: Char): Boolean = c == ' ' || c == '\t' || c == '\n' || c == '\r'

private fun isMentionOpeningBoundary(c: Char): Boolean =
    c == '(' || c == '[' || c == '{' || c == '"' || c == '\'' || c == ',' || c == ':'

private fun isMentionClosingBoundary(c: Char): Boolean =
    c == ')' || c == ']' || c == '}' || c == '"' || c == '\'' || c == ',' || c == ';'

/**
 * Detects an active `@query` mention token at [caretUtf16], matching `client_core`'s
 * `mentions.detectTrigger` rules:
 * - `@` must sit at start of draft or immediately after whitespace or opening punctuation.
 * - Ignores emails (`user@example.com`), trailing whitespace, and already-formatted `@[Title](...)`.
 */
internal fun detectMentionTrigger(draft: String, caretUtf16: Int): ComposerToken? {
    if (caretUtf16 <= 0 || caretUtf16 > draft.length) return null
    if (isMentionWhitespace(draft[caretUtf16 - 1])) return null

    var start = caretUtf16
    while (start > 0 && !isMentionWhitespace(draft[start - 1])) start--

    var at = start
    while (at < caretUtf16 && draft[at] != '@') {
        if (!isMentionOpeningBoundary(draft[at])) return null
        at++
    }
    if (at >= caretUtf16 || draft[at] != '@') return null
    if (at > 0 && !isMentionWhitespace(draft[at - 1]) && !isMentionOpeningBoundary(draft[at - 1])) return null

    val query = draft.substring(at + 1, caretUtf16)
    if (query.startsWith("[")) return null

    var end = caretUtf16
    while (end < draft.length && !isMentionWhitespace(draft[end]) && !isMentionClosingBoundary(draft[end])) end++

    return ComposerToken(at, end, query)
}

/** Cross-host mention candidates provided by the shell to every composer (agent chats and companions). */
internal data class MentionCatalog(
    val companions: List<MentionCompanionCandidate> = emptyList(),
    val chats: List<MentionChatCandidate> = emptyList(),
    val showHostLabels: Boolean = false,
    val hostRuntimeIds: Map<String, String> = emptyMap(),
) {
    fun runtimeIdFor(hostId: String?): String? = hostId?.let { hostRuntimeIds[it] }
}

internal val LocalMentionCatalog = compositionLocalOf { MentionCatalog() }

/**
 * Gathers cross-host companions (with thread `last_activity_at_ms`) and cross-workspace/cross-host
 * agent chats from all authorized paired hosts, deduplicating repeated routes to the same daemon.
 */
internal fun buildMentionCatalog(
    devices: DevicesState,
    activeHostId: String? = null,
    activeHostCompanion: CompanionUiState? = null,
): MentionCatalog {
    val runtimeIds = LinkedHashMap<String, String>()
    for (device in devices.devices) {
        val rt = device.view?.runtime_id?.takeIf { it.isNotBlank() }
        if (rt != null) runtimeIds[device.hostId] = rt
    }

    val eligible = pairedDevices(devices.devices).filterNot(::isCompanionHostRevoked)

    fun effectiveCompanions(d: DeviceProjection): CompanionView? =
        d.companions ?: activeHostCompanion?.takeIf { it.hostId == d.hostId }?.view

    fun routeRank(d: DeviceProjection): Int {
        var score = 0
        if (isHostOnlineForCompanions(d, devices.networkAvailable)) score += 8
        if (d.synced) score += 4
        if (effectiveCompanions(d)?.loaded == true) score += 2
        if (d.hostId == activeHostId) score += 1
        return score
    }

    val chosenByCanonical = LinkedHashMap<String, DeviceProjection>()
    for (device in eligible) {
        val canonical = canonicalHostIdOf(device)
        val prev = chosenByCanonical[canonical]
        if (prev == null || routeRank(device) > routeRank(prev)) {
            chosenByCanonical[canonical] = device
        }
    }

    val companions = ArrayList<MentionCompanionCandidate>()
    val chats = ArrayList<MentionChatCandidate>()

    for (device in chosenByCanonical.values) {
        val hostId = device.hostId
        val hostRuntimeId = device.view?.runtime_id?.takeIf { it.isNotBlank() }
        val hostLabel = device.label.ifBlank { device.view?.label.orEmpty() }
        val online = isHostOnlineForCompanions(device, devices.networkAvailable)
        val workspaces = device.workspaces?.items.orEmpty()

        val activityByKey = HashMap<Pair<String, String>, Long>()
        val activityByThread = HashMap<String, Long>()
        for (ws in workspaces) {
            for (t in ws.threads) {
                val ts = t.last_activity_at_ms ?: continue
                if (ts > 0) {
                    activityByKey[ws.workspace_id to t.thread_id] = ts
                    val prev = activityByThread[t.thread_id]
                    if (prev == null || ts > prev) activityByThread[t.thread_id] = ts
                }
            }
        }

        val hostCompanions = effectiveCompanions(device)?.companions.orEmpty()
        val companionThreadIds = HashSet<String>(hostCompanions.size)
        for (c in hostCompanions) {
            if (c.id.isBlank()) continue
            val wsId = c.workspace_id.ifBlank { COMPANIONS_WORKSPACE_ID }
            if (c.thread_id.isNotBlank()) companionThreadIds.add(c.thread_id)
            val lastActive = activityByKey[wsId to c.thread_id]
                ?: activityByThread[c.thread_id]
                ?: c.updated_at_ms.takeIf { it > 0 }
                ?: c.created_at_ms
            companions += MentionCompanionCandidate(
                id = c.id,
                title = c.displayName,
                workspace_id = wsId,
                thread_id = c.thread_id,
                host_id = hostId,
                host_runtime_id = hostRuntimeId,
                host_label = hostLabel,
                look = c.look.name,
                last_active_ms = lastActive,
                online = online,
            )
        }

        for (ws in workspaces) {
            if (ws.workspace_id.isBlank() || ws.workspace_id == COMPANIONS_WORKSPACE_ID) continue
            for (t in ws.threads) {
                if (t.thread_id.isBlank()) continue
                if (t.archived || !t.committed) continue
                if (t.thread_id.startsWith("subagent:")) continue
                if (t.thread_id in companionThreadIds) continue
                chats += MentionChatCandidate(
                    workspace_id = ws.workspace_id,
                    workspace_label = ws.label,
                    thread_id = t.thread_id,
                    title = t.title.ifBlank { "New chat" },
                    host_id = hostId,
                    host_runtime_id = hostRuntimeId,
                    host_label = hostLabel,
                    last_active_ms = t.last_activity_at_ms ?: 0L,
                    archived = t.archived,
                    committed = t.committed,
                )
            }
        }
    }

    return MentionCatalog(
        companions = companions,
        chats = chats,
        showHostLabels = chosenByCanonical.size > 1,
        hostRuntimeIds = runtimeIds,
    )
}

/** Converts the active chat's daemon file search results into `client_core` file candidates. */
internal fun mentionFileCandidates(mentions: List<ChatMention>): List<MentionFileCandidate> =
    mentions.distinctBy { it.path }.map { m ->
        MentionFileCandidate(
            path = m.path,
            relative_path = m.path,
            file_name = basename(m.path),
        )
    }

/** Converts a ranked companion or chat item into its canonical [MentionRef]; null for files. */
internal fun MentionRankedItem.toMentionRef(): MentionRef? {
    return when (kind) {
        MentionKind.companion -> {
            val cid = companion_id?.takeIf { it.isNotBlank() }
            val tid = thread_id.orEmpty()
            if (cid == null && tid.isBlank()) return null
            MentionRef(
                kind = MentionRefKind.companion,
                title = title,
                companion_id = cid,
                workspace_id = workspace_id?.ifBlank { COMPANIONS_WORKSPACE_ID } ?: COMPANIONS_WORKSPACE_ID,
                thread_id = tid,
                host = host?.takeIf { it.isNotBlank() },
            )
        }
        MentionKind.chat -> {
            val ws = workspace_id?.takeIf { it.isNotBlank() } ?: return null
            val tid = thread_id?.takeIf { it.isNotBlank() } ?: return null
            MentionRef(
                kind = MentionRefKind.chat,
                title = title,
                companion_id = null,
                workspace_id = ws,
                thread_id = tid,
                host = host?.takeIf { it.isNotBlank() },
            )
        }
        MentionKind.file -> null
    }
}

/** Resolved navigation destination for a tapped transcript mention. */
internal sealed interface MentionTarget {
    data class Companion(val hostId: String, val companionId: String) : MentionTarget
    data class Chat(val hostId: String, val workspaceId: String, val threadId: String) : MentionTarget
}

/**
 * Resolves a mention's `host` qualifier to a paired host id:
 * - Blank/null `mentionHost` stays on [originHostId].
 * - Non-blank matches paired hosts by `runtime_id`, then `host_id` / saved `id`, then case-insensitive `label`.
 */
internal fun resolveMentionHostId(
    mentionHost: String?,
    originHostId: String?,
    hosts: List<HostRow>,
    devices: List<DeviceProjection> = emptyList(),
): String? {
    val raw = mentionHost?.trim()?.takeIf { it.isNotEmpty() } ?: return originHostId
    hosts.firstOrNull { it.view?.runtime_id == raw }?.saved?.id?.let { return it }
    devices.firstOrNull { it.view?.runtime_id == raw }?.hostId?.let { return it }

    hosts.firstOrNull { it.saved.id == raw || it.view?.host_id == raw }?.saved?.id?.let { return it }
    devices.firstOrNull { it.hostId == raw || it.view?.host_id == raw }?.hostId?.let { return it }

    hosts.firstOrNull {
        it.saved.label.equals(raw, ignoreCase = true) || it.view?.label?.equals(raw, ignoreCase = true) == true
    }?.saved?.id?.let { return it }
    devices.firstOrNull {
        it.label.equals(raw, ignoreCase = true) || it.view?.label?.equals(raw, ignoreCase = true) == true
    }?.hostId?.let { return it }

    return null
}

/** Resolves a tapped [MentionRef] to its navigation target (companion screen or agent chat). */
internal fun resolveMentionTarget(
    mention: MentionRef,
    originHostId: String?,
    hosts: List<HostRow>,
    devices: List<DeviceProjection> = emptyList(),
    roster: UnifiedCompanionRoster = UnifiedCompanionRoster(),
): MentionTarget? {
    val targetHostId = resolveMentionHostId(mention.host, originHostId, hosts, devices)
        ?.takeIf { it.isNotBlank() } ?: return null
    return when (mention.kind) {
        MentionRefKind.companion -> {
            val cid = mention.companion_id?.takeIf { it.isNotBlank() }
                ?: mention.thread_id.takeIf { it.isNotBlank() }?.let { tid ->
                    roster.findByThread(targetHostId, mention.workspace_id, tid)?.entry?.id
                        ?: roster.entries.firstOrNull { it.hostId == targetHostId && it.entry.thread_id == tid }?.entry?.id
                        ?: devices.firstOrNull { it.hostId == targetHostId }?.companions?.companions
                            ?.firstOrNull { it.thread_id == tid }?.id
                }
            when {
                cid != null -> MentionTarget.Companion(targetHostId, cid)
                mention.thread_id.isNotBlank() -> MentionTarget.Chat(
                    targetHostId,
                    mention.workspace_id.ifBlank { COMPANIONS_WORKSPACE_ID },
                    mention.thread_id,
                )
                else -> null
            }
        }
        MentionRefKind.chat -> {
            if (mention.workspace_id.isBlank() || mention.thread_id.isBlank()) null
            else MentionTarget.Chat(targetHostId, mention.workspace_id, mention.thread_id)
        }
    }
}
