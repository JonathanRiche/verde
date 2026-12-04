package dev.verdeai.app

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.compositionLocalOf
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.unit.dp
import dev.verdeai.core.ChatRow

/*
 * R8 message reactions: chips under a message (emoji, count, yours, companion reactors by avatar)
 * and a picker in the message's long-press menu, from client_core's `Row.reactions` and its
 * `chat_react` intent (optimistic and idempotent in the core; synced across devices).
 */

/** The allowed set, in picker order. */
internal val REACTION_EMOJI = listOf("👍", "❤️", "😂", "🎉", "👀", "✅", "🙏", "🔥")

/** Who reacted: the user, or a companion (shown by its avatar). */
internal data class Reactor(val kind: String, val companionId: String = "", val name: String = "")

/** One chip: an emoji, how many reacted, whether you did, and who. */
internal data class ReactionView(val emoji: String, val count: Int, val mine: Boolean, val reactors: List<Reactor> = emptyList())

/** client_core `Row.reactions` as chips. */
internal fun rowReactions(row: ChatRow): List<ReactionView> = row.reactions.filter { it.count > 0 || it.mine }.map { r ->
    ReactionView(r.emoji, r.count.toInt().coerceAtLeast(if (r.mine) 1 else 0), r.mine,
        r.reactors.map { Reactor(it.kind, it.companion_id.orEmpty(), it.name.orEmpty()) })
}

/** Only stored messages take reactions (not the live tail's provisional stream/tool/steer rows). */
internal fun reactable(row: ChatRow): Boolean =
    row.role != "system" && listOf("-stream", "-tool-", "-steer-").none { (row.message_id ?: row.id).contains(it) }

/** The reactions on a row (client_core `Row.reactions`). */
internal val LocalReactions = compositionLocalOf<(ChatRow) -> List<ReactionView>> { ::rowReactions }

/** `chat_react` for a row's message (`on` adds, `false` removes); null where reacting isn't available. */
internal val LocalReact = compositionLocalOf<((ChatRow, String, Boolean) -> Unit)?> { null }

/** Tapping a chip: yours removes it, someone else's adds yours. */
internal fun reactionToggle(reaction: ReactionView): Boolean = !reaction.mine

/** "👍 2, including you, Juniper" (TalkBack). */
internal fun reactionLabel(reaction: ReactionView, companionName: (String) -> String?): String {
    val names = reaction.reactors.filter { it.kind == "companion" }.map { companionName(it.companionId) ?: it.name.ifBlank { "a companion" } }
    val who = listOfNotNull("you".takeIf { reaction.mine }) + names
    return "${reaction.emoji} ${reaction.count}" + if (who.isEmpty()) "" else ", including " + who.joinToString(", ")
}

/** A companion's reaction-only acknowledgment: its avatar beside the emoji (the first companion reactor). */
internal fun companionAck(reaction: ReactionView): Reactor? = reaction.reactors.firstOrNull { it.kind == "companion" }

@Composable
internal fun ReactionChips(row: ChatRow) {
    val reactions = LocalReactions.current(row)
    if (reactions.isEmpty()) return
    val react = LocalReact.current
    val directory = LocalCompanionDirectory.current
    Row(Modifier.horizontalScroll(rememberScrollState()).padding(top = 4.dp).testTag("reactions-${row.id}"),
        horizontalArrangement = Arrangement.spacedBy(6.dp), verticalAlignment = Alignment.CenterVertically) {
        reactions.forEach { r ->
            val label = reactionLabel(r) { id -> directory.byId(id)?.displayName }
            Row(Modifier.heightIn(min = 32.dp).clip(CircleShape)
                .background(if (r.mine) VerdeColors.AccentWash else VerdeColors.PanelAlt)
                .border(1.dp, if (r.mine) VerdeColors.Accent else VerdeColors.Border, CircleShape)
                .then(if (react != null) Modifier.clickable(role = Role.Button, onClickLabel = if (r.mine) "Remove your reaction" else "React with ${r.emoji}") {
                    react(row, r.emoji, reactionToggle(r))
                } else Modifier)
                .nameOnly(label, selected = r.mine).padding(horizontal = 8.dp, vertical = 3.dp),
                verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(4.dp)) {
                companionAck(r)?.let { c -> directory.byId(c.companionId)?.let { CompanionAvatar(it.avatar, CompanionState.Idle, size = 16.dp, badges = false, still = true) } }
                Text(r.emoji, style = MaterialTheme.typography.labelLarge)
                if (r.count > 1) Text("${r.count}", style = MaterialTheme.typography.labelSmall, color = VerdeColors.Muted)
            }
        }
    }
}

/** The picker in a message's long-press menu: the eight allowed emoji in one row. */
@Composable
internal fun ReactionPickerRow(row: ChatRow, onPicked: () -> Unit) {
    val react = LocalReact.current?.takeIf { reactable(row) } ?: return
    val mine = LocalReactions.current(row).filter { it.mine }.map { it.emoji }.toSet()
    Row(Modifier.padding(horizontal = 8.dp, vertical = 4.dp).testTag("reaction-picker"), horizontalArrangement = Arrangement.spacedBy(2.dp)) {
        REACTION_EMOJI.forEach { e ->
            val on = e in mine
            Box(Modifier.size(40.dp).clip(RoundedCornerShape(10.dp)).background(if (on) VerdeColors.AccentWash else androidx.compose.ui.graphics.Color.Transparent)
                .clickable(role = Role.Button) { react(row, e, !on); onPicked() }
                .nameOnly(if (on) "Remove $e" else "React with $e", selected = on), contentAlignment = Alignment.Center) {
                Text(e, style = MaterialTheme.typography.titleMedium)
            }
        }
    }
}
