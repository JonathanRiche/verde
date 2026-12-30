package dev.verdeai.app

import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.text.TextRange
import androidx.compose.ui.text.input.TextFieldValue
import dev.verdeai.core.*
import kotlinx.coroutines.*
import kotlinx.coroutines.flow.*
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import java.util.Base64
import java.util.UUID

/** A caret-anchored `@file` or `/command` token; offsets are UTF-16, like the web composer. */
internal data class ComposerToken(val start: Int, val end: Int, val query: String)

/** Web `fileMentionAtCaret`: the whitespace-delimited word under the caret, if it starts with `@`. */
internal fun fileMentionAtCaret(draft: String, caret: Int): ComposerToken? {
    if (caret < 0 || caret > draft.length) return null
    var start = caret
    var end = caret
    while (start > 0 && !draft[start - 1].isWhitespace()) start--
    while (end < draft.length && !draft[end].isWhitespace()) end++
    if (start >= draft.length || draft[start] != '@' || caret <= start) return null
    return ComposerToken(start, end, draft.substring(start + 1, caret))
}

/** Web `slashTokenAtCaret`: the leading `/name` token while the caret is inside it. */
internal fun slashTokenAtCaret(draft: String, caret: Int): ComposerToken? {
    val start = draft.indexOfFirst { it !in " \t\r\n" }
    if (start < 0 || draft[start] != '/' || draft.getOrNull(start + 1) == '/') return null
    var end = start + 1
    while (end < draft.length && !draft[end].isWhitespace()) end++
    if (caret <= start || caret > end) return null
    return ComposerToken(start, end, draft.substring(start + 1, caret))
}

private fun replaceToken(draft: String, token: ComposerToken, text: String): TextFieldValue {
    val suffix = draft.substring(token.end)
    val replacement = text + if (suffix.startsWith(" ")) "" else " "
    val caret = token.start + replacement.length + if (suffix.startsWith(" ")) 1 else 0
    return TextFieldValue(draft.substring(0, token.start) + replacement + suffix, TextRange(caret))
}

/** Web `acceptFileMention`: only repository-relative daemon paths are inserted. */
internal fun acceptFileMention(value: TextFieldValue, path: String): TextFieldValue? {
    val token = detectMentionTrigger(value.text, value.selection.start) ?: return null
    if (path.isEmpty() || path.any { it == '\r' || it == '\n' || it == '\u0000' || it == '\\' } || path.startsWith("/") ||
        Regex("^[a-zA-Z]:").containsMatchIn(path) || path.split('/').any { it == ".." || it.isEmpty() }) return null
    return replaceToken(value.text, token, "@$path")
}

/** Inserts a ranked mention's readable placeholder (`@Moss`, `@Fix pins`) at the active `@` token. */
internal fun acceptMentionPlaceholder(value: TextFieldValue, placeholder: String): TextFieldValue? {
    val token = detectMentionTrigger(value.text, value.selection.start) ?: return null
    val clean = placeholder.trim()
    if (clean.isEmpty()) return null
    return replaceToken(value.text, token, clean)
}

/** R2: `@Juniper` for a companion (names may hold spaces; the mention keeps them as typed). */
internal fun acceptCompanionMention(value: TextFieldValue, name: String): TextFieldValue? {
    val token = fileMentionAtCaret(value.text, value.selection.start) ?: return null
    val clean = cleanCompanionName(name)
    if (clean.isEmpty()) return null
    return replaceToken(value.text, token, "@$clean")
}

/** Companions whose name starts with (or contains a word starting with) [query], case-insensitively. */
internal fun companionMentionMatches(companions: List<CompanionEntry>, query: String): List<CompanionEntry> {
    val q = query.trim().lowercase()
    return companions.filter { c -> q.isEmpty() || c.displayName.lowercase().split(' ').any { it.startsWith(q) } }.take(8)
}

/** The question for [name] when the draft still mentions `@name`; null otherwise (or nothing else to say). */
internal fun companionAskText(draft: String, name: String): String? {
    val mention = "@$name"
    if (!draft.contains(mention, ignoreCase = true)) return null
    return draft.replace(mention, "", ignoreCase = true).replace(Regex("\\s+"), " ").trim().takeIf { it.isNotEmpty() }
}

internal fun acceptSlashCommand(value: TextFieldValue, name: String): TextFieldValue? {
    val token = slashTokenAtCaret(value.text, value.selection.start) ?: return null
    if (!Regex("^/[^/\\s]+$").matches(name)) return null
    return replaceToken(value.text, token, name)
}

/** What the send button would do with this draft; mirrors web `parseSlashCommand` / `classifyBangCommand`. */
internal sealed interface ComposerAction {
    data object Prompt : ComposerAction
    data object Shell : ComposerAction
    /** `//text` sends `/text` as a prompt. */
    data class Literal(val text: String) : ComposerAction
    data class Slash(val name: String, val args: String) : ComposerAction
}

