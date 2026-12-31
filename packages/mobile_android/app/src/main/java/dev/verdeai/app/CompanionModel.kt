package dev.verdeai.app

import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.lifecycle.ViewModel
import dev.verdeai.core.*
import kotlinx.coroutines.*
import kotlinx.coroutines.flow.*
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.decodeFromJsonElement
import java.util.UUID

/*
 * Machine-wide Companions (v2, contract §4). The daemon owns the companions (one row each) and
 * appends a companion's persona to every turn on its thread, so this app reads them through the
 * core's `companion` selector (live: the core re-reads on the `companions` topic), edits them with
 * one intent per RPC (`companion_create/update/delete/set_active`) and talks through the ordinary
 * chat engine. Names, orders and message text are never logged.
 */

internal const val MAX_COMPANIONS = 8
internal const val MAX_COMPANION_NAME_BYTES = 32
internal const val MAX_COMPANION_ORDERS_BYTES = 1024
internal const val COMPANION_SELECTOR = "companion"

internal val COMPANION_SUGGESTIONS = listOf(
    "What's running across my workspaces right now?",
    "Check every workspace for chats that need me.",
    "Start the dev servers for this workspace and watch them.",
)

/** The dice button's names (the mockup's chips first). */
internal val COMPANION_NAME_IDEAS = listOf("Juniper", "Otto", "Kai", "Pip", "Nova", "Basil", "Fern", "Milo", "Iris", "Hazel", "Rowan", "Sage", "Ziggy", "Clover", "Ash", "Poppy")

/** Autonomy (contract §3), in picker order, with the mockup's one-line descriptions. */
internal enum class Autonomy(val wire: CompanionAutonomy, val label: String, val detail: String) {
    Careful(CompanionAutonomy.`careful`, "Careful", "Asks before commands & routines"),
    Steady(CompanionAutonomy.`steady`, "Steady", "Reads/drafts freely; asks before commands"),
    Autonomous(CompanionAutonomy.`autonomous`, "Autonomous", "Reviewer approves routine work");

    companion object { fun of(value: CompanionAutonomy?): Autonomy = entries.firstOrNull { it.wire == value } ?: Steady }
}

/** Core enums → the art's enums (same ids). */
internal val CompanionEntry.avatarLook: AvatarLook get() = AvatarLook.of(look.name)
internal val CompanionEntry.avatarShape: AvatarShape get() = AvatarShape.of(shape.name)
/** The name everyone sees; the look's label only when a name is missing. */
internal val CompanionEntry.displayName: String get() = name.trim().ifEmpty { avatarLook.label }

// ---- Pure rules (unit tested) ----

/** The longest prefix of [text] within [maxBytes] UTF-8 bytes, never splitting a code point. */
internal fun clipUtf8(text: String, maxBytes: Int): String {
    var bytes = 0
    var end = 0
    while (end < text.length) {
        val cp = text.codePointAt(end)
        val size = when { cp < 0x80 -> 1; cp < 0x800 -> 2; cp < 0x10000 -> 3; else -> 4 }
        if (bytes + size > maxBytes) break
        bytes += size
        end += Character.charCount(cp)
    }
    return text.substring(0, end)
}

/** One line, trimmed, at most 32 UTF-8 bytes (the daemon's limit). */
internal fun cleanCompanionName(raw: String): String =
    clipUtf8(raw.replace(Regex("[\\u0000-\\u001f\\u007f]+"), " ").trim(), MAX_COMPANION_NAME_BYTES).trim()

internal fun cleanOrders(raw: String): String = clipUtf8(raw.trim(), MAX_COMPANION_ORDERS_BYTES)

/** The active companion: `active_id`, else the first (sorted by `sort_index`). */
internal fun activeCompanion(companions: List<CompanionEntry>?, activeId: String?): CompanionEntry? {
    val list = companions.orEmpty()
    return list.firstOrNull { it.id == activeId } ?: list.firstOrNull()
}

/** Why [name] can't be saved (the daemon's `invalid_name`/`duplicate_name`, checked early); null when fine. */
internal fun companionNameProblem(name: String, companions: List<CompanionEntry>, exceptId: String? = null): String? {
    val clean = cleanCompanionName(name)
    if (clean.isEmpty()) return "Give your companion a name."
    if (companions.any { it.id != exceptId && it.name.trim().equals(clean, ignoreCase = true) }) return "Another companion is already called $clean."
    return null
}

/** "Moss", or "Moss 2" when a companion already has that name. */
internal fun suggestedName(companions: List<CompanionEntry>, base: String): String {
    val taken = companions.map { it.name.trim().lowercase() }.toSet()
    if (base.lowercase() !in taken) return base
    return (2..MAX_COMPANIONS + 1).map { "$base $it" }.first { it.lowercase() !in taken }
}

/** A dice-roll name not already taken (and not [current]); [pick] chooses an index. */
internal fun rollName(companions: List<CompanionEntry>, current: String, pick: (Int) -> Int = { kotlin.random.Random.nextInt(it) }): String {
    val taken = companions.map { it.name.trim().lowercase() }.toSet() + current.trim().lowercase()
    val free = COMPANION_NAME_IDEAS.filter { it.lowercase() !in taken }.ifEmpty { COMPANION_NAME_IDEAS }
    return free[pick(free.size).coerceIn(0, free.size - 1)]
}

/** Is this chat a companion's conversation? (Thread ids are unique per host.) */
internal fun companionFor(companions: List<CompanionEntry>?, threadId: String?): CompanionEntry? =
    if (threadId.isNullOrEmpty()) null else companions?.firstOrNull { it.thread_id == threadId }

/**
 * The workspace holding [entry]'s thread (the Companions workspace): the core's `workspace_id`,
 * else the workspace whose synced threads include it, else one labelled "Companions".
 */
internal fun companionWorkspaceId(entry: CompanionEntry, workspaces: List<Workspace>): String {
    if (entry.workspace_id.isNotEmpty()) return entry.workspace_id
    if (entry.thread_id.isNotEmpty()) workspaces.firstOrNull { ws -> ws.threads.any { it.thread_id == entry.thread_id } }?.let { return it.workspace_id }
    workspaces.firstOrNull { it.workspace_id == COMPANIONS_WORKSPACE_ID }?.let { return it.workspace_id }
    return workspaces.firstOrNull { it.label.equals("Companions", ignoreCase = true) }?.workspace_id.orEmpty()
}

/** The daemon's Companions workspace (it holds every companion's thread). */
internal const val COMPANIONS_WORKSPACE_ID = "verde-companions"
/** R10: the core's per-change selector prefix (`companion_change:<key>`). */
internal const val CHANGE_SELECTOR = "companion_change:"

/**
 * The drawer's Companions row and Home's card. [needsYou] counts what needs the user across the
 * companions; [onOpen] opens the companion sheet (Create when there are none).
 */
internal data class CompanionShortcut(val count: Int, val needsYou: Int, val avatar: AvatarSpec, val onOpen: () -> Unit,
    val status: CompanionsStatus = CompanionsStatus.Ready)

/** Where the host's companion list stands, for the shortcut row and the sheet's placeholder. */
internal enum class CompanionsStatus { Loading, Ready, Unsupported, Failed }

/** Refusals that mean the host (or its gateway) predates the v2 companion RPCs. */
private val UNSUPPORTED_COMPANION_CODES = setOf("unsupported", "method_not_found", "unknown_method", "scope_denied", "forbidden", "method_not_allowed")

internal fun companionsStatus(view: CompanionView?): CompanionsStatus {
    if (view == null) return CompanionsStatus.Loading
    if (!view.supported) return CompanionsStatus.Unsupported
    if (view.loaded) return CompanionsStatus.Ready
    val error = view.error ?: return CompanionsStatus.Loading
    val code = error.rpc_code ?: error.code
    return if (code in UNSUPPORTED_COMPANION_CODES || error.code in UNSUPPORTED_COMPANION_CODES) CompanionsStatus.Unsupported else CompanionsStatus.Failed
}

internal const val COMPANIONS_UPDATE_TEXT = "Update verde on your computer to use companions"

/** The row's subtitle while the list isn't usable yet; null once it is. */
internal fun companionsStatusText(status: CompanionsStatus): String? = when (status) {
    CompanionsStatus.Ready -> null
    CompanionsStatus.Loading -> "Loading\u2026"
    CompanionsStatus.Unsupported -> COMPANIONS_UPDATE_TEXT
    CompanionsStatus.Failed -> "Couldn't load companions. Tap to retry."
}

/** Settling predicate and error message for `createOnHost` when waiting on a secondary host's companion list. */
internal fun companionHostReadySettled(view: CompanionView?): Boolean = when (companionsStatus(view)) {
    CompanionsStatus.Ready, CompanionsStatus.Unsupported -> true
    CompanionsStatus.Failed -> view?.loading == false
    CompanionsStatus.Loading -> false
}

internal fun companionHostUnavailableMessage(view: CompanionView?): String? = when (companionsStatus(view)) {
    CompanionsStatus.Ready -> null
    CompanionsStatus.Unsupported -> COMPANIONS_UPDATE_TEXT
    CompanionsStatus.Failed -> view?.error?.let(::companionError) ?: "The selected home machine is not ready yet."
    CompanionsStatus.Loading -> "The selected home machine is not ready yet."
}

/**
 * The Companions row shows whenever the pref is on and a host is selected, even before (or
 * without) a loaded list, so the feature is always findable. Home's card needs a loaded, empty list.
 */
internal fun companionShortcutVisible(prefOn: Boolean, hostSelected: Boolean): Boolean = prefOn && hostSelected

