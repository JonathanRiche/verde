package dev.verdeai.app

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.automirrored.filled.KeyboardArrowRight
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.input.key.KeyEventType
import androidx.compose.ui.input.key.key
import androidx.compose.ui.input.key.onPreviewKeyEvent
import androidx.compose.ui.input.key.type
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import dev.verdeai.core.CompanionEntry
import dev.verdeai.core.CompanionOpenedSkill
import dev.verdeai.core.CompanionSkill
import dev.verdeai.core.CompanionSkillsView

/*
 * Companion Skills tab on Android: lists private skills, reads full SKILL.md content, edits with
 * UTF-8 byte cap + conflict-safe fingerprint saves, and removes with confirmation. Mirrors
 * MemoryTab's styling and editor while never silently truncating text.
 */

internal const val SKILL_MAX_BYTES = 64 * 1024
internal const val COMPANION_SKILLS = "companion-skills"
internal const val SKILL_EDITOR = "skill-editor"

// ---- Pure (unit tested) ----

internal fun skillUtf8Bytes(text: String): Int = text.toByteArray(Charsets.UTF_8).size

internal fun isSkillTooLarge(text: String): Boolean = skillUtf8Bytes(text) > SKILL_MAX_BYTES

internal fun skillProblemLabel(problem: String?): String? = when (problem) {
    null, "" -> null
    "invalid_frontmatter" -> "Its header needs fixing"
    "name_mismatch" -> "Its name doesn't match its folder"
    "too_large" -> "Too large to open"
    "invalid_utf8", "unreadable" -> "Can't be read"
    else -> "Can't be read"
}

internal fun skillEmptyText(companionName: String): String =
    "$companionName has no skills yet. Ask $companionName to turn something it does well into a skill."

/** What removing deletes besides SKILL.md; null [otherFiles] when the list doesn't say. */
internal fun skillRemoveConfirmText(otherFiles: Long?): String = when {
    otherFiles == null -> "Any other files in its folder will be deleted too. This can't be undone."
    otherFiles <= 0L -> "This can't be undone."
    otherFiles == 1L -> "1 other file in its folder will be deleted too. This can't be undone."
    else -> "$otherFiles other files in its folder will be deleted too. This can't be undone."
}

/** Readable text for a failed skill call; the same wording as iOS. */
internal fun skillErrorText(code: String?): String = when (code) {
    "skill_conflict" -> "This skill changed since you opened it."
    "skill_not_found" -> "This companion no longer has that skill."
    "skill_too_large" -> "Too long: skills are capped at 64 KB."
    "skill_content_invalid" -> "Start SKILL.md with a name and a description between two --- lines. The name must match the skill."
    "skill_name_invalid" -> "Skill names use lowercase letters, digits and dashes."
    "skill_symlink" -> "This skill is behind a symbolic link, which Verde does not follow."
    "unsupported" -> "Skills need a newer Verde."
    "insufficient_scope" -> "This device isn't allowed to do that on the computer."
    "not_found" -> "That companion was removed on another device."
    "busy" -> "Still saving earlier changes. Try again in a moment."
    "offline", "cancelled" -> "Connect to the computer to use skills."
    "timeout" -> "The computer didn't answer in time. Try again."
    else -> "Couldn't reach the computer. Try again."
}

internal fun isSkillConflict(result: CompanionSave): Boolean =
    result is CompanionSave.Failed && result.code == "skill_conflict"

internal fun legacyCopyRemains(skills: List<CompanionSkill>, removedName: String): Boolean =
    skills.any { it.name == removedName }

/** The core opens only names like these; a chip may carry any folder name. */
internal fun isSkillName(name: String): Boolean = name.isNotEmpty() && name.all { it in 'a'..'z' || it in '0'..'9' || it == '-' }