internal fun composerAction(draft: String): ComposerAction {
    if (draft.startsWith("!") && !draft.startsWith("!!")) return ComposerAction.Shell
    val text = draft.trim { it in " \t\r\n" }
    if (!text.startsWith("/")) return ComposerAction.Prompt
    if (text.startsWith("//")) return ComposerAction.Literal(text.substring(1))
    val end = text.indexOfFirst { it in " \t\r\n" }
    val name = if (end < 0) text else text.substring(0, end)
    val args = if (end < 0) "" else text.substring(end).trim()
    return ComposerAction.Slash(name, args)
}

/** Providers the daemon can steer natively mid-turn (`chat.turn.steer`). */
internal val NATIVE_STEER_PROVIDERS = setOf("codex", "claude", "pi", "fx", "antigravity")

/**
 * Default for a message sent while a turn runs: a native steer where the provider supports it
 * (text only), otherwise queue until the current turn finishes.
 */
internal fun followupKind(provider: String?, images: Boolean): EventFollowupSubmitKind =
    if (!images && provider in NATIVE_STEER_PROVIDERS) EventFollowupSubmitKind.steer else EventFollowupSubmitKind.queue

/** The other ways to send while a turn runs (long-press Send), default excluded. */
internal fun followupAlternatives(provider: String?, images: Boolean, canAsk: Boolean = false): List<EventFollowupSubmitKind> {
    val default = followupKind(provider, images)
    return buildList {
        if (canAsk && !images) add(EventFollowupSubmitKind.ask)
        add(EventFollowupSubmitKind.interrupt)
        if (default != EventFollowupSubmitKind.queue) add(EventFollowupSubmitKind.queue)
    }
}

/** Menu label for a send alternative. */
internal fun followupChoiceLabel(kind: EventFollowupSubmitKind): String = when (kind) {
    EventFollowupSubmitKind.ask -> "Ask without interrupting"
    EventFollowupSubmitKind.steer -> "Steer the current reply"
    EventFollowupSubmitKind.interrupt -> "Interrupt and continue with this"
    EventFollowupSubmitKind.queue -> "Queue instead"
}

internal enum class ComposerPicker { Provider, Model, Effort, Access, Speed }

/** Web `PROVIDER_OPTIONS`, in desktop order. */
internal val PROVIDERS = listOf("codex" to "Codex", "claude" to "Claude", "cursor" to "Cursor", "opencode" to "OpenCode",
    "pi" to "Pi", "fx" to "FX", "grok" to "Grok", "antigravity" to "Antigravity", "muse" to "Muse")

/**
 * One attachment ready for the core: an image already downscaled and re-encoded by
 * [ImageAttachments] (`image/jpeg`), or any other file as it was picked.
 */
internal sealed interface PickedAttachment {
    val name: String
    val mime: String
}

internal class PickedImage(override val name: String, override val mime: String, val bytes: ByteArray) : PickedAttachment

internal class PickedVideo(
    override val name: String,
    override val mime: String,
    val expectedSize: Long?,
    val open: () -> java.io.InputStream?,
) : PickedAttachment

/** User-facing text for a failed composer operation; codes and daemon messages only, never draft content. */
internal fun composerError(error: LocalError?): String? {
    if (error == null) return null
    return when (error.code) {
        "draft_unavailable" -> "The draft changed or is still loading. Try again."
        "turn_active" -> "The agent is still replying. Send it as a follow-up."
        "followup_unavailable" -> "A follow-up is already waiting for this reply."
        "stale_followup" -> "That follow-up has changed. Check it and try again."
        "insufficient_scope" -> "This phone isn't allowed to do that. Re-pair it with more access on the desktop."
        "empty_command" -> "Type a command after !."
        "unknown_command" -> "That command isn't available for this provider."
        "provider_thread_required" -> "Send a message first. This command needs an existing conversation."
        "invalid_selection" -> "That option isn't available for this model."
        "invalid_reply" -> "Couldn't quote that message. Your draft is kept; try Reply again."
        "resource_limit" -> "That's too large to keep on the phone. Remove an attachment or shorten the message."
        "invalid_input" -> "The phone couldn't use that. Try a smaller file or a shorter message."
        "stale_confirmation" -> "The command confirmation expired. Send it again."
        "thread_unavailable" -> "This chat isn't available right now."
        "offline", "unavailable" -> "The host is offline. Your draft is kept."
        else -> error.message.ifBlank { "That didn't work (${error.code})." }
    }
}

internal const val ADDED_TO_DRAFT = "Added to your draft. Send when ready."

/** [comment] appended to [draft] on a new line (client_core `diff_comment.formatDraft`'s rule). */
internal fun appendDraftText(draft: String, comment: String): String =
    draft + (if (draft.isEmpty() || draft.endsWith('\n')) "" else "\n") + comment

/**
 * The composer of one chat thread. The core owns the draft (text, attachments, selection) and
 * persists it; this class only keeps the in-progress text field, debounces `draft_set`, and turns
 * UI actions into intents. Draft text and image bytes are never logged.
 */
