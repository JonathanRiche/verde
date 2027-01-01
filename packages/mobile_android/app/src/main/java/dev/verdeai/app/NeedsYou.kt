package dev.verdeai.app

import dev.verdeai.core.*

/*
 * What needs the user, over every paired computer: open questions, the companions' visible cards and
 * chats waiting for approval. The count, the inbox and the new-question cue all read this one list.
 * "To review" and blocked work are never part of it.
 */

/** One thing that needs the user. [count] is more than one only for a computer that can't list them. */
internal sealed interface NeedsYouItem {
    val device: DeviceProjection
    /** The computer's identity and the item's own: one thing found through two pairings is one item. */
    val key: String
    val count: Int get() = 1
    val approval: Boolean get() = false
    val atMs: Long? get() = null
    /** Read before the connection failed: shown, but not answerable. */
    val stale: Boolean get() = false

    data class Question(override val device: DeviceProjection, val card: ChatQuestionCard, override val stale: Boolean) : NeedsYouItem {
        override val key get() = needsQuestionKey(device, card.id)
        override val atMs get() = card.created_at_ms
    }
    data class Card(override val device: DeviceProjection, val card: CompanionNeedsYouCard, val entry: CompanionEntry, override val stale: Boolean) : NeedsYouItem {
        override val key get() = "${canonicalHostIdOf(device)}/${card.kind}/${card.id.ifEmpty { card.decision_id + card.request_id + card.schedule_id + card.thread_id }}"
        override val approval get() = card.kind == "approval"
        override val atMs get() = card.created_at_ms.takeIf { it > 0 }
    }
    /** A chat waiting for approval that no companion card stands for. */
    data class Approval(override val device: DeviceProjection, val need: AttentionNeed, override val stale: Boolean) : NeedsYouItem {
        override val key get() = "${canonicalHostIdOf(device)}/chat/${need.workspace_id}/${need.thread_id}"
        override val approval get() = true
    }
    /** A browser waiting for a human to approve sign-in on a host this phone may approve for. */
    data class SignIn(override val device: DeviceProjection, val request: SignInRequest, val computer: String) : NeedsYouItem {
        override val key get() = "${canonicalHostIdOf(device)}/signin/${request.request_id}"
        override val atMs get() = request.expires_at_ms
    }
    /** What a computer reports without listing it: its lists are still loading, or it is too old to send them. */
    data class Unlisted(override val device: DeviceProjection, override val count: Int, val loading: Boolean, override val stale: Boolean) : NeedsYouItem {
        override val key get() = "${canonicalHostIdOf(device)}/unlisted"
    }
}

/** A question's identity: its computer (however many times that is paired) and its card. */
internal fun needsQuestionKey(device: DeviceProjection, cardId: String) = "${canonicalHostIdOf(device)}/question/$cardId"

/** One device per computer: the pairing that works, else the one that has read something. */
internal fun needsYouDevices(state: DevicesState): List<DeviceProjection> {
    fun rank(d: DeviceProjection): Int = (if (needsOnline(d, state.networkAvailable)) 8 else 0) +
        (if (d.questionFeed.loaded || d.questions.isNotEmpty()) 4 else 0) + (if (d.needs?.loaded == true) 2 else 0) + (if (d.hostId == state.active) 1 else 0)
    return state.devices.filter { d -> d.row?.let(::isPairedDevice) != false && !isCompanionHostRevoked(d) }
        .groupBy(::canonicalHostIdOf).values.map { same -> same.maxBy(::rank) }
}

private fun needsOnline(d: DeviceProjection, network: Boolean) = when (deviceStatus(d, network)) {
    DeviceStatus.Offline, DeviceStatus.NeedsAttention -> false
    else -> true
}

/** Browser sign-ins first, then approvals, then everything else oldest first; what has no time keeps its order after those. */
internal fun needsYouItems(
    state: DevicesState,
    signIns: Map<String, SignInQuery> = emptyMap(),
    nowMs: Long = System.currentTimeMillis(),
): List<NeedsYouItem> {
    val devices = needsYouDevices(state)
    val out = LinkedHashMap<String, NeedsYouItem>()
    fun add(item: NeedsYouItem) { out.putIfAbsent(item.key, item) }
    for (d in state.devices.filter { it.row?.let(::isPairedDevice) != false && !isCompanionHostRevoked(it) }) {
        if (!needsOnline(d, state.networkAvailable)) continue
        val view = signIns[d.hostId]?.data?.takeIf { it.available && it.state == "ready" } ?: continue
        val computer = view.host.ifBlank { d.label }
        view.requests.filter { it.expires_at_ms > nowMs && it.request_id !in view.busy_ids }
            .forEach { add(NeedsYouItem.SignIn(d, it, computer)) }
    }
    // Chats a companion card already stands for, on the computer they run on.
    val carded = HashSet<Triple<String, String, String>>()
    for (d in devices) {
        val offline = !needsOnline(d, state.networkAvailable)
        val questions = d.view.supportsQuestions()
        d.questions.filter { it.status == "open" }.forEach { add(NeedsYouItem.Question(d, it, offline || d.questionFeed.stale)) }
        val needs = d.needs
        val listed = needsListed(d)
        if (listed) needs?.cards.orEmpty().filter { visibleCard(it, questions) }.forEach { card ->
            val entry = d.companions?.companions.orEmpty().firstOrNull { it.id == card.companion_id } ?: CompanionEntry(card.companion_id)
            add(NeedsYouItem.Card(d, card, entry, offline || needs?.error != null))
            if (card.kind == "approval" && card.thread_id.isNotEmpty())
                carded += Triple(card.host?.runtime_id?.takeIf { it.isNotBlank() } ?: canonicalHostIdOf(d), card.workspace_id, card.thread_id)
        }
    }
    for (d in devices) {
        val offline = !needsOnline(d, state.networkAvailable)
        val companions = d.companions?.companions.orEmpty()
        val listed = needsListed(d)
        val questionsListed = d.questionFeed.loaded || d.questions.isNotEmpty() || !d.view.supportsQuestions()
        val own = if (listed) emptySet() else companionChats(d)
        d.attention?.needs.orEmpty().filter { it.kind == AttentionKind.`needs_approval` && !it.via_agent }.forEach { need ->
            val chat = need.workspace_id to need.thread_id
            // Until its cards load, a companion's number already includes its own and its crew's approvals.
            if (Triple(canonicalHostIdOf(d), need.workspace_id, need.thread_id) !in carded && chat !in own) add(NeedsYouItem.Approval(d, need, offline))
        }
        val unlisted = (if (listed) 0L else companions.sumOf { it.needs_you.coerceAtLeast(0) }) +
            (if (questionsListed) 0L else companions.sumOf { it.questions_open.coerceAtLeast(0) })
        if (unlisted > 0) add(NeedsYouItem.Unlisted(d, unlisted.coerceAtMost(Int.MAX_VALUE.toLong()).toInt(),
            loading = d.view.supportsQuestions() && d.needs?.error == null && !offline, stale = offline))
    }
    return out.values.sortedWith(compareByDescending<NeedsYouItem> { it is NeedsYouItem.SignIn }
        .thenByDescending { it.approval }.thenBy { it is NeedsYouItem.Unlisted }.thenBy(nullsLast()) { it.atMs })
}

