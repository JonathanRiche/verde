package dev.verdeai.app

import android.content.Context
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import dev.verdeai.core.CoreJson
import kotlinx.serialization.Serializable
import kotlinx.serialization.encodeToString

/** Scope reviews to the owning device even when several hosts use the same workspace and chat ids. */
internal val ListRow.reviewKey get() = "$hostId\u001f$workspaceId\u001f$threadId"

@Serializable
internal data class ReviewStamp(val at: Long, val phase: Phase) {
    enum class Phase { Running, Pending, Reviewed }
}

/** A focus acknowledgment clears unread, never a pending review. Track the running edge as well
 * because the core can acknowledge a foreground completion before we ever see it as unread. */
internal fun reviewTransition(previous: ReviewStamp?, row: ListRow): ReviewStamp? {
    if (!row.humanInitiated) return null
    val at = row.lastActivityMs ?: previous?.at ?: 0L
    if (row.stale) return previous
    val serverReviewed = row.reviewedAtMs
    if (row.state in setOf(ChatState.Idle, ChatState.Unread) && serverReviewed != null && serverReviewed >= at) {
        return ReviewStamp(maxOf(serverReviewed, previous?.at ?: 0L), ReviewStamp.Phase.Reviewed)
    }
    if (previous != null && at < previous.at) return previous
    return when (row.state) {
        ChatState.Running -> ReviewStamp(at, ReviewStamp.Phase.Running)
        ChatState.NeedsYou, ChatState.Failed -> previous?.takeIf { it.phase == ReviewStamp.Phase.Reviewed }
        ChatState.Unread, ChatState.Idle -> when {
            previous?.phase == ReviewStamp.Phase.Running -> ReviewStamp(at, ReviewStamp.Phase.Pending)
            previous?.phase == ReviewStamp.Phase.Reviewed && at <= previous.at -> previous
            row.state == ChatState.Unread -> ReviewStamp(at, ReviewStamp.Phase.Pending)
            else -> previous
        }
    }
}

/** Local metadata only. No titles, workspace paths or message bodies enter preferences. */
internal class ChatReviews(context: Context) {
    private val prefs = context.getSharedPreferences("verde-chat-list", Context.MODE_PRIVATE)
    private var stamps by mutableStateOf(runCatching {
        CoreJson.decodeFromString<Map<String, ReviewStamp>>(prefs.getString("reviews", null) ?: "{}")
    }.getOrDefault(emptyMap()))

    fun pending(row: ListRow) =
        if (!row.humanInitiated) null else stamps[row.reviewKey]?.takeIf { it.phase == ReviewStamp.Phase.Pending }

    fun observe(rows: List<ListRow>, pairedHosts: Set<String>) {
        val observedKeys = rows.mapTo(HashSet(rows.size)) { it.reviewKey }
        val next = stamps.filterKeys { key ->
            val parts = key.split('\u001f')
            parts.size == 3 && parts[0] in pairedHosts &&
                (key in observedKeys || isLegacyHumanInitiated(parts[1], parts[2]))
        }.toMutableMap()
        for (row in rows) {
            val key = row.reviewKey
            val stamp = reviewTransition(next[key], row)
            if (stamp == null) next.remove(key) else next[key] = stamp
        }
        save(next)
    }

    fun reviewed(row: ListRow, expected: ReviewStamp) {
        if (pending(row) != expected) return
        save(stamps + (row.reviewKey to expected.copy(phase = ReviewStamp.Phase.Reviewed)))
    }

    fun undo(row: ListRow, expected: ReviewStamp) {
        if (stamps[row.reviewKey] != expected.copy(phase = ReviewStamp.Phase.Reviewed)) return
        save(stamps + (row.reviewKey to expected))
        prefer(row)
    }

    var preferred by mutableStateOf(prefs.getString("review.preferred", null))
        private set

    fun prefer(row: ListRow) {
        if (pending(row) == null) return
        preferred = row.reviewKey
        prefs.edit().putString("review.preferred", preferred).apply()
    }

    private fun save(next: Map<String, ReviewStamp>) {
        val nextPreferred = preferred?.takeIf { next[it]?.phase == ReviewStamp.Phase.Pending }
        if (stamps == next && preferred == nextPreferred) return
        stamps = next
        preferred = nextPreferred
        prefs.edit().putString("reviews", CoreJson.encodeToString(next)).putString("review.preferred", preferred).apply()
    }
}

/** Oldest first keeps the preview stable during bursts. Explicitly picking a different
 * pending chat in the sheet promotes it until the user replies or marks it reviewed. */
internal fun ChatReviews.pendingRows(settled: List<ListRow>): List<ListRow> =
    settled.filter { pending(it) != null }.sortedWith(compareBy({ pending(it)?.at }, { it.reviewKey }))
