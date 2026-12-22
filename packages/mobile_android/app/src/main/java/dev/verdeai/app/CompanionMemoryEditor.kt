package dev.verdeai.app

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.unit.dp
import dev.verdeai.core.CompanionEntry
import dev.verdeai.core.CompanionMemoryView

internal const val MEMORY_MAX_BYTES = 64 * 1024

/** One memory file as last read. [fingerprint] is its version; empty on a host that doesn't report one. */
internal data class MemoryFile(val file: String, val body: String, val fingerprint: String)

/** `soul`, `user`, `memory` or `topics/<name>` from the loaded view; null when it isn't there (any more). */
internal fun memoryFile(view: CompanionMemoryView, file: String): MemoryFile? = when (file) {
    "soul" -> MemoryFile(file, view.soul, view.fingerprints.soul)
    "user" -> MemoryFile(file, view.user, view.fingerprints.user)
    "memory" -> MemoryFile(file, view.memory, view.fingerprints.memory)
    else -> view.topics.firstOrNull { "topics/${it.name}" == file }?.let { MemoryFile(file, it.body, it.fingerprint) }
}

/** One open Memory editor. Kept in [CompanionModel], so rotating or folding the phone keeps the draft. */
internal class MemoryEdit(opened: MemoryFile) {
    val file = opened.file
    val base = mutableStateOf(opened)
    val text = mutableStateOf(opened.body)
    val saving = mutableStateOf(false)
    val conflict = mutableStateOf(false)
    val error = mutableStateOf<String?>(null)
}

internal fun isMemoryTooLarge(text: String): Boolean = text.toByteArray(Charsets.UTF_8).size > MEMORY_MAX_BYTES

internal fun isMemoryConflict(result: CompanionSave): Boolean =
    result is CompanionSave.Failed && result.code == "memory_conflict"

/** Asks before a changed Skills or Memory draft goes away; the same question as iOS and the file editor. */
@Composable
internal fun DiscardDraftDialog(onKeep: () -> Unit, onDiscard: () -> Unit) {
    AlertDialog(
        onDismissRequest = onKeep,
        title = { LiveOverModal(); Text("Discard your changes?") },
        confirmButton = {
            TextButton(onClick = onDiscard, modifier = Modifier.testTag("draft-discard")) { Text("Discard", color = MaterialTheme.colorScheme.error) }
        },
        dismissButton = { TextButton(onClick = onKeep, modifier = Modifier.testTag("draft-keep")) { Text("Keep editing") } },
    )
}

/**
 * Edits one memory file. The save names the version the draft started from, so it can't replace
 * something the companion wrote meanwhile, and a changed draft stays until it is saved or the user agrees to discard it.
 */
@Composable
internal fun MemoryEditDialog(companion: CompanionModel, entry: CompanionEntry, view: CompanionMemoryView?, edit: MemoryEdit, onClose: () -> Unit) {
    val file = edit.file
    var base by edit.base
    var text by edit.text
    var saving by edit.saving
    var conflict by edit.conflict
    var error by edit.error
    val tooBig = isMemoryTooLarge(text)
    // The core reads memory again after a refused save; until that lands there is nothing newer to show.
    val newer = view?.let { memoryFile(it, file) ?: MemoryFile(file, "", "") }?.takeIf { it.fingerprint != base.fingerprint }
    var confirmDiscard by rememberSaveable { mutableStateOf(false) }
    // Cancel, Back and a tap outside.
    val cancel: () -> Unit = { if (!saving) { if (text != base.body) confirmDiscard = true else onClose() } }
    AlertDialog(
        onDismissRequest = cancel,
        title = { LiveOverModal(); Text("Edit $file") },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                // Short windows shrink the text first, so the message and Reload stay visible.
                OutlinedTextField(text, { if (!saving) { text = it; if (!conflict) error = null } }, readOnly = saving, isError = tooBig,
                    minLines = 6, maxLines = 14, modifier = Modifier.weight(1f, fill = false).fillMaxWidth().named("Edit $file").testTag("memory-editor"))
                (if (tooBig) "Too long: memory files are capped at 64 KB." else error)?.let {
                    SelectionContainer { Text(it, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.error) }
                }
                if (conflict) {
                    OutlinedButton(
                        onClick = {
                            if (newer == null) companion.refreshMemory(entry.id) else {
                                base = newer
                                text = newer.body
                                conflict = false
                                error = null
                            }
                        },
                        enabled = !saving,
                        shape = MaterialTheme.shapes.small,
                        modifier = Modifier.named("Reload $file, drop my draft").testTag("memory-reload-button"),
                    ) { Text("Reload, drop my draft") }
                }
            }
        },
        confirmButton = {
            TextButton(
                onClick = {
                    if (saving || tooBig) return@TextButton
                    saving = true
                    conflict = false
                    error = null
                    companion.writeMemory(entry.id, file, text, base.fingerprint.ifEmpty { null }) { result ->
                        saving = false
                        when {
                            isMemoryConflict(result) -> {
                                conflict = true
                                error = "This file changed since you opened it, so it was not saved. Your draft is still here."
                            }
                            result is CompanionSave.Failed -> error = result.message
                            else -> { companion.refreshMemory(entry.id); onClose() }
                        }
                    }
                },
                enabled = !saving && !tooBig,
                modifier = Modifier.named("Save $file").testTag("memory-save-button"),
            ) { Text("Save") }
        },
        dismissButton = { TextButton(onClick = cancel, enabled = !saving) { Text("Cancel") } },
    )
    // After the editor, so it opens on top of it.
    if (confirmDiscard) DiscardDraftDialog(onKeep = { confirmDiscard = false }, onDiscard = onClose)
}