/** The union above, never the larger of two overlapping numbers. */
internal fun needsYouCount(items: List<NeedsYouItem>): Int = items.sumOf { it.count.toLong() }.coerceAtMost(Int.MAX_VALUE.toLong()).toInt()
internal fun needsYouCount(state: DevicesState, signIns: Map<String, SignInQuery> = emptyMap(), nowMs: Long = System.currentTimeMillis()): Int =
    needsYouCount(needsYouItems(state, signIns, nowMs))

/** The device's cards for all its companions have been read (a read for one companion isn't the whole list). */
private fun needsListed(d: DeviceProjection) = d.needs?.loaded == true && d.needs.companion_id == null

private fun companionChats(d: DeviceProjection): Set<Pair<String, String>> =
    d.companions?.companions.orEmpty().filter { it.thread_id.isNotEmpty() }.map { it.workspace_id to it.thread_id }.toSet() +
        d.crewIndex?.crew.orEmpty().filter { it.host == null }.map { it.workspace_id to it.thread_id }

/** Computers that answer but haven't read their lists yet, so an empty inbox can say so. */
internal fun needsYouLoading(state: DevicesState): List<DeviceProjection> = needsYouDevices(state).filter { d ->
    needsOnline(d, state.networkAvailable) && (d.view == null || d.view?.phase != "ready" || (d.view.supportsQuestions() && !d.questionFeed.loaded))
}

/** "Needs you, 3" for screen readers; the button stays when there is nothing. */
internal fun needsYouLabel(count: Int): String = if (count == 0) "Needs you, nothing waiting" else "Needs you, $count"

// ---- The new-question cue ----

/**
 * What has already been announced. A computer's first successful read only fills [seen]; after that
 * each question is announced once, whatever reconnects in between.
 */
internal data class CueState(val primed: Set<String> = emptySet(), val seen: Set<String> = emptySet())

/** The questions to announce now, with the state that remembers them. Quiet ones count as seen. */
internal fun freshQuestionCue(state: CueState, devices: DevicesState): Pair<CueState, List<NeedsYouItem.Question>> {
    val primed = state.primed.toMutableSet()
    val seen = state.seen.toMutableSet()
    val fresh = ArrayList<NeedsYouItem.Question>()
    for (d in needsYouDevices(devices)) {
        if (!d.questionFeed.loaded) continue
        val known = !primed.add(canonicalHostIdOf(d))
        for (card in d.questions) {
            if (card.status != "open" || !seen.add(needsQuestionKey(d, card.id))) continue
            if (known && !card.quiet) fresh += NeedsYouItem.Question(d, card, d.questionFeed.stale)
        }
    }
    val next = CueState(primed, seen)
    return (if (next == state) state else next) to fresh
}

/** Drops what was answered meanwhile or is on screen now. */
internal fun pendingCue(pending: List<NeedsYouItem.Question>, open: Set<String>, onScreen: (NeedsYouItem.Question) -> Boolean) =
    pending.filter { it.key in open && !onScreen(it) }

/** "Moss asks: Shovel size", or how many are new. Null hides the cue: nothing new, or the app is locked. */
internal fun cueText(cue: List<NeedsYouItem.Question>, locked: Boolean): String? = when {
    cue.isEmpty() || locked -> null
    cue.size > 1 -> "${cue.size} new questions need you"
    else -> cue.single().card.let { card ->
        val title = card.title.ifBlank { card.ask?.takeIf { it.isNotBlank() } ?: "a question" }.replace('\n', ' ')
        "${questionOwner(card) ?: "A chat"} asks: $title"
    }
}

/** Notifications were turned off, here or in Android's settings. A phone never asked, or a build without push, didn't refuse. */
internal fun cueAllowed(push: PushUiState?, systemAllowed: Boolean): Boolean =
    push == null || !(push.asked && !push.enabled) && !(push.enabled && !systemAllowed)