/** Home's "Create your first companion" card: shortcuts on, the list loaded, and no companions yet. */
internal fun homeCompanionCardVisible(shortcut: CompanionShortcut?): Boolean =
    shortcut != null && shortcut.status == CompanionsStatus.Ready && shortcut.count == 0

/** With the Companions row shown, it stands for `verde-companions`: the workspace isn't listed again. */
internal fun withoutCompanionsWorkspace(items: List<Workspace>, companionsRow: Boolean): List<Workspace> =
    if (companionsRow) items.filter { it.workspace_id != COMPANIONS_WORKSPACE_ID } else items

/** "Companions, 2 need you" (TalkBack name of the drawer row). */
internal fun companionShortcutLabel(shortcut: CompanionShortcut): String = when {
    shortcut.status != CompanionsStatus.Ready -> "Companions, ${companionsStatusText(shortcut.status)}"
    shortcut.count == 0 -> "Companions, create your first companion"
    shortcut.needsYou > 0 -> "Companions, ${needsLabel(shortcut.needsYou)}"
    else -> "Companions"
}

/** R1: the harness Create preselects: the new-chat default, else the first available one, else Claude. */
internal fun defaultHarness(chat: ManageNewChat?): String? {
    if (chat == null || chat.loading && chat.providers.isEmpty()) return null
    val enabled = chat.providers.filter { it.enabled }
    return chat.selection.provider?.takeIf { p -> enabled.any { it.id == p } } ?: enabled.firstOrNull()?.id ?: "claude"
}

/** R1: [provider]'s default model as the composer picks it; null until that harness's catalog has loaded. */
internal fun defaultModel(chat: ManageNewChat?, provider: String): String? {
    if (chat == null || chat.loading || chat.selection.provider != provider) return null
    val models = chat.catalogs.models
    return chat.selection.model?.takeIf { m -> models.isEmpty() || models.any { it.id == m } } ?: models.firstOrNull { it.enabled }?.id
}

/** Records that [companionId] was asked from (ws, thread); one chip per companion per chat. */
internal fun askedAdding(asked: Map<String, List<String>>, workspaceId: String, threadId: String, companionId: String): Map<String, List<String>> {
    val key = workspaceId + "\u001f" + threadId
    return asked + (key to (asked[key].orEmpty().filter { it != companionId } + companionId))
}

/**
 * What the composer's [selection] changes in [entry]'s brain; null when nothing (never clears provider
 * or model). An effort of "" is a picked Default; the core sends null when nobody picked one.
 */
internal fun brainPatch(entry: CompanionEntry, selection: ChatSelection): CompanionPatch? {
    val provider = selection.provider?.takeIf { it.isNotEmpty() } ?: return null
    return CompanionPatch(provider = provider, model = selection.model?.takeIf { it.isNotEmpty() },
        effort = selection.effort, speed = selection.speed?.takeIf { it.isNotEmpty() }).against(entry)
}

/**
 * The `chat_watch` to send when the watched companion thread goes from [previous] to [target]:
 * watch the new one (the core replaces the old), unwatch when there's none, nothing when unchanged.
 */
internal fun watchChange(previous: Pair<String, String>?, target: Pair<String, String>?): Pair<Pair<String, String>, Boolean>? = when {
    target == previous -> null
    target != null -> target to true
    else -> previous!! to false
}

/** "All workspaces" or "3 workspaces" (Works across). */
internal fun scopeLabel(entry: CompanionEntry): String = when {
    entry.scope != CompanionScope.`selected` -> "All workspaces"
    entry.scope_workspace_ids.size == 1 -> "1 workspace"
    else -> "${entry.scope_workspace_ids.size} workspaces"
}

// ---- Crew and status ----

/** Daemon link status → the shared orchestration status; unknown values read as idle. */
internal fun crewStatus(link: CompanionLink): ChildStatus = ChildStatus.parse(link.status) ?: ChildStatus.Idle
internal val ChildStatus.needsYou get() = this == ChildStatus.WaitingApproval
internal val ChildStatus.running get() = this == ChildStatus.Running

/** Shown crew: hidden links dropped; needs-you first, then running, then most recent. */
internal fun visibleCrew(crew: CompanionCrew?): List<CompanionLink> =
    crew?.links.orEmpty().filterNot { it.hidden }.sortedWith(
        compareByDescending<CompanionLink> { crewStatus(it).needsYou }
            .thenByDescending { crewStatus(it).running }
            .thenByDescending { it.updated_at_ms }
            .thenBy { it.link_id })

internal data class CompanionPulse(val needsYou: Int, val running: Int)

/** Every companion's conversation thread id; chat lists hide them (they live behind the bubble). */
internal fun companionThreadIds(companions: List<CompanionEntry>?): Set<String> =
    companions.orEmpty().map { it.thread_id }.filter { it.isNotEmpty() }.toSet()

/** One row of the sheet's activity panel: a crew link, or another chat running anywhere on the machine. */
internal data class CompanionActivity(val workspaceId: String, val threadId: String, val title: String, val status: ChildStatus,
    val linkId: String? = null) {
    val key get() = linkId?.let { "l:$it" } ?: "c:$workspaceId\u001f$threadId"
}

private fun runningChatPane(pane: Pane) = pane.kind == "chat" && !pane.needs_you && pane.thread_id != null && activeStatus(pane.status)

/**
 * The activity panel: the companion's crew plus every other chat running machine-wide (chats
 * started elsewhere, e.g. from the CLI, are not linked to the companion), deduplicated by
 * workspace and thread. A crew link whose chat is running reads as running unless it needs the
 * user. [hidden] (companion conversations) never appear. Needs-you first, then running.
 */
internal fun companionActivity(panes: List<Pane>, crew: List<CompanionLink>, hidden: Set<String> = emptySet(),
    attentionRunning: List<dev.verdeai.core.AttentionChat>? = null): List<CompanionActivity> {
    // C11: the core's `running` list when the host has it; open panes only on older hosts.
    val running: Map<Pair<String, String>, String> = attentionRunning?.associate { (it.workspace_id to it.thread_id) to it.title }
        ?: panes.filter(::runningChatPane).associate { (it.workspace_id to it.thread_id!!) to it.title }
    val seen = HashSet<Pair<String, String>>()
    val rows = ArrayList<CompanionActivity>()
    crew.forEach { link ->
        val chat = link.workspace_id to link.local_thread_id
        if (link.local_thread_id in hidden || !seen.add(chat)) return@forEach
        val status = crewStatus(link).let { if (!it.needsYou && chat in running) ChildStatus.Running else it }
        rows += CompanionActivity(link.workspace_id, link.local_thread_id, childTitle(link.local_thread_id, link.title), status, link.link_id)
    }
    running.forEach { (chat, title) ->
        if (chat.second in hidden || !seen.add(chat)) return@forEach
        rows += CompanionActivity(chat.first, chat.second, title.ifBlank { "Chat" }, ChildStatus.Running)
    }
    return rows.sortedWith(compareByDescending<CompanionActivity> { it.status.needsYou }.thenByDescending { it.status.running })
}

/**
 * Counts across every workspace: Home panes flagged for attention plus crew links needing the
 * user (deduplicated by chat), and the running rows of [companionActivity], so the header's
 * running count always matches the activity panel.
 */
internal fun companionPulse(panes: List<Pane>, crew: List<CompanionLink>, hidden: Set<String> = emptySet(),
    attentionRunning: List<dev.verdeai.core.AttentionChat>? = null): CompanionPulse {
    // Without the core's attention view (older hosts' first frames): panes the core marks needs_you.
    val flagged = panes.filter { it.needs_you }
    val flaggedChats = flagged.mapNotNull { p -> p.thread_id?.let { p.workspace_id to it } }.toSet()
    val needs = flagged.size + crew.count { crewStatus(it).needsYou && (it.workspace_id to it.local_thread_id) !in flaggedChats }
    return CompanionPulse(needs, companionActivity(panes, crew, hidden, attentionRunning).count { it.status.running })
}

/** "1 needs you" / "3 need you". */
internal fun needsLabel(count: Int): String = if (count == 1) "1 needs you" else "$count need you"

/** The crew pill: "2 running · 1 waiting · 1 done"; null when there is no crew. */
internal fun crewSummary(crew: List<CompanionLink>): String? = activitySummary(crew.map(::crewStatus))

/** The activity pill: "2 running · 1 waiting · 1 done"; null when there is nothing to show. */
internal fun activitySummary(statuses: List<ChildStatus>): String? {
    if (statuses.isEmpty()) return null
    val running = statuses.count { it.running }
    val waiting = statuses.count { it.needsYou }
    val done = statuses.count { it == ChildStatus.Completed }
    val parts = listOfNotNull(running.takeIf { it > 0 }?.let { "$it running" }, waiting.takeIf { it > 0 }?.let { "$it waiting" },
        done.takeIf { it > 0 }?.let { "$it done" })
    return parts.joinToString(" \u00b7 ").ifEmpty { if (statuses.size == 1) "1 in crew" else "${statuses.size} in crew" }
}

/** The sheet header's small status suffix: needs first, then running; nothing when idle. */
internal fun companionHeaderSuffix(needs: Int, running: Int): String? = when {
    needs > 0 -> needsLabel(needs)
    running > 0 -> "$running running"
    else -> null
}

internal fun companionStatusLine(pulse: CompanionPulse): String = when {
    pulse.needsYou == 1 -> "1 thing needs you"
    pulse.needsYou > 1 -> "${pulse.needsYou} things need you"
    pulse.running == 1 -> "1 chat running"
    pulse.running > 1 -> "${pulse.running} chats running"
    else -> "Ready when you are"
}

