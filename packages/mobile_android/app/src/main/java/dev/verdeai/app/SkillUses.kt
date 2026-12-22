package dev.verdeai.app

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.viewmodel.compose.viewModel
import androidx.lifecycle.viewmodel.initializer
import androidx.lifecycle.viewmodel.viewModelFactory
import dev.verdeai.core.*
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.serialization.json.decodeFromJsonElement
import java.util.UUID

/*
 * "🧩 Using skill: <name>" chips. The daemon decides which tool rows opened a skill and attaches
 * `skill_uses`; nothing here reads tool text. A companion's own skill opens in its Skills tab, any
 * other read-only in the file viewer, from the text the host returns for the recorded use.
 */

internal const val SKILL_USE_CHIP = "skill-use-chip"

/** One recorded use in one chat. [path] is the host path, for display only ("" when unknown). */
internal data class SkillUseTarget(
    val hostId: String?,
    val workspaceId: String,
    val threadId: String,
    val toolCallId: String,
    val name: String,
    val path: String = "",
    /** Set when the use opens in this companion's Skills tab instead of the viewer. */
    val companionId: String? = null,
)

/** A chip asking for [name] in this companion's Skills tab. */
internal data class SkillRequest(val companionId: String, val name: String)

/** Opens a chip's skill: the companion's Skills tab or the viewer. Null shows plain chips. */
internal val LocalOpenSkillUse = compositionLocalOf<((SkillUseTarget) -> Unit)?> { null }

/** A use as a chip; a null [target] is a plain label. */
internal data class SkillUseChipData(val rowId: String, val index: Int, val name: String, val target: SkillUseTarget?)

internal fun skillUseText(name: String) = "\uD83E\uDDE9 Using skill: $name"

/** What a tap opens, or null when [use] is only a label (`none`, anything newer, or nothing to name it by). */
internal fun skillUseTarget(use: ChatSkillUse, row: ChatRow, hostId: String?, workspaceId: String, threadId: String): SkillUseTarget? {
    val call = row.tool?.id.orEmpty()
    return when {
        use.open == "companion" && use.companion_id.isNotEmpty() ->
            SkillUseTarget(hostId, workspaceId, threadId, call, use.name, use.path, companionId = use.companion_id)
        use.open == "file" && call.isNotEmpty() -> SkillUseTarget(hostId, workspaceId, threadId, call, use.name, use.path)
        else -> null
    }
}

private fun toolRowsOf(item: TranscriptItem): List<ChatRow> = when (item) {
    is TranscriptItem.Tool -> listOf(item.row)
    is TranscriptItem.ToolGroup -> item.rows
    is TranscriptItem.Think -> listOf(item.row)
    is TranscriptItem.Notice -> listOf(item.row)
    is TranscriptItem.Background -> item.rows
    else -> emptyList()
}

internal fun skillUseChips(items: List<TranscriptItem>, hostId: String?, workspaceId: String, threadId: String): List<SkillUseChipData> =
    items.flatMap(::toolRowsOf).flatMap { row ->
        row.skill_uses.mapIndexedNotNull { i, use ->
            if (use.name.isBlank()) null else SkillUseChipData(row.id, i, use.name, skillUseTarget(use, row, hostId, workspaceId, threadId))
        }
    }

/**
 * [items] with a chip after each tool row (or the collapsed group holding it) that opened a skill.
 * Apply before a running turn's tool rows are folded away, so the chips stay.
 */
internal fun withSkillUses(items: List<TranscriptItem>, hostId: String?, workspaceId: String, threadId: String): List<TranscriptItem> =
    mergeInlineAt(items, skillUseChips(items, hostId, workspaceId, threadId).map { chip ->
        InlineAt(afterRowId = chip.rowId, item = TranscriptItem.Extra("skill:${chip.rowId}:${chip.index}") {
            val open = LocalOpenSkillUse.current
            SkillUseChip(chip.name, chip.target?.let { target -> open?.let { { it(target) } } })
        })
    })

/** The self-change chips' look; long names are cut, and TalkBack still reads them whole. */
@Composable
internal fun SkillUseChip(name: String, onOpen: (() -> Unit)?) {
    Box(Modifier.padding(vertical = 2.dp)) {
        Box(Modifier.testTag(SKILL_USE_CHIP).heightIn(min = 32.dp).clip(CircleShape).background(VerdeColors.PanelAlt)
            .then(if (onOpen != null) Modifier.changeChip("Open skill $name", actionLabel = "Open skill", onShow = onOpen)
                else Modifier.nameOnly("Using skill: $name"))
            .padding(horizontal = 10.dp, vertical = 5.dp), contentAlignment = Alignment.Center) {
            Text(skillUseText(name), style = MaterialTheme.typography.labelMedium, color = VerdeColors.Muted, maxLines = 1, overflow = TextOverflow.Ellipsis)
        }
    }
}

