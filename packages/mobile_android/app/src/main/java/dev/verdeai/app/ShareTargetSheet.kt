package dev.verdeai.app

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.Send
import androidx.compose.material.icons.filled.Check
import androidx.compose.material.icons.filled.Close
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.input.pointer.PointerIcon
import androidx.compose.ui.input.pointer.pointerHoverIcon
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import dev.verdeai.core.*
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.TimeoutCancellationException
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.filterNotNull
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.serialization.json.decodeFromJsonElement
import java.util.Base64
import java.util.UUID

internal const val SHARE_SHEET_TAG = "share-target-sheet"
internal const val SHARE_SEND_BUTTON_TAG = "share-send-button"
internal const val SHARE_MESSAGE_INPUT_TAG = "share-message-input"
internal const val SHARE_ERROR_BANNER_TAG = "share-error-banner"

/**
 * Full-screen share destination picker + attached-files composer shown when another app shares
 * images or PDFs into verde. Lists Companions + Recent chats across all paired hosts, pre-selects
 * the user's last active chat, and lets them edit/remove attachments or add a message before sending.
 */
@Composable
internal fun ShareTargetSheet(
    batch: ShareBatch,
    hosts: HostsModel,
    devices: DevicesState,
    roster: UnifiedCompanionRoster,
    lastActive: LastActiveChatRecord?,
    onSent: (ShareDestination) -> Unit,
    onDismiss: () -> Unit,
) {
    val destinations = remember(devices, roster, lastActive) {
        buildShareDestinations(devices, roster, lastActive)
    }
    var pickedKey by remember(batch.id) { mutableStateOf<String?>(null) }
    val selected: ShareDestination? = remember(destinations, pickedKey) {
        val all = destinations.companions + destinations.recentChats
        pickedKey?.let { key -> all.find { it.key == key } } ?: destinations.defaultDestination
    }
    var items by remember(batch.id) { mutableStateOf(batch.items) }
    var message by remember(batch.id) { mutableStateOf(batch.initialText) }
    var sending by remember(batch.id) { mutableStateOf(false) }
    var sendError by remember(batch.id) { mutableStateOf<String?>(null) }
    val issueBanner = remember(batch.issues) { formatShareIssues(batch.issues) }
    val leftover = remember(batch.id) { mutableMapOf<String, String>() }
    val scope = rememberCoroutineScope()

    Dialog(
        onDismissRequest = { if (!sending) onDismiss() },
        properties = DialogProperties(usePlatformDefaultWidth = false, decorFitsSystemWindows = false),
    ) {
        LiveOverModal()
        Surface(
            color = VerdeColors.Background,
            modifier = Modifier.fillMaxSize().imePadding().testTag(SHARE_SHEET_TAG),
        ) {
            Column(Modifier.fillMaxSize().statusBarsPadding().navigationBarsPadding()) {
                // Header
                Row(
                    Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 12.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.SpaceBetween,
                ) {
                    Text(
                        "Share to verde",
                        style = MaterialTheme.typography.titleMedium,
                        color = VerdeColors.Text,
                        fontWeight = FontWeight.SemiBold,
                    )
                    TextButton(
                        onClick = { if (!sending) onDismiss() },
                        enabled = !sending,
                    ) {
                        Text("Cancel")
                    }
                }
                HorizontalDivider(color = VerdeColors.Border)

                // Validation / send error banner
                val bannerText = sendError ?: issueBanner
                if (bannerText != null) {
                    Surface(
                        color = VerdeColors.DangerPanel,
                        shape = RoundedCornerShape(10.dp),
                        modifier = Modifier
                            .fillMaxWidth()
                            .padding(horizontal = 16.dp, vertical = 8.dp)
                            .testTag(SHARE_ERROR_BANNER_TAG),
                    ) {
                        Text(
                            bannerText,
                            style = MaterialTheme.typography.bodySmall,
                            color = VerdeColors.Danger,
                            modifier = Modifier.padding(horizontal = 12.dp, vertical = 10.dp),
                        )
                    }
                }

                // Destination list: Companions + Recent chats across all paired hosts
                LazyColumn(
                    modifier = Modifier.weight(1f).fillMaxWidth(),
                    contentPadding = PaddingValues(horizontal = 16.dp, vertical = 10.dp),
                    verticalArrangement = Arrangement.spacedBy(6.dp),
                ) {
                    if (destinations.isEmpty) {
                        item("empty") {
                            Box(
                                Modifier.fillMaxWidth().padding(vertical = 32.dp),
                                contentAlignment = Alignment.Center,
                            ) {
                                Text(
                                    if (devices.devices.isEmpty()) "Pair a computer in verde to share files into a chat."
                                    else "Loading your companions and recent chats…",
                                    style = MaterialTheme.typography.bodyMedium,
                                    color = VerdeColors.Muted,
                                )
                            }
                        }
                    } else {
                        if (destinations.companions.isNotEmpty()) {
                            item("hdr-companions") {
                                Text(
                                    "Companions",
                                    style = SectionHeaderStyle,
                                    color = VerdeColors.Subtle,
                                    modifier = Modifier.padding(top = 4.dp, bottom = 4.dp),
                                )
                            }
                            items(destinations.companions, key = { "c:${it.key}" }) { dest ->
                                DestinationRow(
                                    dest = dest,
                                    selected = selected?.key == dest.key,
                                    enabled = !sending,
                                    onClick = {
                                        pickedKey = dest.key
                                        sendError = null
                                    },
                                )
                            }
                        }
                        if (destinations.recentChats.isNotEmpty()) {
                            item("hdr-recent") {
                                Text(
                                    "Recent chats",
                                    style = SectionHeaderStyle,
                                    color = VerdeColors.Subtle,
                                    modifier = Modifier.padding(top = 12.dp, bottom = 4.dp),
                                )
                            }
                            items(destinations.recentChats, key = { "r:${it.key}" }) { dest ->
                                DestinationRow(
                                    dest = dest,
                                    selected = selected?.key == dest.key,
                                    enabled = !sending,
                                    onClick = {
                                        pickedKey = dest.key
                                        sendError = null
                                    },
                                )
                            }
                        }
                    }
                }

                HorizontalDivider(color = VerdeColors.Border)

                // Attached-files composer pinned to the bottom
                Column(
                    Modifier
                        .fillMaxWidth()
                        .background(VerdeColors.Panel)
                        .padding(horizontal = 16.dp, vertical = 12.dp),
                    verticalArrangement = Arrangement.spacedBy(10.dp),
                ) {
                    if (items.isNotEmpty()) {
                        ShareAttachmentStrip(
                            items = items,
                            locked = sending,
                            onRemove = { id -> items = items.filterNot { it.id == id } },
                        )
                    } else {
                        Text(
                            "No valid attachments left to send.",
                            style = MaterialTheme.typography.bodySmall,
                            color = VerdeColors.Subtle,
                        )
                    }

                    // Destination summary pill
                    selected?.let { dest ->
                        Row(
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(6.dp),
                        ) {
                            Text(
                                "To:",
                                style = MaterialTheme.typography.labelSmall,
                                color = VerdeColors.Subtle,
                            )
                            Text(
                                "${dest.title} · ${dest.hostLabel}",
                                style = MaterialTheme.typography.labelMedium,
                                color = VerdeColors.Text,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                                modifier = Modifier.weight(1f, fill = false),
                            )
                            if (pickedKey == null && dest.isLastActive) {
                                Surface(
                                    color = VerdeColors.AccentWash,
                                    shape = RoundedCornerShape(6.dp),
                                ) {
                                    Text(
                                        "Last active",
                                        style = MaterialTheme.typography.labelSmall,
                                        color = VerdeColors.AccentHi,
                                        modifier = Modifier.padding(horizontal = 6.dp, vertical = 2.dp),
                                    )
                                }
                            }
                        }
                    }

                    Row(
                        Modifier.fillMaxWidth(),
                        verticalAlignment = Alignment.Bottom,
                        horizontalArrangement = Arrangement.spacedBy(8.dp),
                    ) {
                        OutlinedTextField(
                            value = message,
                            onValueChange = { if (!sending) message = it },
                            enabled = !sending,
                            placeholder = { Text("Add a message…", color = VerdeColors.Subtle) },
                            maxLines = 4,
                            shape = RoundedCornerShape(14.dp),
                            modifier = Modifier.weight(1f).testTag(SHARE_MESSAGE_INPUT_TAG),
                        )
                        val canSend = !sending && selected != null && items.isNotEmpty()
                        FilledIconButton(
                            onClick = {
                                val target = selected ?: return@FilledIconButton
                                if (items.isEmpty()) return@FilledIconButton
                                sending = true
                                sendError = null
                                scope.launch {
                                    val error = sendSharedBatch(hosts, target, message.trim(), items, leftover)
                                    sending = false
                                    if (error == null) {
                                        onSent(target)
                                    } else {
                                        sendError = error
                                    }
                                }
                            },
                            enabled = canSend,
                            colors = IconButtonDefaults.filledIconButtonColors(
                                containerColor = VerdeColors.Accent,
                                contentColor = VerdeColors.Background,
                            ),
                            modifier = Modifier
                                .size(48.dp)
                                .pointerHoverIcon(PointerIcon.Hand)
                                .testTag(SHARE_SEND_BUTTON_TAG),
                        ) {
                            if (sending) {
                                CircularProgressIndicator(
                                    modifier = Modifier.size(20.dp),
                                    strokeWidth = 2.dp,
                                    color = VerdeColors.Background,
                                )
                            } else {
                                Icon(Icons.AutoMirrored.Filled.Send, contentDescription = "Send")
                            }
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun DestinationRow(
    dest: ShareDestination,
    selected: Boolean,
    enabled: Boolean,
    onClick: () -> Unit,
) {
    val bg = if (selected) VerdeColors.AccentWash else VerdeColors.PanelAlt
    val border = if (selected) VerdeColors.Accent else VerdeColors.Border
    Surface(
        color = bg,
        shape = RoundedCornerShape(12.dp),
        modifier = Modifier
            .fillMaxWidth()
            .border(1.dp, border, RoundedCornerShape(12.dp))
            .clip(RoundedCornerShape(12.dp))
            .clickable(enabled = enabled, role = Role.RadioButton, onClick = onClick)
            .pointerHoverIcon(PointerIcon.Hand)
            .testTag("share-dest-${dest.key}"),
    ) {
        Row(
            Modifier.fillMaxWidth().padding(horizontal = 12.dp, vertical = 10.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(10.dp),
        ) {
            if (dest.companion != null) {
                CompanionAvatar(
                    dest.companion.avatar,
                    if (dest.available) CompanionState.Idle else CompanionState.Blocked,
                    size = 32.dp,
                    badges = false,
                    still = true,
                )
            } else {
                Box(
                    Modifier
                        .size(32.dp)
                        .clip(CircleShape)
                        .background(VerdeColors.PanelMuted),
                    contentAlignment = Alignment.Center,
                ) {
                    Text(
                        dest.title.firstOrNull()?.uppercaseChar()?.toString() ?: "#",
                        style = MaterialTheme.typography.labelMedium,
                        color = VerdeColors.Text,
                        fontWeight = FontWeight.SemiBold,
                    )
                }
            }
            Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(6.dp),
                ) {
                    Text(
                        dest.title,
                        style = MaterialTheme.typography.bodyMedium,
                        color = VerdeColors.Text,
                        fontWeight = if (selected) FontWeight.SemiBold else FontWeight.Normal,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                        modifier = Modifier.weight(1f, fill = false),
                    )
                    if (dest.isLastActive) {
                        Surface(
                            color = VerdeColors.PanelMuted,
                            shape = RoundedCornerShape(5.dp),
                        ) {
                            Text(
                                "Last active",
                                style = MaterialTheme.typography.labelSmall,
                                color = VerdeColors.Muted,
                                modifier = Modifier.padding(horizontal = 5.dp, vertical = 1.dp),
                            )
                        }
                    }
                }
                Text(
                    dest.subtitle,
                    style = MaterialTheme.typography.bodySmall,
                    color = if (dest.available) VerdeColors.Subtle else VerdeColors.Warning,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
            }
            if (selected) {
                Icon(
                    Icons.Filled.Check,
                    contentDescription = "Selected",
                    tint = VerdeColors.AccentHi,
                    modifier = Modifier.size(18.dp),
                )
            }
        }
    }
}

@Composable
private fun ShareAttachmentStrip(
    items: List<StagedShareItem>,
    locked: Boolean,
    onRemove: (String) -> Unit,
) {
    Row(
        Modifier.fillMaxWidth().horizontalScroll(rememberScrollState()),
        horizontalArrangement = Arrangement.spacedBy(10.dp),
    ) {
        for (item in items) key(item.id) {
            if (item.kind == AttachmentKind.IMAGE) {
                Box(Modifier.size(70.dp)) {
                    val tile = Modifier.align(Alignment.BottomStart).size(62.dp).clip(RoundedCornerShape(8.dp))
                    val preview = item.inlineBytes
                    if (preview != null) {
                        DraftImagePreview(preview, item.name, tile)
                    } else {
                        Box(tile.background(VerdeColors.PanelAlt), contentAlignment = Alignment.Center) {
                            Icon(painterResource(R.drawable.composer_attach), contentDescription = null, tint = VerdeColors.Muted)
                        }
                    }
                    if (!locked) {
                        Box(
                            Modifier
                                .align(Alignment.TopEnd)
                                .size(24.dp)
                                .background(VerdeColors.Panel, CircleShape)
                                .border(1.dp, VerdeColors.Border, CircleShape)
                                .clickable(role = Role.Button) { onRemove(item.id) }
                                .pointerHoverIcon(PointerIcon.Hand),
                            contentAlignment = Alignment.Center,
                        ) {
                            Icon(Icons.Filled.Close, contentDescription = "Remove ${item.name}", tint = VerdeColors.Text, modifier = Modifier.size(14.dp))
                        }
                    }
                }
            } else {
                Surface(
                    color = VerdeColors.PanelAlt,
                    shape = RoundedCornerShape(10.dp),
                    modifier = Modifier.border(1.dp, VerdeColors.Border, RoundedCornerShape(10.dp)),
                ) {
                    Row(
                        Modifier.padding(horizontal = 10.dp, vertical = 8.dp).widthIn(max = 220.dp),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(8.dp),
                    ) {
                        FileTypeBadge(AttachmentSupport.typeBadge(item.mime, item.name))
                        Column(Modifier.weight(1f, fill = false)) {
                            Text(
                                item.name,
                                style = MaterialTheme.typography.labelMedium,
                                color = VerdeColors.Text,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                            )
                            Text(
                                AttachmentSupport.formatFileSize(item.byteSize),
                                style = MaterialTheme.typography.labelSmall,
                                color = VerdeColors.Subtle,
                                maxLines = 1,
                            )
                        }
                        if (!locked) {
                            IconButton(
                                onClick = { onRemove(item.id) },
                                modifier = Modifier.size(28.dp).pointerHoverIcon(PointerIcon.Hand),
                            ) {
                                Icon(Icons.Filled.Close, contentDescription = "Remove ${item.name}", tint = VerdeColors.Muted, modifier = Modifier.size(16.dp))
                            }
                        }
                    }
                }
            }
        }
    }
}

/** The draft's text, a blank line, then the shared message; just the one that isn't empty otherwise. */
internal fun sharedDraftText(draft: String, message: String): String = when {
    message.isEmpty() -> draft
    draft.isBlank() -> message
    else -> draft.trimEnd() + "\n\n" + message
}

/**
 * Sends a staged share batch to [dest] through that host's `CoreHost` using the same
 * `thread_open` -> `draft_attachment_chunk` -> `draft_set` -> `send`/`followup_submit` protocol
 * as the regular composer. A chat with an unsent draft gets the message and files added to that
 * draft instead, and nothing is sent. Returns null on success or a user-facing error message.
 *
 * [leftover]: draft revisions, by destination, that this share left behind when it couldn't be sent.
 * They hold its own message and files, so trying again replaces them instead of adding to them.
 */
internal suspend fun sendSharedBatch(
    hosts: HostsModel,
    dest: ShareDestination,
    text: String,
    items: List<StagedShareItem>,
    leftover: MutableMap<String, String> = mutableMapOf(),
): String? {
    val core = hosts.core(dest.hostId) ?: return "Couldn't reach ${dest.hostLabel}."
    val composerSelector = chatSelector("composer", dest.workspaceId, dest.threadId)
    val threadSelector = chatSelector("thread", dest.workspaceId, dest.threadId)

    // Ensure the thread is open so its draft is loaded before we attach.
    val openId = UUID.randomUUID().toString()
    try {
        core.send { n, w ->
            EventThreadOpen(
                now_ms = n,
                wall_time_ms = w,
                intent_id = openId,
                workspace_id = dest.workspaceId,
                thread_id = dest.threadId,
            )
        }
    } catch (_: Exception) {
        return "Couldn't open that chat on ${dest.hostLabel}."
    }

    val initialComposer = awaitComposerReady(core, composerSelector)
        ?: return "${dest.hostLabel} is still connecting or offline. Try again once connected."
    if (!initialComposer.provider_ready) {
        return "${dest.hostLabel} is offline. Connect and try again."
    }

    fun isLeftover(view: ChatComposerView) = leftover[dest.key] == view.draft.revision
    fun hasDraft(view: ChatComposerView) = !isLeftover(view) &&
        (view.draft.text.isNotBlank() || view.draft.attachments.isNotEmpty() || view.reply != null)
    // Why a draft can't be decided on yet; until the host answers, a message on its way still is the draft.
    fun undecided(view: ChatComposerView): String? = when {
        view.send_operation?.state == "pending" -> "${dest.title} is still sending your last message. Try again in a moment."
        view.draft.persisted || isLeftover(view) -> null
        else -> "Couldn't read your draft in ${dest.title}. Open that chat and try again."
    }
    undecided(initialComposer)?.let { return it }

    // Checked before any file is handed over: over a limit, the draft and the core's files stay as they are.
    val addingToDraft = hasDraft(initialComposer)
    val already = initialComposer.draft.attachments.map { it.local_id }.toSet()
    val newItems = if (addingToDraft) items.filter { it.id !in already } else items
    if (addingToDraft && already.size + newItems.size > AttachmentSupport.MAX_ITEMS) {
        return "Your draft in ${dest.title} already has ${already.size} of the ${AttachmentSupport.MAX_ITEMS} attachments a message can have. Remove some and try again."
    }
    var totalBytes = initialComposer.draft.attachments.sumOf { it.byte_size.toLongOrNull() ?: 0L }
    val staged = mutableListOf<String>()
    // Not added: frees the files handed over for it, unless a draft holds them after all.
    suspend fun notAdded(message: String): String {
        if (!addingToDraft || staged.isEmpty()) return message
        val held = queryShareComposer(core, composerSelector)?.draft?.attachments?.map { it.local_id } ?: return message
        for (id in staged) if (id !in held) try {
            core.send { n, w -> EventDraftAttachmentChunk(now_ms = n, wall_time_ms = w, local_id = id, offset = 0uL, data_base64 = "") }
        } catch (e: CancellationException) { throw e } catch (_: Exception) { }
        return message
    }

    // Stream each attachment into client_core's blob store (or inline if small) and build draft inputs.
    val inputs = mutableListOf<AttachmentInput>()
    for (item in newItems) {
        val bytes = withContext(Dispatchers.IO) { item.readBytes() }
        if (bytes.isEmpty()) return notAdded("Couldn't read ${item.name}.")
        if (bytes.size.toLong() > AttachmentSupport.MAX_FILE_BYTES) {
            return notAdded("${item.name} is over the 25 MB limit.")
        }
        totalBytes += bytes.size
        if (addingToDraft && totalBytes > AttachmentSupport.MAX_DRAFT_BYTES) {
            return notAdded("Your draft in ${dest.title} and these files are over 100 MB together. Remove some and try again.")
        }
        val b64 = if (bytes.size <= AttachmentSupport.INLINE_THRESHOLD_BYTES) {
            withContext(Dispatchers.Default) { Base64.getEncoder().encodeToString(bytes) }
        } else {
            staged += item.id
            try {
                stageDraftAttachmentBytes(core, item.id, bytes)
            } catch (_: CoreInputRejected) {
                return notAdded("${item.name} is too large to stage on the phone.")
            } catch (_: Exception) {
                return notAdded("Couldn't stage ${item.name}.")
            }
            ""
        }
        inputs += AttachmentInput(
            local_id = item.id,
            name = item.name,
            mime = item.mime,
            byte_size = bytes.size.toString(),
            bytes_base64 = b64,
        )
    }

    // Handing the files over takes a while: decide on the draft as the core has it now.
    val composer = awaitComposerReady(core, composerSelector) ?: return notAdded("Couldn't attach files to that chat.")
    undecided(composer)?.let { return notAdded(it) }
    if (hasDraft(composer)) {
        // What the draft already has goes back by reference (no bytes): the core keeps it, and the reply quote.
        val kept = composer.draft.attachments.map {
            AttachmentInput(local_id = it.local_id, name = it.name, mime = it.mime, byte_size = it.byte_size, bytes_base64 = "")
        }
        val keptIds = kept.map { it.local_id }.toSet()
        val addedBefore = items.any { it.id in keptIds }
        val op = dispatchAndAwait(core) { id, n, w ->
            EventDraftSet(
                now_ms = n,
                wall_time_ms = w,
                intent_id = id,
                workspace_id = dest.workspaceId,
                thread_id = dest.threadId,
                text = if (addedBefore) composer.draft.text else sharedDraftText(composer.draft.text, text),
                attachments = kept + inputs.filter { it.local_id !in keptIds },
            )
        }
        if (op == null || op.state == "failed") {
            return notAdded(if (op?.error?.code == "resource_limit" || op?.error == null)
                "This doesn't fit in your draft in ${dest.title}, so nothing was added. Shorten the message or remove a file."
                else composerError(op?.error) ?: "Couldn't add this to your draft in ${dest.title}.")
        }
        SharedDraftHandoff.put(dest.hostId, dest.workspaceId, dest.threadId)
        return null
    }

    // Apply draft_set with all shared attachments and optional user message.
    val draftOp = dispatchAndAwait(core) { id, n, w ->
        EventDraftSet(
            now_ms = n,
            wall_time_ms = w,
            intent_id = id,
            workspace_id = dest.workspaceId,
            thread_id = dest.threadId,
            text = text,
            attachments = inputs,
        )
    }
    val updatedComposer = queryShareComposer(core, composerSelector) ?: composer
    leftover[dest.key] = updatedComposer.draft.revision
    if (draftOp == null) return "Couldn't attach files to that chat."
    if (draftOp.state == "failed") {
        return composerError(draftOp.error) ?: "Couldn't attach files to that chat."
    }

    val revision = updatedComposer.draft.revision
    val threadView = decodeShareThread(core, threadSelector)
    // A finished turn stays on the view; only a live one takes a queued follow-up.
    val running = threadView?.turn?.let { activeTurn(it.status) } == true

    val sendOp = dispatchAndAwait(core) { id, n, w ->
        if (running) {
            EventFollowupSubmit(
                now_ms = n,
                wall_time_ms = w,
                intent_id = id,
                workspace_id = dest.workspaceId,
                thread_id = dest.threadId,
                draft_revision = revision,
                kind = EventFollowupSubmitKind.queue,
            )
        } else {
            EventSend(
                now_ms = n,
                wall_time_ms = w,
                intent_id = id,
                workspace_id = dest.workspaceId,
                thread_id = dest.threadId,
                draft_revision = revision,
            )
        }
    } ?: return "Couldn't send to ${dest.title}."
    if (sendOp.state == "failed") {
        return composerError(sendOp.error) ?: "Couldn't send to ${dest.title}."
    }
    return null
}

/** The core's own composer view once its draft is saved and no message is on its way; whatever it is after 6 s. */
private suspend fun awaitComposerReady(core: CoreHost, selector: String): ChatComposerView? {
    var view = queryShareComposer(core, selector)
    withTimeoutOrNull(6_000L) {
        while (view?.draft?.persisted != true || view?.send_operation?.state == "pending") {
            delay(60)
            view = queryShareComposer(core, selector)
        }
    }
    return view
}

/** Asked of the core each time: `core.views` may still be an older one. */
private suspend fun queryShareComposer(core: CoreHost, selector: String): ChatComposerView? = try {
    CoreJson.decodeFromJsonElement<ComposerQuery>(core.query(selector)).data
} catch (e: CancellationException) { throw e } catch (_: Exception) { null }

private suspend fun decodeShareThread(core: CoreHost, selector: String): ChatThreadView? {
    val raw = core.views.value[selector] ?: try { core.query(selector) } catch (_: Exception) { null }
    return raw?.let { try { CoreJson.decodeFromJsonElement<ThreadQuery>(it).data } catch (_: Exception) { null } }
}

private suspend fun dispatchAndAwait(
    core: CoreHost,
    build: (id: String, now: Long, wall: Long) -> Event,
): Operation? {
    val id = UUID.randomUUID().toString()
    try {
        core.send { n, w -> build(id, n, w) }
    } catch (e: CoreInputRejected) {
        return Operation(id, "failed", LocalError(code = if (e.status == 5) "resource_limit" else "invalid_input", message = ""))
    } catch (_: Exception) {
        return null
    }
    val immediate = core.operations.value?.data?.items?.find { it.intent_id == id }
    if (immediate != null && immediate.state != "pending") return immediate
    return try {
        withTimeout(15_000L) {
            core.operations.filterNotNull().first { ops ->
                val op = ops.data?.items?.find { it.intent_id == id }
                op != null && op.state != "pending"
            }.data?.items?.find { it.intent_id == id }
        }
    } catch (_: TimeoutCancellationException) {
        core.operations.value?.data?.items?.find { it.intent_id == id }
    }
}