/** Avatar state from real signals only: offline reads as blocked, approval outranks work. */
internal fun avatarStateOf(online: Boolean, approval: Boolean, working: Boolean, failed: Boolean = false): CompanionState = when {
    !online || failed -> CompanionState.Blocked
    approval -> CompanionState.Waiting
    working -> CompanionState.Working
    else -> CompanionState.Idle
}

// ---- Brain (pure, unit tested) ----

/** How a brain change is applied to the companion's conversation. */
internal enum class BrainChange {
    /** Nothing changed. */
    None,
    /** Same provider, an empty thread, or no thread yet: change the selection in place. */
    InPlace,
    /** A different provider on a conversation that already has history: the daemon hands it off (same thread). */
    HandOff,
}

/**
 * [threadProvider] is the companion thread's current provider (null when unknown), [threadEmpty]
 * true when it has no messages and no running turn. A provider can't switch under a live
 * provider session, so only that case is handed off by the daemon (`companion_brain_switch`).
 */
internal fun classifyBrainChange(threadId: String, threadProvider: String?, threadEmpty: Boolean, current: ChatSelection, target: ChatSelection): BrainChange {
    if (target.provider == current.provider && target.model == current.model && target.effort == current.effort && target.speed == current.speed) return BrainChange.None
    if (threadId.isEmpty() || threadEmpty) return BrainChange.InPlace
    return if (threadProvider == null || target.provider == threadProvider) BrainChange.InPlace else BrainChange.HandOff
}

/** "Claude · Opus 5.6 · High"; parts that are unknown are left out. */
internal fun brainLabel(provider: String?, model: String?, effort: String?): String =
    listOf(provider, model, effort).mapNotNull { it?.trim()?.takeIf { part -> part.isNotEmpty() } }.joinToString(" \u00b7 ").ifEmpty { "Default brain" }

/** The new-chat selection with [model]/[effort]/[speed] applied where the provider's catalog offers them. */
internal fun brainSelection(chat: ManageNewChat, model: String?, effort: String?, speed: String?): ChatSelection {
    val c = chat.catalogs
    var next = chat.selection
    if (model != null && c.models.any { it.id == model && it.enabled }) next = next.copy(model = model)
    if (effort != null && c.efforts.any { it.id == effort && it.enabled }) next = next.copy(effort = effort)
    if (speed != null && c.speeds.any { it.id == speed && it.enabled }) next = next.copy(speed = speed)
    return next
}
// ---- Brain switch (pure, unit tested) ----

/** The provider part of a daemon brain label ("Codex · gpt-5" → "Codex"). */
internal fun brainProviderOf(label: String): String = label.substringBefore(" \u00b7 ").trim()

/** Header status while the companion changes brains; null when nothing is in progress. */
internal fun handoffStatus(switch: CompanionBrainSwitch?): String? = when (switch?.status) {
    null -> null
    "pending" -> "Switching brain\u2026"
    "briefing" -> "Handing off to ${brainProviderOf((switch?.to ?: "")).ifEmpty { "the new brain" }}\u2026"
    "switched" -> "Switched to ${brainProviderOf((switch?.to ?: "")).ifEmpty { "the new brain" }}"
    else -> null
}

/** Confirm dialog for switching an ongoing conversation's provider: title and body. */
internal fun brainSwitchDialog(name: String, from: String?, to: String): Pair<String, String> {
    val outgoing = from?.takeIf { it.isNotBlank() } ?: "The current brain"
    return "Switch $name to $to?" to "$name keeps this conversation. $outgoing will write a quick handoff brief first, then $to takes over with the brief and recent history."
}

internal fun brainSwitchError(code: String?, name: String): String = when (code) {
    "companion_busy" -> "$name is still working. Wait for the current turn to finish, then switch."
    "busy" -> "Still switching brains."
    "invalid_params" -> "Choose a model for $name's new brain."
    "offline", "unavailable" -> "Connect to the host first."
    "unknown_method", "method_not_found", "unsupported" -> "Update verde on the computer to switch brains."
    else -> "Couldn't switch $name's brain. Try again."
}

/** Notification title for a companion's chat: "Juniper: <title>". */
internal fun companionNotificationTitle(name: String?, title: String): String {
    val who = name?.trim().orEmpty()
    if (who.isEmpty()) return title
    // Already the companion's own title ("Juniper", "Juniper · Fix CI"): never "Juniper: Juniper".
    if (title.trim().equals(who, ignoreCase = true) || title.trim().startsWith("$who \u00b7 ", ignoreCase = true)) return title.trim()
    return if (title.isBlank()) who else "$who: $title"
}
/**
 * Process-wide index of companion threads per host, memory only, so notifications raised while
 * Verde runs can be titled with the companion's name. Empty after a cold start until a list loads.
 * Thread ids are unique per host, so the workspace isn't part of the key.
 */
internal object CompanionThreads {
    @Volatile private var names: Map<String, String> = emptyMap()
    private fun key(host: String, thread: String) = host + "\u001f" + thread

    @Synchronized fun update(hostId: String, companions: List<CompanionEntry>?) {
        val prefix = hostId + "\u001f"
        val kept = names.filterKeys { !it.startsWith(prefix) }
        val added = companions.orEmpty().filter { it.thread_id.isNotEmpty() }.associate { key(hostId, it.thread_id) to it.displayName }
        names = kept + added
    }

    @Suppress("UNUSED_PARAMETER")
    fun name(hostId: String?, workspaceId: String?, threadId: String?): String? {
        if (hostId == null || threadId == null) return null
        return names[key(hostId, threadId)]
    }
}

// ---- Core session (unit tested with a fake core) ----

/** The slice of a host core the companion needs; tests substitute a fake. */
internal interface CompanionCore {
    val views: StateFlow<Map<String, JsonElement>>
    val operations: StateFlow<OperationsQuery?>
    suspend fun query(selector: String): JsonElement
    suspend fun send(event: (Long, Long) -> Event)
}

private class HostCompanionCore(private val host: CoreHost) : CompanionCore {
    override val views get() = host.views
    override val operations get() = host.operations
    override suspend fun query(selector: String) = host.query(selector)
    override suspend fun send(event: (Long, Long) -> Event) = host.send(event)
}

internal sealed interface CompanionSave {
    /** [id] is the new companion's id after a create (when the core reported it). */
    data class Saved(val id: String? = null) : CompanionSave
    data object Unchanged : CompanionSave
    data class Failed(val message: String, val code: String? = null) : CompanionSave
}

/** A new companion works everywhere until its workspaces are set, so a failure there must be said. */
internal const val COMPANION_SCOPE_NOT_SET = "Created, but the workspace choice wasn't saved: it works in all your workspaces. Choose them again in its settings."

/** Failure text for a settled companion intent (contract §4 error codes). */
internal fun companionError(error: LocalError?): String = when (error?.code) {
    null -> "Something went wrong. Try again."
    "offline", "unavailable", "cancelled" -> "Connect to the host first."
    "insufficient_scope" -> "This phone isn't allowed to change companions. Pair again with chat access."
    "unsupported", "method_not_found", "unknown_method" -> "Update verde on the computer to use companions."
    "invalid_name" -> "Give your companion a name (up to 32 bytes)."
    "duplicate_name" -> "Another companion already has that name."
    "too_many_companions" -> "You can have up to $MAX_COMPANIONS companions."
    "invalid_look", "invalid_shape", "invalid_color", "invalid_scope" -> "Update verde on the computer to use this appearance."
    "not_found" -> "That companion was removed on another device."
    "stale_revision", "conflict" -> "Companions changed on another device. Try again."
    "busy" -> "Still saving. Try again in a moment."
    "companion_busy" -> "Your companion is still working. Wait for the current turn to finish, then try again."
    "invalid_params" -> "The host couldn't accept that change. Check the name, brain and standing orders (up to 1 KB)."
    else -> error.message.ifBlank { "Something went wrong. Try again." }
}

/** Why a choice made in the companion's composer wasn't saved. Same wording as iOS's `companionBrainErrorText`. */
internal fun brainSaveError(code: String?): String = when (code) {
    "offline", "unavailable", "not_loaded" -> "Couldn't reach the computer, so that change wasn't saved."
    // Sent, but the answer never came: it may have been saved.
    null, "failed", "network", "timeout", "cancelled", "server_unavailable" -> "Lost the connection while saving. Check the setting and try again."
    "insufficient_scope", "scope_denied" -> "This phone isn't allowed to change companions. Pair again with chat access."
    "companion_busy" -> "Your companion is still working. Wait for the current turn to finish, then try again."
    "not_found" -> "That companion was removed on another device."
    else -> "The computer didn't accept that change, so it wasn't saved."
}

/** What [entry] has saved, as a composer selection ("" is the harness default). Access is the chat's own. */
internal fun savedSelection(entry: CompanionEntry) = ChatSelection(provider = entry.provider.ifEmpty { null }, model = entry.model.ifEmpty { null },
    effort = entry.effort.ifEmpty { null }, speed = entry.speed.ifEmpty { null })

