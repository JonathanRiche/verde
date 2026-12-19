package dev.verdeai.app

import android.content.Context
import dev.verdeai.core.CompanionEntry

/**
 * Persists only the IDs of the last opened chat/companion so an incoming share defaults to the
 * user's last active conversation across launches (never stores message text or titles).
 */
internal data class LastActiveChatRecord(
    val hostId: String,
    val workspaceId: String,
    val threadId: String,
    val companionId: String? = null,
)

internal class LastActiveChatPrefs(context: Context) {
    private val prefs = context.getSharedPreferences("verde-chat-list", Context.MODE_PRIVATE)

    fun load(): LastActiveChatRecord? {
        val host = prefs.getString(KEY_HOST, null)?.takeIf { it.isNotEmpty() } ?: return null
        val ws = prefs.getString(KEY_WORKSPACE, null)?.takeIf { it.isNotEmpty() } ?: return null
        val thread = prefs.getString(KEY_THREAD, null)?.takeIf { it.isNotEmpty() } ?: return null
        val companion = prefs.getString(KEY_COMPANION, null)?.takeIf { it.isNotEmpty() }
        return LastActiveChatRecord(host, ws, thread, companion)
    }

    fun save(record: LastActiveChatRecord) {
        prefs.edit()
            .putString(KEY_HOST, record.hostId)
            .putString(KEY_WORKSPACE, record.workspaceId)
            .putString(KEY_THREAD, record.threadId)
            .putString(KEY_COMPANION, record.companionId)
            .apply()
    }

    companion object {
        private const val KEY_HOST = "lastActive.hostId"
        private const val KEY_WORKSPACE = "lastActive.workspaceId"
        private const val KEY_THREAD = "lastActive.threadId"
        private const val KEY_COMPANION = "lastActive.companionId"
    }
}

internal data class ShareDestination(
    val hostId: String,
    val hostLabel: String,
    val workspaceId: String,
    val threadId: String,
    val title: String,
    val subtitle: String,
    val companionId: String? = null,
    val companion: CompanionEntry? = null,
    val available: Boolean = true,
    val lastActivityMs: Long? = null,
    val isLastActive: Boolean = false,
) {
    val key: String get() = "$hostId|$workspaceId|$threadId"
}

internal data class ShareDestinationList(
    val companions: List<ShareDestination>,
    val recentChats: List<ShareDestination>,
    val defaultDestination: ShareDestination?,
) {
    val isEmpty: Boolean get() = companions.isEmpty() && recentChats.isEmpty()
}

/**
 * Builds the share destination picker list across all paired hosts: Companions + Recent chats,
 * resolving the default destination to the user's last active chat (or most recently active chat
 * across paired hosts if no last active record matches).
 */
internal fun buildShareDestinations(
    devices: DevicesState,
    roster: UnifiedCompanionRoster,
    lastActive: LastActiveChatRecord?,
): ShareDestinationList {
    val companions = roster.entries.mapNotNull { entry ->
        val threadId = entry.entry.thread_id.takeIf { it.isNotEmpty() } ?: return@mapNotNull null
        val wsId = entry.entry.workspace_id.ifEmpty { COMPANIONS_WORKSPACE_ID }
        val matchesLast = lastActive != null && (
            (lastActive.companionId != null && lastActive.hostId == entry.hostId && lastActive.companionId == entry.entry.id) ||
                (lastActive.hostId == entry.hostId && lastActive.workspaceId == wsId && lastActive.threadId == threadId)
            )
        ShareDestination(
            hostId = entry.hostId,
            hostLabel = entry.hostLabel,
            workspaceId = wsId,
            threadId = threadId,
            title = entry.entry.displayName,
            subtitle = if (entry.available) entry.hostLabel else "${entry.hostLabel} · Offline",
            companionId = entry.entry.id,
            companion = entry.entry,
            available = entry.available,
            lastActivityMs = null,
            isLastActive = matchesLast,
        )
    }

    val companionThreadKeysByHost = roster.entries
        .filter { it.entry.thread_id.isNotEmpty() }
        .map { "${it.hostId}\u001f${it.entry.thread_id}" }
        .toSet()

    val sections = mergedSections(
        state = devices,
        filter = ListFilter(),
        hidden = emptySet(),
        hiddenByHost = companionThreadKeysByHost,
    )
    val mergedRows = (sections.needs + sections.running + sections.pinned + sections.recent)
        .distinctBy { "${it.hostId}|${it.workspaceId}|${it.threadId}" }
        .sortedWith(
            compareByDescending<ListRow> { it.lastActivityMs ?: Long.MIN_VALUE }
                .thenBy { it.device }
                .thenBy { it.workspaceId }
                .thenBy { it.threadId }
        )
        .take(30)

    val hostAvailable = devices.devices.associate { d ->
        val status = deviceStatus(d, devices.networkAvailable)
        d.hostId to (status == DeviceStatus.Online || status == DeviceStatus.Updating || status == DeviceStatus.Loading)
    }

    val recentChats = mergedRows.map { row ->
        val matchesLast = lastActive != null &&
            lastActive.hostId == row.hostId &&
            lastActive.workspaceId == row.workspaceId &&
            lastActive.threadId == row.threadId
        val online = hostAvailable[row.hostId] != false
        val ws = row.workspaceLabel.ifBlank { row.workspaceId }
        val baseSub = if (ws.isNotEmpty()) "$ws · ${row.device}" else row.device
        ShareDestination(
            hostId = row.hostId,
            hostLabel = row.device,
            workspaceId = row.workspaceId,
            threadId = row.threadId,
            title = row.title.ifBlank { "Untitled chat" },
            subtitle = if (online) baseSub else "$baseSub · Offline",
            companionId = null,
            companion = null,
            available = online,
            lastActivityMs = row.lastActivityMs,
            isLastActive = matchesLast,
        )
    }

    val defaultDest = companions.firstOrNull { it.isLastActive }
        ?: recentChats.firstOrNull { it.isLastActive }
        ?: recentChats.firstOrNull { it.available }
        ?: companions.firstOrNull { it.available }
        ?: recentChats.firstOrNull()
        ?: companions.firstOrNull()

    return ShareDestinationList(
        companions = companions,
        recentChats = recentChats,
        defaultDestination = defaultDest,
    )
}