internal class ComposerModel(
    private val chat: TranscriptModel,
    private val scope: CoroutineScope,
    private val draftDelayMs: Long = DRAFT_DELAY_MS,
    private val searchDelayMs: Long = SEARCH_DELAY_MS,
    internal var mentionEngine: MentionEngine = CoreMentionEngine(chat::renderUtility),
) {
    var focusRequest by mutableStateOf(0)
        private set
    var imagePreviews by mutableStateOf<Map<String, ByteArray>>(emptyMap())
        private set
    /** Bytes of images just sent, so their pending rows show them before the host's copy is fetched. */
    private val sentPreviews = object : LinkedHashMap<String, ByteArray>(16, .75f, true) {
        override fun removeEldestEntry(eldest: MutableMap.MutableEntry<String, ByteArray>?) = size > MAX_SENT_PREVIEWS
    }

    /** Local bytes for an attachment this phone attached (draft or just sent), if it still has them. */
    fun previewFor(localId: String): ByteArray? = imagePreviews[localId] ?: sentPreviews[localId]
    var field by mutableStateOf(TextFieldValue(""))
        private set
    /** A local message (rejected intent, oversized image, …); cleared on the next action. */
    var notice by mutableStateOf<String?>(null)
        private set
    /** A send, slash command or attachment change is being handed to the core. */
    var busy by mutableStateOf(false)
        private set
    /** A message is on its way: until the host answers, the draft still is that message. */
    val sending: Boolean get() = busy || chat.latestComposer()?.send_operation?.state == "pending"
    /** Set while the mic writes into this draft ([CompanionVoice]): true when it takes Send over, so the words go out once. */
    var dictation: (() -> Boolean)? = null
    /** Immediate presentation while the core persists/reprojects a selection. */
    var pendingSelection by mutableStateOf<ChatSelection?>(null)
        private set
    private val selectionLock = Mutex()
    private var selectionVersion = 0L
    var mention by mutableStateOf<ComposerToken?>(null)
        private set
    var slash by mutableStateOf<ComposerToken?>(null)
        private set
    /** Companion and agent-chat mentions attached to this draft; expanded via `client_core` on submit. */
    var draftMentions by mutableStateOf<List<MentionDraftChip>>(emptyList())
        private set
    /** Display subtitle/host for each attached mention chip (pure UI metadata). */
    var draftMentionSubtitles by mutableStateOf<Map<MentionRef, String>>(emptyMap())
        private set

    /** Local edits not yet handed to the core; the core's draft never overwrites them. */
    private var editing = false
    private var dispatching = 0
    private var adopted = false
    private var saveJob: Job? = null
    private var searchJob: Job? = null
    private var searched: String? = null
    private var slashRequested = false
    var slashLoading by mutableStateOf(false)
        private set
    private val lock = Mutex()

    init {
        scope.launch { chat.state.map { it.composer?.draft }.distinctUntilChanged().collect { adopt(it) } }
    }

    private val workspaceId get() = chat.workspaceId
    private val threadId get() = chat.threadId

    /** Takes the core's draft (restore, pull-back, clear after send) unless the user is mid-edit. */
    private fun adopt(draft: ChatDraft?) {
        val ids = draft?.attachments.orEmpty().map { it.local_id }.toSet()
        imagePreviews = imagePreviews.filterKeys { it in ids }
        if (draft == null || editing || dispatching > 0) return
        if (!adopted || draft.text != field.text) {
            val cleared = adopted && draft.text.isEmpty() && field.text.isNotEmpty()
            adopted = true
            field = TextFieldValue(draft.text, TextRange(draft.text.length))
            if (cleared) clearDraftMentions()
            updateTokens(field)
        }
    }

    fun edit(value: TextFieldValue) {
        val changed = value.text != field.text
        field = value
        if (changed) {
            editing = true
            notice = null
            saveJob?.cancel()
            saveJob = scope.launch { delay(draftDelayMs); withContext(NonCancellable) { flush() } }
        }
        updateTokens(value)
    }

    /**
     * Ask-agent hand-off from the file/diff viewers: once the chat and its draft load, sends [text]
     * (as a follow-up when a turn is running). An unsent draft is never replaced: the text is
     * appended to it instead, for the user to send.
     */
    fun ask(text: String) {
        scope.launch {
            val ready = withTimeoutOrNull(ASK_WAIT_MS) { chat.state.first { it.composer != null && it.thread != null } }
            val draft = ready?.composer?.draft
            if (draft != null && draft.text.isBlank() && draft.attachments.isEmpty() && !editing && field.text.isBlank()) {
                edit(TextFieldValue(text, TextRange(text.length)))
                submit()
                return@launch
            }
            val before = field.text
            val next = if (before.isBlank()) text else before + (if (before.endsWith('\n')) "\n" else "\n\n") + text
            edit(TextFieldValue(next, TextRange(next.length)))
            focusRequest++
            notice = if (ready == null) "Couldn't reach this chat yet. Your request is in the draft." else ADDED_TO_DRAFT
        }
    }

    /**
     * Diff-comment hand-off from the Changes view: once the chat and its draft load, appends [text]
     * (client_core `diff_comment`, built against an empty draft) to the draft on a new line, the
     * same rule the core's formatter applies, focuses the field and never sends.
     */
    fun appendComment(text: String) {
        scope.launch {
            val ready = withTimeoutOrNull(ASK_WAIT_MS) { chat.state.first { it.composer != null && it.thread != null } }
            // Unedited, the field is the core's draft (it may not have been adopted yet).
            val core = ready?.composer?.draft?.text
            val next = appendDraftText(if (!editing && core != null) core else field.text, text)
            edit(TextFieldValue(next, TextRange(next.length)))
            focusRequest++
            notice = if (ready == null) "Couldn't reach this chat yet. Your comment is in the draft."
                else "Commenting on the selected lines. Finish the note and send it."
        }
    }

    /** Append a review prompt without discarding an unsent draft or dispatching a turn. */
    fun commentOnDiff(path: String, additions: ULong, deletions: ULong) {
        if (busy || chat.latestComposer()?.send_operation?.state == "pending") return
        val root = chat.state.value.browse.workspaces?.items?.find { it.workspace_id == workspaceId }?.path.orEmpty().trimEnd('/')
        val mention = if (root.isNotEmpty() && path.startsWith("$root/")) path.removePrefix("$root/") else path
        val before = field.text
        val next = before + (if (before.isEmpty() || before.endsWith('\n')) "" else "\n") +
            "About your edit to @$mention (+$additions/-$deletions): "
        edit(TextFieldValue(next, TextRange(next.length)))
        focusRequest++
    }

    private fun updateTokens(value: TextFieldValue) {
        val caret = value.selection.start
        slash = slashTokenAtCaret(value.text, caret)
        val token = detectMentionTrigger(value.text, caret)
        mention = token
        if (token != null && token.query != searched) {
            searchJob?.cancel()
            searchJob = scope.launch {
                delay(searchDelayMs)
                searched = token.query
                chat.dispatch { id, n, w -> EventMentionSearch(now_ms=n, wall_time_ms=w, intent_id=id, workspace_id=workspaceId, thread_id=threadId, query=token.query) }
            }
        }
        if (slash != null) requestSlash()
    }

    /** The core fetches `provider.slash.list` once per provider selection; each fetch spends a receipt. */
    private fun requestSlash() {
        if (slashRequested || chat.latestComposer()?.catalogs?.slash?.isNotEmpty() == true) return
        slashRequested = true
        slashLoading = true
        scope.launch {
            try {
                val op = outcome(chat.dispatch { id, n, w -> EventSlashSearch(now_ms=n, wall_time_ms=w, intent_id=id, workspace_id=workspaceId, thread_id=threadId, query="") })
                if (op == null || op.state == "failed") fail(op)
            } finally { slashLoading = false }
        }
    }

    fun acceptMention(path: String) {
        acceptFileMention(field, path)?.let { edit(it) }
    }

    fun addDraftMention(chip: MentionDraftChip, subtitle: String? = null) {
        if (draftMentions.none { it.ref == chip.ref }) {
            draftMentions = draftMentions + chip
        }
        if (!subtitle.isNullOrBlank()) {
            draftMentionSubtitles = draftMentionSubtitles + (chip.ref to subtitle)
        }
    }

    fun removeDraftMention(chip: MentionDraftChip) {
        draftMentions = draftMentions.filterNot { it.ref == chip.ref }
        draftMentionSubtitles = draftMentionSubtitles - chip.ref
    }

    fun clearDraftMentions() {
        draftMentions = emptyList()
        draftMentionSubtitles = emptyMap()
    }

    /**
     * Accepts a ranked `@`-mention item:
     * - Companions and agent chats insert their readable placeholder and attach a [MentionDraftChip]
     *   (never diverting to `companionAsk`).
     * - Files keep repository-relative `@path ` insertion.
     */
    fun acceptRankedMention(item: MentionRankedItem) {
        if (item.kind == MentionKind.file) {
            item.path?.let(::acceptMention)
            return
        }
        val ref = item.toMentionRef() ?: return
        acceptMentionPlaceholder(field, item.placeholder)?.let { edit(it) }
        addDraftMention(MentionDraftChip(placeholder = item.placeholder, ref = ref), subtitle = item.subtitle)
    }

    /** R2 @mention: set by the shell; sends the text to the named companion instead of this chat. */
    var companionAsk: ((name: String, text: String, workspaceId: String, threadId: String, onDone: (String?) -> Unit) -> Unit)? = null
    /** The companion picked from `@` in this draft (sending asks it while the draft still mentions it). */
    private var askName: String? = null

    fun acceptCompanion(name: String) {
        acceptCompanionMention(field, name)?.let { edit(it); askName = cleanCompanionName(name) }
    }

    fun acceptSlash(name: String) {
        acceptSlashCommand(field, name)?.let { edit(it) }
    }

    /** The core's attachments of this draft, re-sent by reference (empty bytes; the core keeps them). */
    private fun references(): List<AttachmentInput> = chat.latestComposer()?.draft?.attachments.orEmpty()
        .map { AttachmentInput(local_id=it.local_id, name=it.name, mime=it.mime, byte_size=it.byte_size, bytes_base64="") }

    private suspend fun setDraft(text: String, inputs: List<AttachmentInput>): Operation? {
        dispatching++
        try {
            return chat.dispatch { id, n, w -> EventDraftSet(now_ms=n, wall_time_ms=w, intent_id=id, workspace_id=workspaceId, thread_id=threadId, text=text, attachments=inputs) }
        } finally { dispatching-- }
    }

    /** Hands pending text to the core; false when the core refused it (the edit stays local). */
    suspend fun flush(): Boolean = lock.withLock {
        if (!editing) return true
        editing = false
        val op = setDraft(field.text, references())
        if (op == null || op.state == "failed") {
            editing = true
            notice = composerError(op?.error) ?: composerError(LocalError(code="unavailable", message=""))
            return false
        }
        adopt(chat.latestComposer()?.draft)
        return true
    }

    /** Leaving the screen: the model's scope is ending, so the last edit goes out detached. */
    fun flushDetached() {
        saveJob?.cancel()
        if (!editing) return
        editing = false
        val text = field.text
        val inputs = references()
        detached.launch {
            try { chat.dispatch { id, n, w -> EventDraftSet(now_ms=n, wall_time_ms=w, intent_id=id, workspace_id=workspaceId, thread_id=threadId, text=text, attachments=inputs) } }
            catch (_: Exception) { }
        }
    }

    /** App backgrounded: save now instead of waiting for the debounce. */
    fun flushNow() {
        saveJob?.cancel()
        if (editing) scope.launch { flush() }
    }

    private inline fun action(crossinline block: suspend () -> Unit) {
        if (busy || pendingSelection != null) return
        busy = true
        notice = null
        scope.launch { try { block() } finally { busy = false } }
    }

    /** Send, steer/interrupt/queue, `!` shell confirmation or `/command`, depending on the draft and turn. */
    fun submit() {
        if (dictation?.invoke() == true) return
        val name = askName
        val hook = companionAsk
        val draft = field.text
        val text = name?.let { companionAskText(draft, it) }
        if (name == null || hook == null || text == null) {
            // The mention is gone (or there's nothing to ask): an ordinary send.
            if (text == null) askName = null
            submitDraft(voice = false)
            return
        }
        hook(name, text, workspaceId, threadId) { error ->
            if (error == null) { askName = null; edit(TextFieldValue("")); notice = "Asked $name. The reply is in $name's conversation." }
            else notice = error
        }
    }

    /** S19: sends a message that failed again: back into the prompt, then sent. */
    fun resend(text: String) {
        edit(TextFieldValue(text, TextRange(text.length)))
        submitDraft(voice = false)
    }

    /** One send with a chosen follow-up kind (long-press Send while a turn runs). */
    fun submitAs(kind: EventFollowupSubmitKind) {
        if (dictation?.invoke() == true) return
        submitDraft(voice = false, chosen = kind)
    }

    /**
     * Sends a finished voice transcript as a spoken turn (`voice = true`, so the agent answers
     * briefly for read-aloud). [replace] swaps the whole draft (the mic already wrote partials
     * into it); otherwise the words are appended to any unsent draft. [send] false only leaves them there.
     */
    fun sendSpoken(text: String, replace: Boolean = false, send: Boolean = true) {
        val words = text.trim()
        if (words.isEmpty()) return
        scope.launch {
            val ready = withTimeoutOrNull(ASK_WAIT_MS) { chat.state.first { it.composer != null && it.thread != null } }
            // The message before this one is waited for however long it takes: words added to its
            // draft now would keep the core from clearing it, and send it twice.
            val waited = sending
            while (sending) delay(SEND_POLL_MS)
            if (waited) adopt(chat.latestComposer()?.draft)
            val before = if (replace) "" else field.text.trimEnd()
            val next = if (before.isEmpty()) words else before + "\n\n" + words
            edit(TextFieldValue(next, TextRange(next.length)))
            if (ready == null) { notice = "Couldn't reach this chat yet. What you said is in the draft."; return@launch }
            // The message before was refused and is back in the draft: the user decides about both.
            if (!send || (waited && before.isNotEmpty())) { notice = "Added to your draft. Send when ready."; return@launch }
            submitDraft(voice = true)
        }
    }

    /** Restores the draft text the mic replaced with live partials, after a cancelled recording. */
    fun restoreDraft(text: String) { if (field.text != text) edit(TextFieldValue(text, TextRange(text.length))) }

    private fun submitDraft(voice: Boolean, chosen: EventFollowupSubmitKind? = null) = action {
        saveJob?.cancel()
        sentPreviews.putAll(imagePreviews)
        val chips = draftMentions
        val rawText = field.text
        var expandedText: String? = null
        if (chips.isNotEmpty()) {
            val expanded = mentionEngine.expand(MentionExpandRequest(draft = rawText, chips = chips))
            expandedText = expanded
            val op = lock.withLock {
                editing = false
                setDraft(expanded, references())
            }
            if (op == null || op.state == "failed") {
                editing = true
                fail(op)
                return@action
            }
        } else {
            if (!flush()) return@action
        }
        val composer = chat.latestComposer() ?: return@action
        val text = composer.draft.text
        if (text.isBlank() && composer.draft.attachments.isEmpty()) return@action
        val sendOp: Operation? = when (val parsed = composerAction(text)) {
            ComposerAction.Shell -> send(composer.draft.revision, voice = false)
            is ComposerAction.Slash -> {
                runSlash(parsed, text)
                return@action
            }
            is ComposerAction.Literal -> {
                val op = setDraft(parsed.text, references())
                if (op?.state == "failed") return@action fail(op)
                adopt(chat.latestComposer()?.draft)
                chat.latestComposer()?.let { sendOrFollow(it, voice, chosen) }
            }
            ComposerAction.Prompt -> sendOrFollow(composer, voice, chosen)
        }
        if (sendOp == null || sendOp.state == "failed") {
            if (chips.isNotEmpty() && expandedText != null && expandedText != rawText) {
                lock.withLock { setDraft(rawText, references()) }
            }
            fail(sendOp)
            return@action
        }
        if (chips.isNotEmpty()) {
            clearDraftMentions()
            adopt(chat.latestComposer()?.draft)
        }
    }

    private suspend fun send(revision: String, voice: Boolean) =
        chat.dispatch { id, n, w -> EventSend(now_ms=n, wall_time_ms=w, intent_id=id, workspace_id=workspaceId, thread_id=threadId, draft_revision=revision, voice=voice) }

    private suspend fun sendOrFollow(composer: ChatComposerView, voice: Boolean, chosen: EventFollowupSubmitKind?): Operation? {
        val state = chat.state.value
        if (state.turn == null && chosen != EventFollowupSubmitKind.ask) return send(composer.draft.revision, voice)
        val kind = chosen ?: followupKind(composer.selection.provider ?: state.thread?.thread?.provider, composer.draft.attachments.isNotEmpty())
        return chat.dispatch { id, n, w -> EventFollowupSubmit(now_ms=n, wall_time_ms=w, intent_id=id, workspace_id=workspaceId, thread_id=threadId,
            draft_revision=composer.draft.revision, kind=kind, voice=voice) }
    }

    private fun fail(op: Operation?) {
        if (op == null) notice = composerError(LocalError(code="unavailable", message=""))
        else if (op.state == "failed") notice = composerError(op.error)
    }

    private suspend fun runSlash(action: ComposerAction.Slash, text: String) {
        requestSlash()
        val commands = chat.state.map { it.composer?.catalogs?.slash.orEmpty() }.let { flow ->
            withTimeoutOrNull(SLASH_WAIT_MS) { flow.first { it.isNotEmpty() } } ?: chat.latestComposer()?.catalogs?.slash.orEmpty()
        }
        val command = commands.find { it.label == action.name || "/" + it.label == action.name }
        if (command == null) { notice = if (commands.isEmpty()) "Commands aren't available right now." else "Unknown command ${action.name}."; return }
        if (!command.enabled) { notice = "${action.name} is ${command.reason ?: "unavailable"}."; return }
        val op = outcome(chat.dispatch { id, n, w -> EventSlashRun(now_ms=n, wall_time_ms=w, intent_id=id, workspace_id=workspaceId, thread_id=threadId,
            command=command.id, args=action.args) })
        if (op == null || op.state == "failed") return fail(op)
        clearIfUnchanged(text)
    }

    /** Clears the draft once a command ran, unless the user already typed something new. */
    private suspend fun clearIfUnchanged(text: String) {
        if (field.text != text || editing) return
        lock.withLock {
            if (field.text != text || editing) return
            val op = setDraft("", references())
            if (op != null && op.state != "failed") {
                field = TextFieldValue("")
                clearDraftMentions()
                updateTokens(field)
            }
        }
    }

    /** Waits (bounded) for a pending operation's outcome in the core's `hosts` operations. */
    private suspend fun outcome(op: Operation?): Operation? {
        if (op == null || op.state != "pending") return op
        return withTimeoutOrNull(OUTCOME_WAIT_MS) {
            chat.operations.mapNotNull { list -> list.find { it.intent_id == op.intent_id } }.first { it.state != "pending" }
        } ?: chat.operation(op.intent_id) ?: op
    }

    /** Run or dismiss the `!command` the core staged for confirmation. */
    fun confirmShell(confirmation: ChatShellConfirmation, accept: Boolean) = action {
        val text = field.text
        val op = chat.dispatch { id, n, w -> EventShellConfirm(now_ms=n, wall_time_ms=w, intent_id=id, confirmation_id=confirmation.id, accept=accept) }
        if (op == null || op.state == "failed") return@action fail(op)
        if (accept && composerAction(text) == ComposerAction.Shell) clearIfUnchanged(text)
    }

    fun select(picker: ComposerPicker, id: String) {
        if (busy) return
        val s = pendingSelection ?: chat.latestComposer()?.selection ?: return
        val next = when (picker) {
            ComposerPicker.Provider -> ChatSelection(provider=id, model=null, effort=null, access=s.access, speed=null)
            ComposerPicker.Model -> s.copy(model=id)
            ComposerPicker.Effort -> s.copy(effort=id)
            ComposerPicker.Access -> s.copy(access=id)
            ComposerPicker.Speed -> s.copy(speed=id)
        }
        val version = ++selectionVersion
        pendingSelection = next
        notice = null
        scope.launch {
            try {
                selectionLock.withLock {
                    var op = choose(next)
                    // A new model may not offer the old effort or speed.
                    if (op?.state == "failed" && op.error?.code == "invalid_selection" && picker == ComposerPicker.Model) {
                        op = choose(next.copy(effort=null, speed=null))
                    }
                    if (op != null && op.state != "failed") {
                        slashRequested = false
                        val confirmed = chat.latestComposer()?.selection
                        // Hand off to the UI projection without briefly showing its old value.
                        withTimeoutOrNull(5_000) {
                            chat.state.first { it.composer?.selection == confirmed }
                        }
                    }
                    if (version == selectionVersion) fail(op)
                }
            } finally {
                if (version == selectionVersion) pendingSelection = null
            }
        }
    }

    /**
     * The companion couldn't save [refused]: shows [saved] again, and says [why]. A choice made since
     * then is left alone.
     */
    fun selectionRefused(refused: ChatSelection, saved: ChatSelection, why: String) {
        scope.launch {
            selectionLock.withLock {
                val now = chat.latestComposer()?.selection ?: return@withLock
                if (now.copy(access = null) != refused.copy(access = null)) return@withLock
                val version = selectionVersion
                val op = choose(saved.copy(access = now.access))
                // The saved model may no longer offer the saved effort or speed.
                if (op?.state == "failed" && op.error?.code == "invalid_selection") choose(saved.copy(access = now.access, effort = null, speed = null))
                if (version == selectionVersion) notice = why
            }
        }
    }

    private suspend fun choose(s: ChatSelection) = chat.dispatch { id, n, w -> EventComposerSelect(now_ms=n, wall_time_ms=w, intent_id=id,
        workspace_id=workspaceId, thread_id=threadId, provider=s.provider, model=s.model, effort=s.effort, access=s.access, speed=s.speed) }

    /** Keep preparation and staging in the same composer action as the draft update. */
    fun attach(count: Int, prepare: suspend (Int) -> ImageAttachments.Prepared) {
        if (busy || pendingSelection != null) {
            notice = "Couldn't add the selection while the composer is busy. Try again."
            return
        }
        action {
            if (!flush()) return@action
            var existing = references()
            val take = minOf(count, (MAX_IMAGES - existing.size).coerceAtLeast(0))
            val prepared = prepare(take)
            val issues = mutableListOf<String>()
            var tooLarge = prepared.tooLarge > 0
            for (item in prepared.items) {
                val isImage = item.mime.startsWith("image/")
                val localId = (if (isImage) "img-" else "file-") + UUID.randomUUID()
                val byteSize: Int
                val b64: String
                when (item) {
                    is PickedImage -> {
                        byteSize = item.bytes.size
                        if (isImage && byteSize > MAX_IMAGE_BYTES) {
                            issues += "This image is too large to attach."
                            continue
                        }
                        if (byteSize > MAX_FILE_BYTES) {
                            tooLarge = true
                            continue
                        }
                        b64 = if (byteSize <= AttachmentSupport.INLINE_THRESHOLD_BYTES) {
                            Base64.getEncoder().encodeToString(item.bytes)
                        } else {
                            if (!chat.stageDraftBlob(localId, item.bytes)) {
                                chat.dropDraftBlob(localId)
                                issues += "Couldn't attach ${item.name}."
                                continue
                            }
                            ""
                        }
                    }
                    is PickedVideo -> {
                        try {
                            byteSize = chat.stageDraftVideo(localId, item)
                            b64 = ""
                        } catch (e: CancellationException) {
                            throw e
                        } catch (_: AttachmentTooLarge) {
                            tooLarge = true
                            continue
                        } catch (_: Exception) {
                            issues += "Couldn't attach ${item.name}."
                            continue
                        }
                    }
                }
                val added = AttachmentInput(local_id = localId, name = item.name, mime = item.mime,
                    byte_size = byteSize.toString(), bytes_base64 = b64)
                val op = setDraft(field.text, existing + added)
                if (op == null || op.state == "failed") {
                    if (b64.isEmpty() && op != null) chat.dropDraftBlob(localId)
                    issues += composerError(op?.error) ?: "Couldn't attach ${item.name}."
                    if (op == null) break
                    continue
                }
                if (isImage && item is PickedImage) imagePreviews = imagePreviews + (added.local_id to item.bytes)
                existing = existing + added.copy(bytes_base64 = "")
            }
            if (tooLarge) issues += FILE_TOO_LARGE
            if (prepared.rejected > 0) issues += if (prepared.items.isEmpty()) "Couldn't attach that file." else "Some files couldn't be attached."
            if (take < count) issues += "Up to $MAX_IMAGES attachments per message."
            if (issues.isNotEmpty()) notice = issues.distinct().joinToString(" ")
        }
    }

    fun detach(localId: String) = action {
        if (!flush()) return@action
        fail(setDraft(field.text, references().filterNot { it.local_id == localId }))
    }

    fun showNotice(text: String) { notice = text }

    /**
     * Reply to a message: the quote chip appears above the input and the field takes focus; the
     * draft is untouched. Ordered after a pending draft save so a send right after sees the reply.
     * A refused reply (`invalid_reply`) only shows a notice: nothing else changes.
     */
    fun setReply(messageId: String, quote: String, author: String) {
        if (chat.latestComposer()?.can_reply != true || messageId.isEmpty() || quote.isBlank()) return
        focusRequest++
        scope.launch { dispatchReply(messageId, quote, author) }
    }

    /** ✕ on the chip: clears the pending reply (an empty message id); the draft stays. */
    fun cancelReply() {
        scope.launch { dispatchReply("", "", "") }
    }

    private suspend fun dispatchReply(messageId: String, quote: String, author: String) {
        saveJob?.cancel()
        flush()
        val op = chat.dispatch { id, n, w -> EventComposerReply(now_ms=n, wall_time_ms=w, intent_id=id, workspace_id=workspaceId,
            thread_id=threadId, message_id=messageId, quote=quote, author=author) }
        if (op == null || op.state == "failed") fail(op) else if (notice == composerError(LocalError(code="invalid_reply", message=""))) notice = null
    }

    /** A8-4: a transient notice (a voice hiccup) goes with the next action or when its sheet closes. */
    fun clearNotice(text: String? = null) { if (text == null || notice == text) notice = null }

    fun retryFollowup(f: ChatFollowup) = action {
        fail(chat.dispatch { id, n, w -> EventFollowupRetry(now_ms=n, wall_time_ms=w, intent_id=id, workspace_id=workspaceId, thread_id=threadId, followup_id=f.id) })
    }

    /** Pull back restores the follow-up into the draft; local unsaved text goes to the core first. */
    fun pullBackFollowup(f: ChatFollowup) = action {
        if (!flush()) return@action
        fail(chat.dispatch { id, n, w -> EventFollowupPullBack(now_ms=n, wall_time_ms=w, intent_id=id, workspace_id=workspaceId, thread_id=threadId, followup_id=f.id) })
    }

    fun cancelFollowup(f: ChatFollowup) = action {
        fail(chat.dispatch { id, n, w -> EventFollowupCancel(now_ms=n, wall_time_ms=w, intent_id=id, workspace_id=workspaceId, thread_id=threadId, followup_id=f.id) })
    }

    /** Sends a proven-undelivered follow-up as a fresh send or queue; single-flight with any active send. */
    fun sendAgainFollowup(f: ChatFollowup) = action {
        if (chat.latestComposer()?.send_operation?.state == "pending") return@action
        fail(chat.dispatch { id, n, w -> EventFollowupSendAgain(now_ms=n, wall_time_ms=w, intent_id=id, workspace_id=workspaceId, thread_id=threadId, followup_id=f.id) })
    }

    /** Removes a follow-up card locally without sending any RPC; optionally restores its text into the draft. */
    fun dismissFollowup(f: ChatFollowup, restoreToDraft: Boolean = false) = action {
        if (restoreToDraft && !flush()) return@action
        fail(chat.dispatch { id, n, w -> EventFollowupDismiss(now_ms=n, wall_time_ms=w, intent_id=id, workspace_id=workspaceId, thread_id=threadId, followup_id=f.id, restore_to_draft=restoreToDraft) })
    }

    companion object {
        /** Each `draft_set` spends a core receipt, so typing is batched generously. */
        const val DRAFT_DELAY_MS = 600L
        const val SEARCH_DELAY_MS = 200L
        const val SLASH_WAIT_MS = 5_000L
        const val ASK_WAIT_MS = 15_000L
        const val SEND_POLL_MS = 50L
        const val OUTCOME_WAIT_MS = 30_000L
        /**
         * Images per message: the host's own limit, MAX_ATTACHMENTS_PER_TURN = 16 in
         * packages/headless/src/attachment_protocol.zig. Uploads stay bounded: at most
         * [MAX_IMAGE_BYTES] each (16 × 700 KiB ≈ 11 MiB, well under the host's 256 MB pending per turn).
         */
        const val MAX_IMAGES = 16
        const val MAX_SENT_PREVIEWS = 8
        /**
         * Per image after re-encoding. Its base64 must fit one core event (1 MiB) with the draft
         * text; the core also enforces the daemon's own attachment limit.
         */
        const val MAX_IMAGE_BYTES = 700 * 1024
        /**
         * Per file that isn't an image: matches `chat.MAX_FILE_BYTES` (25 MiB) and the daemon's
         * `MAX_FILE_ATTACHMENT_BYTES`. Files above 512 KiB stream via `draft_attachment_chunk`.
         */
        const val MAX_FILE_BYTES = 25 * 1024 * 1024
        const val FILE_TOO_LARGE = "Files up to 25 MB can be attached."
        private val detached = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    }
}