/** One `companion_update`: only non-null fields change. */
internal data class CompanionPatch(
    val name: String? = null, val look: String? = null, val shape: String? = null, val color: String? = null,
    val scope: String? = null, val scopeWorkspaceIds: List<String>? = null, val autonomy: String? = null,
    val provider: String? = null, val model: String? = null, val orders: String? = null, val sortIndex: Long? = null,
    /** R2: true makes it the lead (the daemon clears the others). */
    val lead: Boolean? = null,
    /** R2: "may create routines freely" (proposals skip the approval card). */
    val routinesFreely: Boolean? = null,
    /** R3: reasoning effort and speed ("" = the harness default). */
    val effort: String? = null, val speed: String? = null,
) {
    /** Only the fields that differ from [entry]; null when nothing changes. */
    fun against(entry: CompanionEntry): CompanionPatch? {
        val p = CompanionPatch(
            name = name?.takeIf { it != entry.name }, look = look?.takeIf { it != entry.look.name },
            shape = shape?.takeIf { it != entry.shape.name }, color = color?.takeIf { it != entry.color },
            scope = scope?.takeIf { it != entry.scope.name },
            scopeWorkspaceIds = scopeWorkspaceIds?.takeIf { it.toSet() != entry.scope_workspace_ids.toSet() || (scope ?: entry.scope.name) != entry.scope.name },
            autonomy = autonomy?.takeIf { it != entry.autonomy.name }, provider = provider?.takeIf { it != entry.provider },
            model = model?.takeIf { it != entry.model }, orders = orders?.takeIf { it != entry.orders }, sortIndex = sortIndex?.takeIf { it != entry.sort_index },
            lead = lead?.takeIf { it != entry.lead },
            routinesFreely = routinesFreely?.takeIf { it != entry.routines_freely },
            effort = effort?.takeIf { it != entry.effort }, speed = speed?.takeIf { it != entry.speed })
        return p.takeIf { it != CompanionPatch() }
    }
}

/** A new companion (`companion_create`); scope is always `all`, so it is never asked for. */
internal data class CompanionDraft(
    val name: String, val look: String = "cubby", val shape: String = "cube", val color: String = "auto",
    val autonomy: String = "steady", val provider: String = "", val model: String = "", val orders: String = "",
    /** R3: reasoning effort and speed; "" = the harness default. */
    val effort: String = "", val speed: String = "",
)

/**
 * One host's companions: reads the `companion` selector (kept live by the core) and sends one
 * intent per change, settling it through `operations`.
 */
internal class CompanionSession(private val core: CompanionCore, private val scope: CoroutineScope) {
    private val mutableView = MutableStateFlow<CompanionView?>(null)
    val view = mutableView.asStateFlow()
    private val saving = Mutex()

    init {
        scope.launch {
            // `companion` appears in `views` only after its first change, so seed it once.
            mutableView.value = decode(try { core.query(COMPANION_SELECTOR) } catch (e: CancellationException) { throw e } catch (_: Exception) { null }) ?: mutableView.value
            core.views.map { it[COMPANION_SELECTOR] }.filterNotNull().distinctUntilChanged().collect { value ->
                decode(value)?.let { mutableView.value = it }
            }
        }
    }

    private fun decode(value: JsonElement?): CompanionView? = value?.let {
        try { CoreJson.decodeFromJsonElement<CompanionQuery>(it).data } catch (_: Exception) { null }
    }

    /** Sends one intent; null when the core refused it or closed during teardown/host-switch. */
    private suspend fun dispatch(build: (Long, Long, String) -> Event): String? {
        val id = UUID.randomUUID().toString()
        return try { core.send { n, w -> build(n, w, id) }; id }
        catch (e: CancellationException) { throw e }
        catch (_: CoreInputRejected) { null }
        catch (_: Exception) { null }
    }

    private suspend fun settled(id: String, timeoutMs: Long): Operation? = withTimeoutOrNull(timeoutMs) {
        core.operations.mapNotNull { q -> q?.data?.items?.find { it.intent_id == id }?.takeIf { it.state != "pending" } }.first()
    }

    /** Sends a mutation and waits for it to settle. */
    private suspend fun mutate(build: (Long, Long, String) -> Event): Pair<String, CompanionSave> = saving.withLock {
        if (view.value?.loaded != true) return "" to CompanionSave.Failed("Companions haven't loaded yet.", "not_loaded")
        val id = dispatch(build) ?: return "" to CompanionSave.Failed("Couldn't send that to the core. Try again.", "rejected")
        val op = settled(id, SAVE_TIMEOUT_MS) ?: return id to CompanionSave.Failed("The host didn't answer. Try again.", "timeout")
        if (op.state == "succeeded") id to CompanionSave.Saved() else id to CompanionSave.Failed(companionError(op.error), op.error?.code)
    }

    suspend fun refresh() { dispatch { n, w, id -> EventCompanionRefresh(now_ms = n, wall_time_ms = w, intent_id = id) } }

    suspend fun refreshCrew(workspaceId: String, threadId: String) {
        if (workspaceId.isEmpty() || threadId.isEmpty()) return
        dispatch { n, w, id -> EventCompanionCrewRefresh(now_ms = n, wall_time_ms = w, intent_id = id, workspace_id = workspaceId, thread_id = threadId) }
    }

    suspend fun create(draft: CompanionDraft): CompanionSave {
        // R1: a companion always has an explicit harness and model.
        if (draft.provider.isBlank() || draft.model.isBlank()) return CompanionSave.Failed("Choose a harness and a model.", "invalid_params")
        val (intent, result) = mutate { n, w, id -> EventCompanionCreate(now_ms = n, wall_time_ms = w, intent_id = id, name = cleanCompanionName(draft.name),
            look = draft.look, shape = draft.shape, color = draft.color, autonomy = draft.autonomy,
            provider = draft.provider, model = draft.model, orders = draft.orders.ifEmpty { null },
            effort = draft.effort.ifEmpty { null }, speed = draft.speed.ifEmpty { null }) }
        if (result !is CompanionSave.Saved) return result
        // The core records the new id for this intent (`last_created`).
        val created = view.value?.last_created?.takeIf { it.intent_id == intent }?.companion_id
            ?: withTimeoutOrNull(REREAD_TIMEOUT_MS) { view.mapNotNull { v -> v?.last_created?.takeIf { it.intent_id == intent }?.companion_id }.first() }
        return CompanionSave.Saved(created)
    }

    /** Creates a companion, limits it to [scopeIds] (null = all workspaces) and makes it the active one. */
    suspend fun createScoped(draft: CompanionDraft, scopeIds: List<String>?): CompanionSave {
        val created = create(draft)
        if (created !is CompanionSave.Saved) return created
        val limited = scopeIds == null || created.id != null &&
            update(created.id, CompanionPatch(scope = "selected", scopeWorkspaceIds = scopeIds)) !is CompanionSave.Failed
        if (!limited) return CompanionSave.Failed(COMPANION_SCOPE_NOT_SET, "scope_not_set")
        if (created.id != null) setActive(created.id)
        return created
    }

    suspend fun update(id: String, patch: CompanionPatch): CompanionSave {
        val entry = view.value?.companions?.firstOrNull { it.id == id } ?: return CompanionSave.Failed(companionError(LocalError(code = "not_found", message = "")), "not_found")
        val changed = patch.against(entry) ?: return CompanionSave.Unchanged
        return mutate { n, w, rid -> EventCompanionUpdate(now_ms = n, wall_time_ms = w, intent_id = rid, id = id,
            name = changed.name?.let(::cleanCompanionName), look = changed.look, shape = changed.shape, color = changed.color,
            scope = changed.scope, scope_workspace_ids = changed.scopeWorkspaceIds, autonomy = changed.autonomy,
            provider = changed.provider, model = changed.model, orders = changed.orders?.let(::cleanOrders), sort_index = changed.sortIndex,
            lead = changed.lead, routines_freely = changed.routinesFreely,
            effort = changed.effort, speed = changed.speed) }.second
    }

    suspend fun delete(id: String): CompanionSave =
        mutate { n, w, rid -> EventCompanionDelete(now_ms = n, wall_time_ms = w, intent_id = rid, id = id) }.second

    suspend fun setActive(id: String): CompanionSave {
        val v = view.value
        if (v != null && activeCompanion(v.companions, v.active_id)?.id == id) return CompanionSave.Unchanged
        return mutate { n, w, rid -> EventCompanionSetActive(now_ms = n, wall_time_ms = w, intent_id = rid, id = id) }.second
    }

    // ---- R2 panels: each its own core selector, re-read by the core on `companions` changes ----

    private fun <T> panel(selector: String, decode: (JsonElement) -> T?): StateFlow<T?> {
        val flow = MutableStateFlow<T?>(null)
        scope.launch {
            core.views.map { it[selector] }.filterNotNull().distinctUntilChanged().collect { value ->
                try { decode(value) } catch (_: Exception) { null }?.let { flow.value = it }
            }
        }
        return flow.asStateFlow()
    }

    val activity = panel("companion_activity") { CoreJson.decodeFromJsonElement<CompanionActivityQuery>(it).data }
    val memory = panel("companion_memory") { CoreJson.decodeFromJsonElement<CompanionMemoryQuery>(it).data }
    val skills = panel("companion_skills") { CoreJson.decodeFromJsonElement<CompanionSkillsQuery>(it).data }
    val files = panel("companion_files") { CoreJson.decodeFromJsonElement<CompanionFilesQuery>(it).data }
    val needsYou = panel("companion_needs_you") { CoreJson.decodeFromJsonElement<CompanionNeedsYouQuery>(it).data }
    val crewIndex = panel("companion_crew_index") { CoreJson.decodeFromJsonElement<CompanionCrewIndexQuery>(it).data }