internal fun shouldAutoOpenSkill(
    loaded: Boolean,
    selectedName: String?,
    opened: CompanionOpenedSkill?,
    editing: Boolean,
    lastRequestedName: String?,
): Boolean {
    if (!loaded || selectedName.isNullOrEmpty() || editing) return false
    if (opened != null && opened.name == selectedName) return false
    return lastRequestedName != selectedName
}

internal fun isCurrentSkillCallback(
    sentCompanionId: String,
    sentSkillName: String,
    currentCompanionId: String,
    currentSkillName: String?,
    sentToken: Int,
    currentToken: Int,
): Boolean =
    sentCompanionId == currentCompanionId &&
        sentSkillName == currentSkillName &&
        sentToken == currentToken

// ---- UI ----

@Composable
internal fun SkillsTab(companion: CompanionModel, entry: CompanionEntry) {
    val view by companion.skills.collectAsState()
    val state by companion.state.collectAsState()
    LaunchedEffect(entry.id) { companion.refreshSkills(entry.id) }
    val mine = view?.takeIf { it.companion_id == entry.id }

    // The open editor lives in the model, so rotating or folding the phone keeps the draft.
    @Composable
    fun <T> kept(name: String, initial: T) = remember(entry.id) { companion.editorState("skill/${entry.id}/$name", initial) }

    var selectedName by rememberSaveable(entry.id) { mutableStateOf<String?>(null) }
    var editing by kept("editing", false)
    var draft by kept("draft", "")
    var baseText by kept("baseText", "")
    var baseFingerprint by kept("baseFingerprint", "")
    /** The skill [draft] belongs to: the selection doesn't outlive this screen, the draft does. */
    var draftName by kept("draftName", "")
    var saving by kept("saving", false)
    var awaitingReload by kept("awaitingReload", false)
    var sawReloadLoading by kept("sawReloadLoading", false)
    var conflict by kept("conflict", false)
    var saveError by kept<String?>("error", null)

    var confirmRemove by remember(entry.id) { mutableStateOf(false) }
    var removing by remember(entry.id) { mutableStateOf(false) }
    var removeError by remember(entry.id) { mutableStateOf<String?>(null) }
    var pendingRemovedName by remember(entry.id) { mutableStateOf<String?>(null) }
    var sawRemoveRefreshLoading by remember(entry.id) { mutableStateOf(false) }
    var preRemoveSkills by remember(entry.id) { mutableStateOf<List<CompanionSkill>?>(null) }
    var legacyNotice by remember(entry.id) { mutableStateOf<String?>(null) }

    var autoOpenedName by remember(entry.id) { mutableStateOf<String?>(null) }
    var writeToken by kept("token", 0)
    var removeToken by remember(entry.id) { mutableIntStateOf(0) }
    val currentCompanionId by rememberUpdatedState(entry.id)
    val currentSelectedName by rememberUpdatedState(selectedName)

    val opened = mine?.opened?.takeIf { it.name == selectedName }
    val selectedRow = selectedName?.let { name -> mine?.skills?.firstOrNull { it.name == name } }

    val select: (String) -> Unit = { name ->
        writeToken += 1
        removeToken += 1
        selectedName = name
        autoOpenedName = name
        editing = false
        saving = false
        conflict = false
        saveError = null
        awaitingReload = false
        sawReloadLoading = false
        confirmRemove = false
        removing = false
        removeError = null
        legacyNotice = null
        companion.openSkill(entry.id, name)
    }
    // A "Using skill" chip names a skill to open here. An editor left open comes back first: a save
    // in flight finishes, and a changed draft of another skill is asked about below.
    val request = companion.skillRequest?.takeIf { it.companionId == entry.id }
    val unsaved = editing && draft != baseText && !awaitingReload
    LaunchedEffect(entry.id, request, saving, unsaved) {
        if (editing && selectedName == null && draftName.isNotEmpty()) selectedName = draftName
        if (request == null || saving) return@LaunchedEffect
        if (!unsaved) select(request.name) else if (draftName != request.name) return@LaunchedEffect
        companion.skillRequest = null
    }

    // Reopen a restored or reconnected selection once the list is loaded, without looping on
    // failure or touching an active draft.
    LaunchedEffect(entry.id, mine?.loaded) {
        if (mine?.loaded != true) autoOpenedName = null
    }
    LaunchedEffect(entry.id, mine?.loaded, selectedName, opened?.name, editing) {
        val name = selectedName
        if (name != null && shouldAutoOpenSkill(mine?.loaded == true, name, opened, editing, autoOpenedName)) {
            autoOpenedName = name
            companion.openSkill(entry.id, name)
        }
    }

    // Apply a deliberate Reload once the core's re-read settles; background refreshes never touch draft.
    LaunchedEffect(awaitingReload, opened?.loading, opened?.fingerprint, opened?.content, opened?.error) {
        if (!awaitingReload) return@LaunchedEffect
        if (opened?.loading == true) {
            sawReloadLoading = true
            return@LaunchedEffect
        }
        if (opened != null && (sawReloadLoading || opened.fingerprint != baseFingerprint || opened.error != null)) {
            awaitingReload = false
            sawReloadLoading = false
            if (opened.error != null) {
                saveError = skillErrorText(opened.error.code)
            } else {
                draft = opened.content
                baseText = opened.content
                baseFingerprint = opened.fingerprint
                conflict = false
                saveError = null
            }
        }
    }

    // After a remove succeeds, check the refreshed list to see if an older copy remains.
    LaunchedEffect(pendingRemovedName, mine?.loading, mine?.skills) {
        val target = pendingRemovedName ?: return@LaunchedEffect
        val current = mine ?: return@LaunchedEffect
        if (current.loading) {
            sawRemoveRefreshLoading = true
            return@LaunchedEffect
        }
        val listChanged = preRemoveSkills != null && current.skills != preRemoveSkills
        if (sawRemoveRefreshLoading || listChanged) {
            if (legacyCopyRemains(current.skills, target)) {
                legacyNotice = "An older copy of $target is now in use."
            }
            pendingRemovedName = null
            sawRemoveRefreshLoading = false
            preRemoveSkills = null
        }
    }

    val currentView = view
    val currentSelected = selectedName
    when {
        currentView != null && !currentView.supported -> SkillsNote("Skills need a newer Verde.")
        mine == null || (!mine.loaded && mine.error == null) ->
            Box(Modifier.fillMaxWidth().padding(24.dp), contentAlignment = Alignment.Center) { CircularProgressIndicator() }
        !mine.loaded -> Column {
            SkillsNote(skillErrorText(mine.error?.code))
            TextButton(onClick = { companion.refreshSkills(entry.id) }, modifier = Modifier.padding(horizontal = 12.dp).testTag("skills-retry")) { Text("Try again") }
        }
        currentSelected != null -> {
            val name = currentSelected
            val closeDetail = {
                writeToken += 1
                removeToken += 1
                selectedName = null
                autoOpenedName = null
                editing = false
                saving = false
                conflict = false
                saveError = null
                awaitingReload = false
                sawReloadLoading = false
                confirmRemove = false
                removing = false
                removeError = null
            }
            BackHandler(enabled = !editing && !confirmRemove) { closeDetail() }
            Column(
                Modifier
                    .fillMaxSize()
                    .testTag("companion-skill-detail")
                    .onPreviewKeyEvent { event ->
                        if (event.type == KeyEventType.KeyDown && event.key == Key.Escape && !editing && !confirmRemove) {
                            closeDetail()
                            true
                        } else false
                    },
            ) {
                Row(
                    Modifier.fillMaxWidth().heightIn(min = 48.dp).padding(horizontal = 4.dp, vertical = 4.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(4.dp),
                ) {
                    IconButton(onClick = closeDetail, modifier = Modifier.named("Back to skills list")) {
                        Icon(Icons.AutoMirrored.Filled.ArrowBack, contentDescription = null, tint = VerdeColors.Accent)
                    }
                    Text(
                        name,
                        Modifier.weight(1f),
                        style = MaterialTheme.typography.titleMedium,
                        fontWeight = FontWeight.SemiBold,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                    if (state.canEdit && opened != null && !opened.loading && opened.error == null) {
                        TextButton(
                            onClick = {
                                draft = opened.content
                                baseText = opened.content
                                baseFingerprint = opened.fingerprint
                                conflict = false
                                saveError = null
                                awaitingReload = false
                                sawReloadLoading = false
                                draftName = name
                                editing = true
                            },
                            modifier = Modifier.named("Edit $name").testTag("skill-edit-button"),
                        ) { Text("Edit") }
                    }
                    // A skill that is gone has nothing to remove.
                    if (state.canEdit && selectedRow != null) {
                        TextButton(
                            onClick = { removeError = null; confirmRemove = true },
                            modifier = Modifier.named("Remove $name").testTag("skill-remove-button"),
                        ) { Text("Remove", color = MaterialTheme.colorScheme.error) }
                    }
                }
                HorizontalDivider(color = VerdeColors.Border)
                when {
                    opened == null && !isSkillName(name) -> SkillsNote(skillErrorText("skill_name_invalid"))
                    opened == null || opened.loading ->
                        Box(Modifier.fillMaxWidth().padding(24.dp), contentAlignment = Alignment.Center) { CircularProgressIndicator() }
                    opened.error != null ->
                        SkillsNote(skillErrorText(opened.error.code))
                    else -> Column(
                        Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(horizontal = 16.dp, vertical = 12.dp),
                    ) {
                        SelectionContainer {
                            Text(
                                opened.content.ifBlank { "Empty." },
                                style = MaterialTheme.typography.bodySmall,
                                color = if (opened.content.isBlank()) VerdeColors.Subtle else VerdeColors.Text,
                            )
                        }
                    }
                }
            }

            if (editing) {
                val tooBig = isSkillTooLarge(draft)
                var confirmDiscard by rememberSaveable { mutableStateOf(false) }
                val closeEditor: () -> Unit = {
                    editing = false
                    conflict = false
                    saveError = null
                    awaitingReload = false
                    sawReloadLoading = false
                }
                // Cancel, Back and a tap outside. A draft being reloaded was already given up.
                val cancel: () -> Unit = {
                    if (!saving) { if (draft != baseText && !awaitingReload) confirmDiscard = true else closeEditor() }
                }
                AlertDialog(
                    onDismissRequest = cancel,
                    title = { LiveOverModal(); Text("Edit $name") },
                    text = {
                        Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                            OutlinedTextField(
                                value = draft,
                                onValueChange = {
                                    if (!saving && !awaitingReload) {
                                        draft = it
                                        if (saveError != null && !conflict) saveError = null
                                    }
                                },
                                readOnly = saving || awaitingReload,
                                minLines = 6,
                                maxLines = 14,
                                isError = tooBig,
                                // Short windows shrink the text first, so the message and Reload stay visible.
                                modifier = Modifier.weight(1f, fill = false).fillMaxWidth().named("Edit $name").testTag(SKILL_EDITOR),
                            )
                            if (tooBig) {
                                SelectionContainer {
                                    Text(
                                        "Too long: skills are capped at 64 KB.",
                                        style = MaterialTheme.typography.bodySmall,
                                        color = MaterialTheme.colorScheme.error,
                                    )
                                }
                            }
                            saveError?.let { message ->
                                SelectionContainer {
                                    Text(
                                        message,
                                        style = MaterialTheme.typography.bodySmall,
                                        color = MaterialTheme.colorScheme.error,
                                    )
                                }
                            }
                            if (conflict) {
                                OutlinedButton(
                                    onClick = {
                                        awaitingReload = true
                                        sawReloadLoading = false
                                        saveError = null
                                        companion.openSkill(entry.id, name)
                                    },
                                    enabled = !saving && !awaitingReload,
                                    shape = MaterialTheme.shapes.small,
                                    modifier = Modifier.named("Reload $name").testTag("skill-reload-button"),
                                ) { Text(if (awaitingReload) "Reloading\u2026" else "Reload, drop my draft") }
                            }
                        }
                    },
                    confirmButton = {
                        TextButton(
                            onClick = {
                                if (saving || tooBig || awaitingReload) return@TextButton
                                val sentCompanion = entry.id
                                val sentSkill = name
                                val token = ++writeToken
                                saving = true
                                conflict = false
                                saveError = null
                                companion.writeSkill(sentCompanion, sentSkill, draft, baseFingerprint) { result ->
                                    if (!isCurrentSkillCallback(sentCompanion, sentSkill, currentCompanionId, currentSelectedName, token, writeToken)) {
                                        return@writeSkill
                                    }
                                    saving = false
                                    when {
                                        result is CompanionSave.Saved -> {
                                            editing = false
                                            conflict = false
                                            saveError = null
                                        }
                                        isSkillConflict(result) -> {
                                            conflict = true
                                            saveError = skillErrorText("skill_conflict")
                                        }
                                        result is CompanionSave.Failed -> {
                                            saveError = skillErrorText(result.code)
                                        }
                                    }
                                }
                            },
                            enabled = !saving && !tooBig && !awaitingReload,
                            modifier = Modifier.named("Save $name").testTag("skill-save-button"),
                        ) { Text("Save") }
                    },
                    dismissButton = {
                        TextButton(
                            onClick = cancel,
                            enabled = !saving,
                            modifier = Modifier.named("Cancel editing $name"),
                        ) { Text("Cancel") }
                    },
                )
                // After the editor, so it opens on top of it.
                if (request != null && unsaved && !saving && request.name != draftName)
                    DiscardDraftDialog(onKeep = { companion.skillRequest = null }, onDiscard = { companion.skillRequest = null; select(request.name) })
                else if (confirmDiscard) DiscardDraftDialog(onKeep = { confirmDiscard = false }, onDiscard = closeEditor)
            }

            if (confirmRemove) {
                AlertDialog(
                    onDismissRequest = { if (!removing) { confirmRemove = false; removeError = null } },
                    title = { LiveOverModal(); Text("Remove $name?") },
                    text = {
                        Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                            SelectionContainer {
                                Text(skillRemoveConfirmText(selectedRow?.other_files))
                            }
                            removeError?.let { message ->
                                SelectionContainer {
                                    Text(
                                        message,
                                        style = MaterialTheme.typography.bodySmall,
                                        color = MaterialTheme.colorScheme.error,
                                    )
                                }
                            }
                        }
                    },
                    confirmButton = {
                        TextButton(
                            onClick = {
                                if (removing) return@TextButton
                                val sentCompanion = entry.id
                                val sentSkill = name
                                val token = ++removeToken
                                removing = true
                                removeError = null
                                val snapshot = mine.skills
                                companion.removeSkill(sentCompanion, sentSkill) { result ->
                                    if (!isCurrentSkillCallback(sentCompanion, sentSkill, currentCompanionId, currentSelectedName, token, removeToken)) {
                                        return@removeSkill
                                    }
                                    removing = false
                                    when (result) {
                                        is CompanionSave.Saved -> {
                                            confirmRemove = false
                                            editing = false
                                            selectedName = null
                                            autoOpenedName = null
                                            preRemoveSkills = snapshot
                                            sawRemoveRefreshLoading = false
                                            pendingRemovedName = sentSkill
                                        }
                                        is CompanionSave.Failed -> removeError = skillErrorText(result.code)
                                        CompanionSave.Unchanged -> confirmRemove = false
                                    }
                                }
                            },
                            enabled = !removing,
                            modifier = Modifier.named("Confirm remove $name").testTag("skill-confirm-remove"),
                        ) { Text("Remove skill", color = MaterialTheme.colorScheme.error) }
                    },
                    dismissButton = {
                        TextButton(
                            onClick = { confirmRemove = false; removeError = null },
                            enabled = !removing,
                            modifier = Modifier.named("Keep $name"),
                        ) { Text("Keep it") }
                    },
                )
            }
        }
        else -> SkillsList(
            view = mine,
            companionName = entry.displayName,
            notice = legacyNotice,
            onDismissNotice = { legacyNotice = null },
            onSelect = { skill -> select(skill.name) },
        )
    }
}

