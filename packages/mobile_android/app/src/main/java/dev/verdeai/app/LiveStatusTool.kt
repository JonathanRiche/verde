package dev.verdeai.app

import dev.verdeai.core.CompanionLink
import dev.verdeai.core.Pane
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.TimeoutCancellationException
import kotlinx.serialization.json.*

/** Tool-time read, independent of foreground UI polling. Never present an old failure as current. */
internal suspend fun liveStatusTool(
    hostId: String,
    companionId: String,
    workspaceId: String,
    threadId: String,
    readCrew: suspend () -> List<CompanionLink>,
    stillCurrent: () -> Boolean,
    needs: () -> List<Pane>,
    workspaceLabel: (String) -> String?,
): JsonObject {
    if (workspaceId.isEmpty() || threadId.isEmpty()) return buildJsonObject { put("error", "not_ready") }
    return try {
        val crew = readCrew().filterNot { it.hidden }
        if (!stillCurrent()) return buildJsonObject { put("error", "scope_changed") }
        buildJsonObject {
            companionStatusJson(crew, needs(), workspaceLabel).forEach { (key, value) -> put(key, value) }
            put("freshness", "fresh")
            put("host_id", hostId)
            put("companion_id", companionId)
            put("home_workspace_id", workspaceId)
            put("parent_thread_id", threadId)
            put("needs_you_freshness", "cached_attention; crew status is authoritative for linked chats")
        }
    } catch (_: TimeoutCancellationException) { buildJsonObject { put("error", "status_unavailable"); put("freshness", "unavailable") } }
    catch (e: CancellationException) { throw e }
    catch (_: Exception) { buildJsonObject { put("error", "status_unavailable"); put("freshness", "unavailable") } }
}