    suspend fun refreshActivity(id: String) { dispatch { n, w, rid -> EventCompanionActivityRefresh(now_ms = n, wall_time_ms = w, intent_id = rid, id = id) } }
    suspend fun refreshMemory(id: String) { dispatch { n, w, rid -> EventCompanionMemoryRefresh(now_ms = n, wall_time_ms = w, intent_id = rid, id = id) } }
    suspend fun refreshSkills(id: String) { dispatch { n, w, rid -> EventCompanionSkillsRefresh(now_ms = n, wall_time_ms = w, intent_id = rid, id = id) } }
    suspend fun openSkill(id: String, name: String) { dispatch { n, w, rid -> EventCompanionSkillOpen(now_ms = n, wall_time_ms = w, intent_id = rid, id = id, name = name) } }
    suspend fun refreshFiles(id: String, sharedBy: String) { dispatch { n, w, rid -> EventCompanionFilesRefresh(now_ms = n, wall_time_ms = w, intent_id = rid, id = id, shared_by = sharedBy) } }
    suspend fun moreFiles(id: String) { dispatch { n, w, rid -> EventCompanionFilesMore(now_ms = n, wall_time_ms = w, intent_id = rid, id = id) } }
    suspend fun refreshNeedsYou(id: String?) { dispatch { n, w, rid -> EventCompanionNeedsYouRefresh(now_ms = n, wall_time_ms = w, intent_id = rid, id = id) } }
    suspend fun refreshCrewIndex() { dispatch { n, w, rid -> EventCompanionCrewIndexRefresh(now_ms = n, wall_time_ms = w, intent_id = rid) } }

    suspend fun writeMemory(id: String, file: String, body: String, expectedFingerprint: String?): CompanionSave =
        mutate { n, w, rid -> EventCompanionMemoryWrite(now_ms = n, wall_time_ms = w, intent_id = rid, id = id, file = file, body = body, expected_fingerprint = expectedFingerprint) }.second
    suspend fun undoMemory(id: String, memoryId: String): CompanionSave =
        mutate { n, w, rid -> EventCompanionMemoryUndo(now_ms = n, wall_time_ms = w, intent_id = rid, id = id, memory_id = memoryId) }.second
    suspend fun writeSkill(id: String, name: String, content: String, expectedFingerprint: String?): CompanionSave =
        mutate { n, w, rid ->
            EventCompanionSkillWrite(
                now_ms = n,
                wall_time_ms = w,
                intent_id = rid,
                id = id,
                name = name,
                content = content,
                expected_fingerprint = expectedFingerprint,
            )
        }.second
    suspend fun removeSkill(id: String, name: String): CompanionSave =
        mutate { n, w, rid -> EventCompanionSkillRemove(now_ms = n, wall_time_ms = w, intent_id = rid, id = id, name = name) }.second
    suspend fun resolveRoutine(id: String, scheduleId: String, approve: Boolean): CompanionSave =
        mutate { n, w, rid -> EventCompanionRoutineResolve(now_ms = n, wall_time_ms = w, intent_id = rid, id = id, schedule_id = scheduleId, approve = approve) }.second
    suspend fun resolveAccess(id: String, requestId: String, action: String): CompanionSave =
        mutate { n, w, rid -> EventCompanionAccessResolve(now_ms = n, wall_time_ms = w, intent_id = rid, id = id, request_id = requestId, action = action) }.second
    /** R5: approve or deny the companion's own request to raise its autonomy or routines setting. */
    suspend fun resolveSelfChange(id: String, requestId: String, approve: Boolean): CompanionSave =
        mutate { n, w, rid -> EventCompanionSelfChangeResolve(now_ms = n, wall_time_ms = w, intent_id = rid, id = id, request_id = requestId, approve = approve) }.second
    /** Snooze, unsnooze, dismiss, or retire a pending user decision from Needs you. */
    suspend fun updateDecision(id: String, decisionId: String, action: String, snoozeMs: Long? = null, note: String? = null): CompanionSave =
        mutate { n, w, rid -> EventCompanionDecisionUpdate(now_ms = n, wall_time_ms = w, intent_id = rid, id = id, decision_id = decisionId, action = action, snooze_ms = snoozeMs, note = note) }.second
    /** R2 @mention: the text goes to the companion's own thread with a link back to this chat. */
    suspend fun ask(id: String, text: String, workspaceId: String, threadId: String): CompanionSave =
        mutate { n, w, rid -> EventCompanionAsk(now_ms = n, wall_time_ms = w, intent_id = rid, id = id, text = text, workspace_id = workspaceId, thread_id = threadId) }.second

    // ---- R9 rules and commitments (optimistic in the core; a refusal rolls back and fails the intent) ----

    val rules = panel("companion_rules") { CoreJson.decodeFromJsonElement<CompanionRulesQuery>(it).data }
    val commitments = panel("companion_commitments") { CoreJson.decodeFromJsonElement<CompanionCommitmentsQuery>(it).data }

    suspend fun loadRules(companionId: String) { dispatch { n, w, rid -> EventCompanionRulesLoad(now_ms = n, wall_time_ms = w, intent_id = rid, companion_id = companionId) } }
    suspend fun loadCommitments(companionId: String, includeResolved: Boolean) {
        dispatch { n, w, rid -> EventCompanionCommitmentsLoad(now_ms = n, wall_time_ms = w, intent_id = rid, companion_id = companionId, include_resolved = includeResolved) }
    }
    suspend fun upsertRule(companionId: String, draft: RuleDraft): CompanionSave = mutate { n, w, rid ->
        EventCompanionRuleUpsert(now_ms = n, wall_time_ms = w, intent_id = rid, companion_id = companionId, id = draft.id,
            scope = draft.scope.name, workspace_id = draft.workspaceId.takeIf { draft.scope != CompanionRuleScope.`global` },
            thread_id = draft.threadId.takeIf { draft.scope == CompanionRuleScope.`thread` }, text = cleanRuleText(draft.text),
            manual_only = draft.manualOnly, no_watch = draft.noWatch, no_link = draft.noLink)
    }.second.ruleFailure()
    suspend fun deleteRule(companionId: String, ruleId: String): CompanionSave =
        mutate { n, w, rid -> EventCompanionRuleDelete(now_ms = n, wall_time_ms = w, intent_id = rid, companion_id = companionId, id = ruleId) }.second.ruleFailure()
    suspend fun updateCommitment(companionId: String, id: String, status: CompanionCommitmentStatus): CompanionSave =
        mutate { n, w, rid -> EventCompanionCommitmentUpdate(now_ms = n, wall_time_ms = w, intent_id = rid, companion_id = companionId, id = id, status = status.name) }.second.ruleFailure()

    // ---- R10 change-chip detail: `companion_change:<key>` views, cached by the core ----

    val changes: StateFlow<Map<String, CompanionChangeView>?> = MutableStateFlow<Map<String, CompanionChangeView>?>(null).also { flow ->
        scope.launch {
            core.views.map { views -> views.filterKeys { it.startsWith(CHANGE_SELECTOR) } }.distinctUntilChanged().collect { raw ->
                flow.value = raw.entries.mapNotNull { (k, v) ->
                    (try { CoreJson.decodeFromJsonElement<CompanionChangeQuery>(v).data } catch (_: Exception) { null })?.let { k.removePrefix(CHANGE_SELECTOR) to it }
                }.toMap()
            }
        }
    }.asStateFlow()

    suspend fun loadChange(ref: ChangeRef) {
        dispatch { n, w, rid -> EventCompanionChangeLoad(now_ms = n, wall_time_ms = w, intent_id = rid, companion_id = ref.companionId,
            change_id = ref.changeId, tool_call_id = ref.toolCallId, workspace_id = ref.workspaceId, thread_id = ref.threadId) }
    }

    // ---- Decisions: what the companion may decide by itself, and the log of who decided what ----

    val delegations = panel("companion_delegations") { CoreJson.decodeFromJsonElement<CompanionDelegationsQuery>(it).data }
    val decisionAudit = panel("companion_decision_audit") { CoreJson.decodeFromJsonElement<CompanionDecisionAuditQuery>(it).data }

    suspend fun loadDelegations(companionId: String) {
        dispatch { n, w, rid -> EventCompanionDelegations(now_ms = n, wall_time_ms = w, intent_id = rid, companion_id = companionId) }
    }
    /** The newest page, or the one after [last]. */
    suspend fun loadDecisionAudit(companionId: String, last: CompanionDecisionAuditItem? = null) {
        dispatch { n, w, rid -> EventCompanionDecisionAudit(now_ms = n, wall_time_ms = w, intent_id = rid, companion_id = companionId,
            before_ms = last?.created_at_ms, before_id = last?.id) }
    }
    /** Its scope goes along unchanged unless edited; the core adds the revision that was on screen. */
    suspend fun saveDelegation(item: CompanionDelegation): CompanionSave = mutate { n, w, rid ->
        EventCompanionDelegationUpsert(now_ms = n, wall_time_ms = w, intent_id = rid, companion_id = item.companion_id, id = item.id,
            runtime_id = item.runtime_id, workspace_id = item.workspace_id, decision_type = item.decision_type,
            label = item.label.takeIf { it.isNotBlank() }, enabled = item.enabled, revision = item.revision)
    }.second.delegationFailure()
    suspend fun deleteDelegation(companionId: String, id: String): CompanionSave =
        mutate { n, w, rid -> EventCompanionDelegationDelete(now_ms = n, wall_time_ms = w, intent_id = rid, companion_id = companionId, id = id) }.second.delegationFailure()

    private fun CompanionSave.delegationFailure(): CompanionSave = if (this is CompanionSave.Failed) copy(message = delegationError(code, message)) else this

    private fun CompanionSave.ruleFailure(): CompanionSave = if (this is CompanionSave.Failed) copy(message = ruleError(code, message)) else this

    /** `companion.new_conversation`: the old thread is archived and the companion gets a fresh one. */
    suspend fun newConversation(id: String): CompanionSave =
        mutate { n, w, rid -> EventCompanionNewConversation(now_ms = n, wall_time_ms = w, intent_id = rid, id = id) }.second