@Composable
private fun SkillsList(
    view: CompanionSkillsView,
    companionName: String,
    notice: String?,
    onDismissNotice: () -> Unit,
    onSelect: (CompanionSkill) -> Unit,
) {
    Column(Modifier.fillMaxSize().testTag(COMPANION_SKILLS)) {
        if (notice != null) {
            Row(
                Modifier
                    .fillMaxWidth()
                    .padding(horizontal = 12.dp, vertical = 8.dp)
                    .clip(RoundedCornerShape(10.dp))
                    .background(VerdeColors.PanelAlt)
                    .border(1.dp, VerdeColors.Border, RoundedCornerShape(10.dp))
                    .padding(horizontal = 12.dp, vertical = 8.dp)
                    .testTag("skill-legacy-notice"),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                SelectionContainer(Modifier.weight(1f)) {
                    Text(notice, style = MaterialTheme.typography.bodySmall, color = VerdeColors.Muted)
                }
                TextButton(onClick = onDismissNotice, modifier = Modifier.named("Dismiss notice")) { Text("Dismiss") }
            }
        }
        if (view.skills.isEmpty()) {
            SkillsNote(skillEmptyText(companionName))
        } else {
            LazyColumn(Modifier.fillMaxSize(), contentPadding = PaddingValues(vertical = 4.dp)) {
                items(view.skills, key = { it.name }) { skill ->
                    val problemNote = skillProblemLabel(skill.problem)
                    val a11y = listOfNotNull(skill.name, skill.description.takeIf { it.isNotBlank() }, problemNote).joinToString(", ")
                    Row(
                        Modifier
                            .fillMaxWidth()
                            .heightIn(min = 56.dp)
                            .testTag("companion-skill-row-${skill.name}")
                            .clickable(role = Role.Button, onClickLabel = "Open skill ${skill.name}") { onSelect(skill) }
                            .nameOnly(a11y)
                            .padding(horizontal = 16.dp, vertical = 8.dp),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(8.dp),
                    ) {
                        Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                            Text(
                                skill.name,
                                style = MaterialTheme.typography.bodyMedium,
                                fontWeight = FontWeight.Medium,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                            )
                            if (skill.description.isNotBlank()) {
                                Text(
                                    skill.description,
                                    style = MaterialTheme.typography.bodySmall,
                                    color = VerdeColors.Muted,
                                    maxLines = 2,
                                    overflow = TextOverflow.Ellipsis,
                                )
                            }
                            if (problemNote != null) {
                                Text(
                                    problemNote,
                                    style = MaterialTheme.typography.labelSmall,
                                    color = VerdeColors.Warning,
                                )
                            }
                        }
                        Icon(
                            Icons.AutoMirrored.Filled.KeyboardArrowRight,
                            contentDescription = null,
                            tint = VerdeColors.Subtle,
                            modifier = Modifier.size(18.dp),
                        )
                    }
                    HorizontalDivider(color = VerdeColors.Border)
                }
            }
        }
    }
}

@Composable
private fun SkillsNote(text: String) {
    Box(Modifier.fillMaxWidth().padding(24.dp), contentAlignment = Alignment.TopStart) {
        SelectionContainer { Text(text, color = VerdeColors.Muted, style = MaterialTheme.typography.bodyMedium) }
    }
}
