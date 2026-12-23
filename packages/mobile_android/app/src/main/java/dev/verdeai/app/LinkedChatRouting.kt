package dev.verdeai.app

import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.testTag
import dev.verdeai.core.CompanionCrewIndexView
import dev.verdeai.core.CompanionEntry
import dev.verdeai.core.CompanionLink
import dev.verdeai.core.CompanionLinkHost
import dev.verdeai.core.CompanionNeedsYouView

/*
 * Crew and linked chats can run on another machine. Their link names it by the daemon's canonical
 * runtime_id; this file turns that into the paired device to open the chat on, or a plain reason why not.
 */

internal const val LINKED_CHAT_UNAVAILABLE = "linked-chat-unavailable"

internal sealed interface LinkedChatTarget {
    data class Open(val hostId: String) : LinkedChatTarget
    data class Unavailable(val message: String) : LinkedChatTarget
}

/** The link's name for its machine; blank when the daemon only knows the id. */
private fun CompanionLinkHost.name(): String = label.takeIf { it != runtime_id }.orEmpty()

/** The machine's name for a chat on another machine; null for one on the companion's own. */
internal fun linkHostLabel(host: CompanionLinkHost?): String? = host?.let { it.name().ifBlank { "Another machine" } }

/** Where a linked chat opens: [currentHostId] without a [host], else the paired device with that runtime id. */
internal fun resolveLinkedChat(host: CompanionLinkHost?, currentHostId: String, state: DevicesState): LinkedChatTarget {
    if (host == null) return LinkedChatTarget.Open(currentHostId)
    // The same machine can be saved twice: take the route that works.
    val device = state.devices.filter { host.runtime_id.isNotBlank() && canonicalHostIdOf(it) == host.runtime_id }
        .minByOrNull { d ->
            when {
                d.row?.let(::isPairedDevice) == false -> 3
                isCompanionHostRevoked(d) -> 2
                deviceStatus(d, state.networkAvailable) == DeviceStatus.Offline -> 1
                else -> 0
            }
        }
    val name = host.name().ifBlank { device?.label.orEmpty() }.ifBlank { "another machine" }
    return when {
        device == null || device.row?.let(::isPairedDevice) == false ->
            LinkedChatTarget.Unavailable("It runs on $name, which isn't paired with this phone.")
        isCompanionHostRevoked(device) -> LinkedChatTarget.Unavailable("It runs on $name, which this phone no longer has access to.")
        deviceStatus(device, state.networkAvailable) == DeviceStatus.Offline ->
            LinkedChatTarget.Unavailable("It runs on $name, which is offline right now.")
        else -> LinkedChatTarget.Open(device.hostId)
    }
}

/**
 * The other machine a companion's chat runs on, from its crew links, the crew index and its
 * needs-you cards; null for a chat on the companion's own machine or one none of them know.
 */
internal fun crewChatHost(workspaceId: String, threadId: String, links: List<CompanionLink>, index: CompanionCrewIndexView?,
    cards: CompanionNeedsYouView?): CompanionLinkHost? {
    // Thread ids are unique across machines, so any row that names one is right.
    return links.firstOrNull { it.host != null && it.workspace_id == workspaceId && it.local_thread_id == threadId }?.host
        ?: index?.crew.orEmpty().firstOrNull { it.host != null && it.workspace_id == workspaceId && it.thread_id == threadId }?.host
        ?: cards?.cards.orEmpty().firstOrNull { it.host != null && it.workspace_id == workspaceId && it.thread_id == threadId }?.host
}

/** The companion on another paired device that started the chat ([workspaceId], [threadId]) on [hostId]. */
internal fun remoteCrewStarter(devices: List<DeviceProjection>, hostId: String, workspaceId: String, threadId: String): Pair<String, CompanionEntry>? {
    val runtime = devices.firstOrNull { it.hostId == hostId }?.let(::canonicalHostIdOf) ?: return null
    for (device in devices) {
        if (canonicalHostIdOf(device) == runtime || isCompanionHostRevoked(device)) continue
        val companions = device.companions?.companions.orEmpty()
        val entry = device.crewIndex?.crew.orEmpty()
            .firstOrNull { it.host?.runtime_id == runtime && it.workspace_id == workspaceId && it.thread_id == threadId }
            ?.let { row -> companions.firstOrNull { it.id == row.companion_id } }
            ?: device.companions?.crew?.takeIf { crew -> crew.links.any {
                it.host?.runtime_id == runtime && it.workspace_id == workspaceId && it.local_thread_id == threadId } }
                ?.let { crew -> companions.firstOrNull { it.thread_id == crew.thread_id && it.workspace_id == crew.workspace_id } }
        if (entry != null) return device.hostId to entry
    }
    return null
}

@Composable
internal fun LinkedChatUnavailableDialog(message: String, onDismiss: () -> Unit) {
    AlertDialog(onDismissRequest = onDismiss, modifier = Modifier.testTag(LINKED_CHAT_UNAVAILABLE),
        title = { LiveOverModal(); Text("Can't open this chat") },
        text = { SelectionContainer { Text(message) } },
        confirmButton = { TextButton(onClick = onDismiss) { Text("OK") } })
}