// ---- The viewer ----

/** Why a skill didn't open; the Skills tab's wording where it says the same thing. The same text as iOS. */
internal fun skillReadErrorText(code: String?): String = when (code) {
    "not_found" -> "This skill is no longer there."
    "skill_unreadable" -> "This skill can't be read."
    "forbidden" -> "You don't have access to this skill."
    "method_not_found" -> skillErrorText("unsupported")
    else -> skillErrorText(code)
}

/** Trying again can't change these. */
private val FINAL_SKILL_ERRORS = setOf("skill_too_large", "skill_unreadable", "forbidden", "insufficient_scope", "method_not_found", "unsupported")

private fun skillFailure(code: String?) = FileViewState(loading = false, problem = FileProblem.Failed,
    message = "Couldn't open this skill" to skillReadErrorText(code), retryable = code !in FINAL_SKILL_ERRORS)

/** How long a read may take; the core keeps it waiting while the host is unreachable. */
internal const val SKILL_WAIT_MS = 20_000L

/** The core holds one opened skill at a time, so reads take turns and each closes its own. */
private val skillReads = Mutex()

/** Reads a recorded use's SKILL.md: its UTF-8 bytes, or a failed [FileViewState]. */
internal suspend fun readSkillUse(host: CoreHost, target: SkillUseTarget, waitMs: Long = SKILL_WAIT_MS): Any = skillReads.withLock {
    val intent = UUID.randomUUID().toString()
    try {
        withTimeoutOrNull(waitMs) {
            host.send { n, w -> EventSkillOpen(now_ms = n, wall_time_ms = w, intent_id = intent, workspace_id = target.workspaceId,
                thread_id = target.threadId, tool_call_id = target.toolCallId, name = target.name) }
            val op = host.operations.map { q -> q?.data?.items?.find { it.intent_id == intent } }.first { it != null && it.state != "pending" }!!
            if (op.state != "succeeded") return@withTimeoutOrNull skillFailure(op.error?.code)
            val skill = CoreJson.decodeFromJsonElement<OpenedSkillQuery>(host.query("opened_skill")).data?.skill?.takeIf {
                it.workspace_id == target.workspaceId && it.thread_id == target.threadId && it.tool_call_id == target.toolCallId && it.name == target.name
            }
            skill?.content?.encodeToByteArray() ?: skillFailure(skill?.error?.code)
        } ?: skillFailure(if (host.hosts.value?.data?.items?.firstOrNull()?.phase == "ready") "timeout" else "offline")
    } finally {
        withContext(NonCancellable) {
            try { host.send { n, w -> EventSkillClose(now_ms = n, wall_time_ms = w, intent_id = UUID.randomUUID().toString()) } } catch (_: Exception) { }
        }
    }
}

/** A relative link inside a skill belongs to the skill's folder, not to the chat's workspace. */
internal fun skillCitation(citation: FileCitation, skillPath: String): FileCitation {
    val path = citation.path.trim()
    if (path.startsWith("/") || path.startsWith("~") || !skillPath.startsWith("/")) return citation
    return citation.copy(path = skillPath.substringBeforeLast('/') + "/" + path.removePrefix("./"))
}

internal fun skillViewerModel(hosts: HostsModel, target: SkillUseTarget, waitMs: Long = SKILL_WAIT_MS) =
    FileViewerModel(hosts, target.hostId, "SKILL.md", reader = { readSkillUse(it, target, waitMs) }, downloadable = false)

/**
 * A skill's text in the file viewer, read-only. It opens at once in its loading state and the read
 * belongs to this screen: leaving cancels it, and rotating or unfolding keeps the text.
 */
@Composable
internal fun SkillRoute(hosts: HostsModel, browse: BrowseModel, target: SkillUseTarget, onCitation: (FileCitation) -> Unit,
    onOpenThread: (String, String) -> Unit, onBack: () -> Unit) {
    val (explorer, hostId) = rememberExplorer(hosts, browse, target.workspaceId, explicitHostId = target.hostId)
    val state by browse.state.collectAsState()
    val workspace = state.workspaces?.items?.takeIf { state.hostId == hostId }?.find { it.workspace_id == target.workspaceId }
    val resolved = remember(target, hostId) { target.copy(hostId = hostId) }
    val model: FileViewerModel = viewModel(key = "skill:$resolved", factory = viewModelFactory { initializer { skillViewerModel(hosts, resolved) } })
    SelectionScope(explorer, hostId, target.path.ifEmpty { "SKILL.md" }, workspace, onOpenThread) {
        FileViewerScreen(model, null, { onCitation(skillCitation(it, target.path)) }, onBack, title = target.name, hostLabel = "Skill")
    }
}