    /** `companion_brain_switch`; null on success (switched or briefing), else the daemon's error code. */
    suspend fun brainSwitch(companionId: String, provider: String, model: String?, brief: Boolean, effort: String? = null, speed: String? = null): String? {
        // The daemon requires an explicit model (Revision R1); a switch never clears it.
        if (provider.isBlank() || model.isNullOrBlank()) return "invalid_params"
        val id = dispatch { n, w, id -> EventCompanionBrainSwitch(now_ms = n, wall_time_ms = w, intent_id = id, companion_id = companionId,
            provider = provider, model = model, brief = brief, effort = effort, speed = speed?.ifEmpty { null }) } ?: return "rejected"
        val op = settled(id, SAVE_TIMEOUT_MS) ?: return "timeout"
        return if (op.state == "succeeded") null else op.error?.code ?: "failed"
    }

    companion object {
        const val SAVE_TIMEOUT_MS = 30_000L
        const val REREAD_TIMEOUT_MS = 10_000L
    }
}

// ---- Screen model ----

internal data class CompanionUiState(
    val hostId: String? = null,
    /** The core's view, with each companion's `workspace_id` resolved ([companionWorkspaceId]). */
    val view: CompanionView? = null,
    val saving: Boolean = false,
    /** Latest failed save, shown where it was made; cleared by the next save. */
    val saveError: String? = null,
    val fatal: Boolean = false,
) {
    val companions: List<CompanionEntry>? get() = view?.takeIf { it.loaded }?.companions
    val active get() = activeCompanion(companions, view?.active_id)
    val canEdit get() = view?.can_edit == true && !saving
    /** The bubble appears once the host's companions have loaded (older hosts never show it). */
    val available get() = view?.loaded == true && view.supported
}

/** The selected host's companions: list, crew, polling while visible, and edits. */
internal class CompanionModel(
    private val hosts: HostsModel,
    private val browse: StateFlow<BrowseState>,
    private val pollMs: Long = POLL_MS,
    private val openPollMs: Long = OPEN_POLL_MS,
    private val schedulePollMs: Long = ScheduleController.POLL_MS,
) : ViewModel() {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private val mutableState = MutableStateFlow(CompanionUiState())
    val state = mutableState.asStateFlow()
    private val visible = MutableStateFlow(false)
    private val sheetOpen = MutableStateFlow(false)
    private var session: CompanionSession? = null
    /** [session] as a flow, for the R2 panels (declared before `init`, which may set it at once). */
    private val sessionFlow = MutableStateFlow<CompanionSession?>(null)
    /** The thread `chat_watch` keeps tailing (the active companion's). */
    private var watching: Pair<String, String>? = null
    private var core: CoreHost? = null
    /** The Scheduled sheet is open: refresh on open and keep refreshing while it shows. */
    private val schedulesOpen = MutableStateFlow(false)
    private val mutableSchedules = MutableStateFlow(ScheduleUiState())
    /** The selected host's scheduled tasks (the companion header's count and the Scheduled sheet). */
    val schedules = mutableSchedules.asStateFlow()
    private var planner: ScheduleController? = null

    /** The skill a "Using skill" chip asked for, until the Skills tab takes it. Main thread only. */
    var skillRequest by mutableStateOf<SkillRequest?>(null)

    private val editorState = HashMap<String, androidx.compose.runtime.MutableState<*>>()
    /**
     * Editor state that outlives the screen: rotating or folding rebuilds it, and typed text must
     * stay. Too large for saved instance state (a draft can be 64 KB). Main thread only.
     */
    @Suppress("UNCHECKED_CAST")
    fun <T> editorState(key: String, initial: T): androidx.compose.runtime.MutableState<T> =
        editorState.getOrPut(key) { androidx.compose.runtime.mutableStateOf(initial) } as androidx.compose.runtime.MutableState<T>

    init {
        scope.launch {
            combine(browse.map { it.hostId }.distinctUntilChanged(), hosts.sessionVersions) { id, versions ->
                id to (id?.let { versions[it] } ?: 0)
            }.distinctUntilChanged().collectLatest { (id, _) -> observe(id) }
        }
    }

    private suspend fun observe(id: String?) = coroutineScope {
        session = null
        watching = null
        sessionFlow.value = null
        core = null
        planner = null
        // Seed synchronously from the live CoreHost view when switching to an already-loaded host
        // so cross-host companion switches never flash a blank "Loading…" screen.
        val cachedView = id?.let { hostId ->
            hosts.currentCoreOrNull(hostId)?.views?.value?.get(COMPANION_SELECTOR)?.let { raw ->
                try { CoreJson.decodeFromJsonElement<CompanionQuery>(raw).data } catch (_: Exception) { null }
            }
        }
        mutableState.value = CompanionUiState(hostId = id, view = cachedView)
        mutableSchedules.value = ScheduleUiState()
        if (id == null) return@coroutineScope
        val host = try { hosts.core(id) } catch (e: CancellationException) { throw e } catch (_: Exception) { null }
        if (host == null) { mutableState.update { it.copy(fatal = true) }; return@coroutineScope }
        val current = CompanionSession(HostCompanionCore(host), this)
        session = current
        sessionFlow.value = current
        core = host
        launch {
            combine(current.view, browse.map { it.workspaces?.items.orEmpty() }.distinctUntilChanged()) { view, workspaces ->
                view?.copy(companions = view.companions.map { it.copy(workspace_id = companionWorkspaceId(it, workspaces)) })
            }.collect { view ->
                mutableState.update { it.copy(view = view) }
                if (view?.loaded == true) CompanionThreads.update(id, view.companions)
            }
        }
        launch { host.failed.collect { failed -> if (failed) mutableState.update { it.copy(fatal = true) } } }
        // `chat_watch`: the core keeps the active companion's thread tailing beside whatever chat has
        // focus, so its replies (asks, routines, crew wakes) stream live; re-sent when it changes
        // (another companion, a new conversation) and cleared when there is none.
        launch {
            mutableState.map { s -> s.active?.takeIf { it.thread_id.isNotEmpty() && it.workspace_id.isNotEmpty() }?.let { it.workspace_id to it.thread_id } }
                .distinctUntilChanged().collect { target -> watch(host, target) }
        }
        // The list is live through the core; poll it (and the crew) only while Verde is in the
        // foreground and the host is ready: slowly behind the bubble, faster with the sheet open.
        // Skip an immediate redundant poll when switching intervals right after a fresh loaded view.
        var lastPollElapsedMs = 0L
        launch {
            combine(visible, sheetOpen, browse.map { ready(it) }.distinctUntilChanged()) { shown, open, ready ->
                if (shown && ready) (if (open) openPollMs else pollMs) else 0L
            }.distinctUntilChanged().collectLatest { interval ->
                if (interval <= 0) return@collectLatest
                val now = android.os.SystemClock.elapsedRealtime()
                if (mutableState.value.view?.loaded == true && lastPollElapsedMs > 0L && now - lastPollElapsedMs < openPollMs) {
                    delay(interval)
                }
                while (true) {
                    poll(current)
                    lastPollElapsedMs = android.os.SystemClock.elapsedRealtime()
                    delay(interval)
                }
            }
        }
        // Scheduled tasks: read while the companion sheet (for its count) or the Scheduled sheet is
        // open, in the foreground on a ready host. Opening the Scheduled sheet restarts the loop, so
        // it refreshes at once. A host without the methods is asked once per opening, not every poll.
        val tasks = ScheduleController(HostCompanionCore(host), this)
        planner = tasks
        launch { tasks.state.collect { mutableSchedules.value = it } }
        launch {
            combine(visible, sheetOpen, schedulesOpen, browse.map { ready(it) }.distinctUntilChanged()) { shown, open, list, online ->
                if (shown && online && (open || list)) list else null
            }.distinctUntilChanged().collectLatest { list ->
                if (list == null) return@collectLatest
                var first = true
                while (true) {
                    if (first || list || tasks.state.value.view?.supported != false) tasks.refreshNow()
                    first = false
                    delay(schedulePollMs)
                }
            }
        }
    }

    private suspend fun watch(host: CoreHost, target: Pair<String, String>?) {
        val (chat, on) = watchChange(watching, target) ?: return
        watching = target
        try {
            host.send { n, w -> EventChatWatch(now_ms = n, wall_time_ms = w, intent_id = UUID.randomUUID().toString(),
                workspace_id = chat.first, thread_id = chat.second, on = on) }
        } catch (e: CancellationException) { throw e } catch (_: Exception) { }
    }

    private fun ready(state: BrowseState) = state.host?.phase == "ready" && state.host?.auth_state == "paired" && state.networkAvailable

    private suspend fun poll(current: CompanionSession) {
        current.refresh()
        val active = state.value.active
        if (active != null && active.thread_id.isNotEmpty()) current.refreshCrew(active.workspace_id, active.thread_id)
    }

    /** Verde is in the foreground: keep the list and crew fresh for the bubble. */
    fun setVisible(shown: Boolean) { visible.value = shown }

    /** The companion sheet is open: poll faster. */
    fun setSheetOpen(open: Boolean) { sheetOpen.value = open }

    /**
     * First line of the companion's latest reply, when the core still holds that thread's
     * transcript (it is read, never fetched, so the thread's unread state is untouched).
     */
    fun latestReply(workspaceId: String, threadId: String): String? {
        if (workspaceId.isEmpty() || threadId.isEmpty()) return null
        val raw = core?.views?.value?.get(chatSelector("thread", workspaceId, threadId)) ?: return null
        val thread = try { CoreJson.decodeFromJsonElement<ThreadQuery>(raw).data } catch (_: Exception) { null } ?: return null
        return thread.rows.lastOrNull { it.role == "assistant" && it.kind == "message" && it.body.isNotBlank() }?.body?.let(::replyPreview)
    }

    fun refresh() {
        val current = session ?: return
        scope.launch { poll(current) }
    }

    /** Runs one save; [onSaved] gets the result after success (Saved or Unchanged). */
    private fun save(work: suspend (CompanionSession) -> CompanionSave, onSaved: (CompanionSave) -> Unit = {}) {
        val current = session ?: return
        mutableState.update { it.copy(saving = true, saveError = null) }
        scope.launch {
            val result = try { work(current) }
                catch (e: CancellationException) { throw e }
                catch (_: Exception) { CompanionSave.Failed("Couldn't reach the host. Try again.") }
            mutableState.update { it.copy(saving = false, saveError = (result as? CompanionSave.Failed)?.message) }
            if (result !is CompanionSave.Failed) onSaved(result)
        }
    }

    /** `companion.create`, then makes it the active companion. [onSaved] gets the new id when known. */
    fun create(draft: CompanionDraft, scopeIds: List<String>? = null, onSaved: (String?) -> Unit = {}) =
        save({ s -> s.createScoped(draft, scopeIds) }) { onSaved((it as? CompanionSave.Saved)?.id) }

    /**
     * Creates a companion strictly on [hostId] (never silently falling back to another host).
     * Applies optional [scopeIds] on that same home daemon and returns `(hostId, createdId)`.
     */
    fun createOnHost(hostId: String, draft: CompanionDraft, scopeIds: List<String>? = null, onSaved: (String, String?) -> Unit = { _, _ -> }) {
        if (hostId.isBlank()) {
            mutableState.update { it.copy(saveError = "Choose a home machine first.") }
            return
        }
        val activeSession = session
        if (hostId == state.value.hostId && activeSession != null) {
            save({ s -> s.createScoped(draft, scopeIds) }) { onSaved(hostId, (it as? CompanionSave.Saved)?.id) }
            return
        }
        mutableState.update { it.copy(saving = true, saveError = null) }
        scope.launch {
            val targetCore = try { hosts.core(hostId) } catch (e: CancellationException) { throw e } catch (_: Exception) { null }
            if (targetCore == null) {
                mutableState.update { it.copy(saving = false, saveError = "The selected home machine is unavailable.") }
                return@launch
            }
            val tempScope = CoroutineScope(SupervisorJob(scope.coroutineContext[Job]) + Dispatchers.Main.immediate)
            try {
                val targetSession = CompanionSession(HostCompanionCore(targetCore), tempScope)
                val loaded = withTimeoutOrNull(CompanionSession.REREAD_TIMEOUT_MS) {
                    targetSession.view.first(::companionHostReadySettled)
                }
                val unavailable = companionHostUnavailableMessage(loaded)
                if (unavailable != null) {
                    mutableState.update { it.copy(saving = false, saveError = unavailable) }
                    return@launch
                }
                val created = targetSession.createScoped(draft, scopeIds)
                val id = (created as? CompanionSave.Saved)?.id
                mutableState.update { it.copy(saving = false, saveError = (created as? CompanionSave.Failed)?.message) }
                if (created !is CompanionSave.Failed) onSaved(hostId, id)
            } catch (e: CancellationException) {
                throw e
            } catch (_: Exception) {
                mutableState.update { it.copy(saving = false, saveError = "Couldn't reach the selected home machine. Try again.") }
            } finally {
                tempScope.cancel()
            }
        }
    }

    fun update(id: String, patch: CompanionPatch, onSaved: () -> Unit = {}) = save({ it.update(id, patch) }) { onSaved() }

    fun switchTo(id: String) {
        val current = session ?: return
        scope.launch {
            try { current.setActive(id) } catch (e: CancellationException) { throw e } catch (_: Exception) { }
        }
    }

    fun remove(id: String, onSaved: () -> Unit = {}) = save({ it.delete(id) }) { onSaved() }

    /** Starts a fresh conversation for [id] (the daemon archives the current thread). */
    fun newConversation(id: String, onSaved: () -> Unit = {}) = save({ it.newConversation(id) }) { onSaved() }

    /**
     * Settings → Brain. [change] comes from [classifyBrainChange]: in place re-selects the live
     * thread's model (and, on an empty thread, its provider) through `composer_select`; a provider
     * switch on a conversation with history is handed off by the daemon. Either way the companion
     * keeps the provider/model. [onDone] gets null on success, else a message.
     */
    fun applyBrain(entry: CompanionEntry, target: ChatSelection, change: BrainChange, transcript: TranscriptModel?, brief: Boolean = true,
        onDone: (String?) -> Unit) {
        val current = session ?: return onDone("Connect to the host first.")
        if (change == BrainChange.None) return onDone(null)
        mutableState.update { it.copy(saving = true, saveError = null) }
        scope.launch {
            val error = try {
                when (change) {
                    BrainChange.HandOff -> switchCompanionProvider(target.provider.orEmpty(), target.model, brief, target.effort, target.speed)
                    else -> {
                        val live = transcript?.takeIf { entry.thread_id.isNotEmpty() && it.threadId == entry.thread_id && it.workspaceId == entry.workspace_id }
                        val selected = if (live == null) null else selectOnThread(live, target)
                        selected ?: (current.update(entry.id, CompanionPatch(provider = target.provider?.ifEmpty { null }, model = target.model?.ifEmpty { null },
                            effort = target.effort, speed = target.speed)) as? CompanionSave.Failed)?.message
                    }
                }
            } catch (e: CancellationException) { throw e } catch (_: Exception) { "Couldn't reach the host. Try again." }
            mutableState.update { it.copy(saving = false, saveError = error) }
            onDone(error)
        }
    }

    /**
     * Moves the active companion's conversation (one with history) to another [provider]/[model].
     * Returns null on success, else a message for the user.
     *
     * Context-preserving: `companion_brain_switch` keeps the same thread. With [brief] the outgoing
     * brain first writes a handoff brief; the daemon then switches the thread, replays the brief and
     * recent history to the new brain (hidden), and updates the companion. Progress shows through
     * `companion.brain_switch` ([handoffStatus]).
     */
    suspend fun switchCompanionProvider(provider: String, model: String?, brief: Boolean = true, effort: String? = null, speed: String? = null): String? {
        if (provider.isEmpty()) return "Choose a provider."
        // R1: the daemon requires the model (`invalid_params` otherwise).
        if (model.isNullOrEmpty()) return "Choose a model."
        val current = session ?: return "Connect to the host first."
        val entry = state.value.active ?: return "Companions haven't loaded yet."
        val error = current.brainSwitch(entry.id, provider, model, brief, effort, speed) ?: return null
        return brainSwitchError(error, entry.displayName)
    }

    /** `composer_select` on the companion thread; a provider change on an empty thread goes provider first. */
    private suspend fun selectOnThread(model: TranscriptModel, target: ChatSelection): String? {
        val now = model.state.value.composer?.selection
        suspend fun choose(selection: ChatSelection): Operation? {
            val op = model.dispatch { id, n, w -> EventComposerSelect(now_ms = n, wall_time_ms = w, intent_id = id, workspace_id = model.workspaceId,
                thread_id = model.threadId, provider = selection.provider, model = selection.model, effort = selection.effort,
                access = selection.access, speed = selection.speed) } ?: return null
            if (op.state != "pending") return op
            return withTimeoutOrNull(BRAIN_WAIT_MS) {
                model.operations.mapNotNull { list -> list.find { it.intent_id == op.intent_id }?.takeIf { it.state != "pending" } }.first()
            }
        }
        val access = now?.access
        if (now?.provider != target.provider) {
            val switched = choose(ChatSelection(provider = target.provider, access = access))
            if (switched?.state != "succeeded") return composerError(switched?.error) ?: "Couldn't switch the provider."
            // The new provider's models load before the model can be chosen.
            withTimeoutOrNull(BRAIN_WAIT_MS) { model.state.first { it.composer?.selection?.provider == target.provider && it.composer?.catalogs?.models?.isNotEmpty() == true } }
        }
        var op = choose(target.copy(access = access))
        if (op?.state == "failed" && op.error?.code == "invalid_selection") op = choose(target.copy(effort = null, speed = null, access = access))
        return if (op?.state == "succeeded") null else composerError(op?.error) ?: "Couldn't change the model."
    }

    fun clearSaveError() = mutableState.update { it.copy(saveError = null) }

    /**
     * R3: the companion composer's model/effort/speed chip changed the thread's selection; the
     * companion's brain follows, so new conversations and routines use it too. A failed save is
     * reported in [composer], which then shows what is saved; null when the user didn't pick
     * [selection] (the chat already had it when it opened).
     */
    fun persistBrain(entry: CompanionEntry, selection: ChatSelection, composer: ComposerModel?) {
        val turn = (brainSaves[entry.id] ?: 0) + 1
        brainSaves[entry.id] = turn
        val patch = brainPatch(entry, selection) ?: return
        val s = session
        scope.launch {
            val result = if (s == null) CompanionSave.Failed("", "offline") else try { s.update(entry.id, patch) }
                catch (e: CancellationException) { throw e }
                catch (_: Exception) { CompanionSave.Failed("", null) }
            if (composer == null || result !is CompanionSave.Failed || brainSaves[entry.id] != turn) return@launch
            val saved = s?.view?.value?.companions?.firstOrNull { it.id == entry.id } ?: entry
            composer.selectionRefused(selection, savedSelection(saved), brainSaveError(result.code))
        }
    }
    /** The newest composer save per companion: a failure an even newer choice replaced stays quiet. */
    private val brainSaves = HashMap<String, Int>()

    // ---- R2 panels and actions ----

    @OptIn(ExperimentalCoroutinesApi::class)
    private fun <T> panelOf(pick: (CompanionSession) -> StateFlow<T?>): StateFlow<T?> =
        sessionFlow.flatMapLatest { s -> s?.let(pick) ?: flowOf(null) }.stateIn(scope, SharingStarted.Eagerly, null)
    val activity: StateFlow<CompanionActivityView?> = panelOf { it.activity }
    val memory: StateFlow<CompanionMemoryView?> = panelOf { it.memory }
    val skills: StateFlow<CompanionSkillsView?> = panelOf { it.skills }
    val files: StateFlow<CompanionFilesView?> = panelOf { it.files }
    val needsYouCards: StateFlow<CompanionNeedsYouView?> = panelOf { it.needsYou }
    val crewIndex: StateFlow<CompanionCrewIndexView?> = panelOf { it.crewIndex }

    fun refreshActivity(id: String) { val s = session ?: return; scope.launch { s.refreshActivity(id) } }
    fun refreshMemory(id: String) { val s = session ?: return; scope.launch { s.refreshMemory(id) } }
    fun refreshSkills(id: String) { val s = session ?: return; scope.launch { s.refreshSkills(id) } }
    fun openSkill(id: String, name: String) { val s = session ?: return; scope.launch { s.openSkill(id, name) } }
    fun refreshFiles(id: String, sharedBy: String) { val s = session ?: return; scope.launch { s.refreshFiles(id, sharedBy) } }
    fun moreFiles(id: String) { val s = session ?: return; scope.launch { s.moreFiles(id) } }
    /** Images attached to the messages behind the Files tab, which may be in earlier conversations. */
    val sharedImages by lazy { AttachmentImages(scope, { core }, { state.value.hostId }) }
    fun refreshNeedsYou(id: String?) { val s = session ?: return; scope.launch { s.refreshNeedsYou(id) } }
    fun refreshCrewIndex() { val s = session ?: return; scope.launch { s.refreshCrewIndex() } }
    fun refreshCrew(workspaceId: String, threadId: String) { val s = session ?: return; scope.launch { s.refreshCrew(workspaceId, threadId) } }
    fun makeLead(id: String) = save({ it.update(id, CompanionPatch(lead = true)) })
    fun undoMemory(id: String, memoryId: String, onSaved: () -> Unit = {}) = save({ it.undoMemory(id, memoryId) }) { onSaved() }

    /** File writes return the full [CompanionSave] so editors keep error codes (`skill_conflict`, `memory_conflict`). */
    private fun fileWrite(work: suspend (CompanionSession) -> CompanionSave, onDone: (CompanionSave) -> Unit) {
        val s = session ?: return onDone(CompanionSave.Failed("Connect to the host first.", "offline"))
        scope.launch {
            val result = try { work(s) }
                catch (e: CancellationException) { throw e }
                catch (_: Exception) { CompanionSave.Failed("Couldn't reach the host. Try again.", "failed") }
            onDone(result)
        }
    }
    fun writeSkill(id: String, name: String, content: String, expectedFingerprint: String?, onDone: (CompanionSave) -> Unit = {}) =
        fileWrite({ it.writeSkill(id, name, content, expectedFingerprint) }, onDone)
    fun writeMemory(id: String, file: String, body: String, expectedFingerprint: String?, onDone: (CompanionSave) -> Unit) =
        fileWrite({ it.writeMemory(id, file, body, expectedFingerprint) }, onDone)
    fun removeSkill(id: String, name: String, onDone: (CompanionSave) -> Unit = {}) =
        fileWrite({ it.removeSkill(id, name) }, onDone)
    fun removeLead(id: String) = save({ it.update(id, CompanionPatch(lead = false)) })
    fun resolveRoutine(id: String, scheduleId: String, approve: Boolean) = save({ it.resolveRoutine(id, scheduleId, approve) })
    fun resolveAccess(id: String, requestId: String, action: String) = save({ it.resolveAccess(id, requestId, action) })
    fun resolveSelfChange(id: String, requestId: String, approve: Boolean) = save({ it.resolveSelfChange(id, requestId, approve) })
    fun updateDecision(id: String, decisionId: String, action: String, snoozeMs: Long? = null, note: String? = null) =
        save({ it.updateDecision(id, decisionId, action, snoozeMs, note) })

    // ---- R9 rules and commitments ----

    val rules: StateFlow<CompanionRulesView?> = panelOf { it.rules }
    val commitments: StateFlow<CompanionCommitmentsView?> = panelOf { it.commitments }

    fun loadRules(id: String) { val s = session ?: return; scope.launch { s.loadRules(id) } }

    // ---- R10 change-chip detail ----

    /** Change details by key (`chg_…` or `tool:<call id>`); the core caches them per host. */
    val changes: StateFlow<Map<String, CompanionChangeView>?> = panelOf { it.changes }
    /** Loads one chip's change; the core answers a cached one at once and retries after an error. */
    fun loadChange(ref: ChangeRef) {
        val s = session ?: return
        scope.launch { s.loadChange(ref) }
    }
    /** Resolved items too, for the collapsed "Resolved" list. */
    fun loadCommitments(id: String) { val s = session ?: return; scope.launch { s.loadCommitments(id, includeResolved = true) } }

    /** Rule and commitment writes; the row changes at once (the core is optimistic), [onDone] gets null or a message. */
    private fun ruleWrite(work: suspend (CompanionSession) -> CompanionSave, onDone: (String?) -> Unit) {
        val s = session ?: return onDone("Connect to the host first.")
        scope.launch {
            val result = try { work(s) } catch (e: CancellationException) { throw e } catch (_: Exception) { CompanionSave.Failed("Couldn't reach the host. Try again.") }
            onDone((result as? CompanionSave.Failed)?.message)
        }
    }
    fun saveRule(companionId: String, draft: RuleDraft, onDone: (String?) -> Unit = {}) = ruleWrite({ it.upsertRule(companionId, draft) }, onDone)
    fun deleteRule(companionId: String, ruleId: String, onDone: (String?) -> Unit = {}) = ruleWrite({ it.deleteRule(companionId, ruleId) }, onDone)
    fun resolveCommitment(companionId: String, id: String, status: CompanionCommitmentStatus, onDone: (String?) -> Unit = {}) =
        ruleWrite({ it.updateCommitment(companionId, id, status) }, onDone)

    val delegations: StateFlow<CompanionDelegationsView?> = panelOf { it.delegations }
    val decisionAudit: StateFlow<CompanionDecisionAuditView?> = panelOf { it.decisionAudit }
    fun loadDelegations(id: String) { val s = session ?: return; scope.launch { s.loadDelegations(id) } }
    fun loadDecisionAudit(id: String, last: CompanionDecisionAuditItem? = null) { val s = session ?: return; scope.launch { s.loadDecisionAudit(id, last) } }
    fun saveDelegation(item: CompanionDelegation, onDone: (String?) -> Unit = {}) = ruleWrite({ it.saveDelegation(item) }, onDone)
    fun deleteDelegation(companionId: String, id: String, onDone: (String?) -> Unit = {}) = ruleWrite({ it.deleteDelegation(companionId, id) }, onDone)

    /** "Asked <Name>" chips per originating chat (`ws\u001fthread`), this session; newest last. */
    private val mutableAsked = MutableStateFlow<Map<String, List<String>>>(emptyMap())
    val asked = mutableAsked.asStateFlow()

    /** Asks [name]'s companion from a chat; [onDone] gets null on success, else a message. */
    fun ask(name: String, text: String, workspaceId: String, threadId: String, onDone: (String?) -> Unit) {
        val s = session ?: return onDone("Connect to the host first.")
        val target = state.value.companions.orEmpty().firstOrNull { it.displayName.equals(name.trim(), ignoreCase = true) }
            ?: return onDone("No companion is called $name.")
        scope.launch {
            val result = try { s.ask(target.id, text, workspaceId, threadId) } catch (e: CancellationException) { throw e } catch (_: Exception) {
                CompanionSave.Failed("Couldn't reach the host. Try again.") }
            if (result !is CompanionSave.Failed) mutableAsked.update { asked -> askedAdding(asked, workspaceId, threadId, target.id) }
            onDone((result as? CompanionSave.Failed)?.message)
        }
    }

    // ---- Scheduled tasks ----

    fun setSchedulesOpen(open: Boolean) { schedulesOpen.value = open }
    fun refreshSchedules() { planner?.refresh() }
    fun setScheduleEnabled(entry: ScheduleEntry, enabled: Boolean) { planner?.setEnabled(entry, enabled) }
    fun runSchedule(entry: ScheduleEntry) { planner?.run(entry) }
    fun deleteSchedule(entry: ScheduleEntry) { planner?.delete(entry) }
    /** Creates [draft], or updates [original]; [onSaved] runs after the host accepted it. */
    fun saveSchedule(original: ScheduleEntry?, draft: ScheduleDraft, home: ScheduleHome?, onSaved: () -> Unit) {
        planner?.save(original, draft, home, onSaved)
    }
    fun clearScheduleErrors() { planner?.clearErrors() }

    override fun onCleared() { scope.cancel() }

    companion object {
        const val POLL_MS = 8_000L
        const val BRAIN_WAIT_MS = 20_000L
        const val OPEN_POLL_MS = 4_000L
    }
}

internal val CompanionEntry.avatar: AvatarSpec get() = AvatarSpec(look.name, shape.name, color)
