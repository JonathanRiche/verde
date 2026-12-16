package dev.verdeai.app

import android.net.Uri
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.input.key.*
import androidx.compose.ui.input.pointer.PointerIcon
import androidx.compose.ui.input.pointer.pointerHoverIcon
import androidx.compose.ui.platform.LocalClipboardManager
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.unit.dp
import dev.verdeai.core.OpenedLink
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull

/** `verde://links/open?slug=<slug>` or the verified App Link `https://verdeai.link/open/<slug>`. */
internal fun isVerdeLink(uri: Uri): Boolean =
    uri.scheme == "verde" && uri.host == "links" || uri.scheme == "https" && uri.host == "verdeai.link"

internal fun verdeLinkSlug(uri: Uri): String? {
    val slug = when {
        uri.scheme == "verde" && uri.encodedAuthority == "links" && uri.encodedPath == "/open" ->
            uri.getQueryParameters("slug").singleOrNull()
        uri.scheme == "https" && uri.encodedAuthority == "verdeai.link" ->
            uri.encodedPath?.takeIf { it.startsWith("/open/") }?.removePrefix("/open/")
        else -> null
    }
    return slug?.takeIf { it.matches(verdeLinkSlugPattern) }
}

/** Ten random characters, or `<name>-<eight random characters>`; mirrors the Verde Links server. */
private val verdeLinkSlugPattern = Regex("""^(?:[a-km-np-z2-9]{10}|(?=.{10,49}\z)[a-z0-9]+(?:-[a-z0-9]+)*-[a-km-np-z2-9]{8})\z""")

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun OpenLinkSheet(slug: String, hosts: HostsState, manage: ManageModel, onDismiss: () -> Unit,
    onPair: () -> Unit, onOpened: (String, OpenedLink) -> Unit) {
    val url = "https://$slug.verdeai.link/"
    val paired = hosts.rows.filter { it.view?.auth_state == "paired" }.map { it.saved }
    val loading = hosts.rows.any { !it.fatal && (it.view == null || it.view.auth_state == "loading") }
    var selected by rememberSaveable { mutableStateOf<String?>(null) }
    val target = paired.find { it.id == (selected ?: hosts.active) } ?: paired.firstOrNull()
    var expanded by remember { mutableStateOf(false) }
    var intent by rememberSaveable { mutableStateOf<String?>(null) }
    var error by rememberSaveable { mutableStateOf<String?>(null) }
    val busy = intent != null
    @Suppress("DEPRECATION") val clipboard = LocalClipboardManager.current
    val hand = Modifier.pointerHoverIcon(PointerIcon.Hand)

    // Reattach after rotation without sending another request or following a change of active host.
    LaunchedEffect(intent) {
        val id = intent ?: return@LaunchedEffect
        val host = selected ?: return@LaunchedEffect
        val result = withTimeoutOrNull(145_000) {
            manage.observeHost(host).combine(manage.state) { view, state ->
                outcome(ManageState(host, view, state.refused), id)
            }.first { it !is JobOutcome.Pending }
        }
        val link = (result as? JobOutcome.Done)?.job?.opened_link
        if (link != null) withContext(Dispatchers.Main.immediate) { onOpened(host, link) }
        else {
            error = (result as? JobOutcome.Failed)?.message ?: "Check your workspaces before trying again."
            intent = null
        }
    }

    if (LocalAppLocked.current) return
    ModalBottomSheet(onDismissRequest = onDismiss, dragHandle = { TopModalDragHandle() },
        containerColor = VerdeColors.Panel, sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)) {
        LiveOverModal()
        KeyboardFocusRing(VerdeColors.Accent) {
            Column(Modifier.fillMaxWidth().onPreviewKeyEvent {
                if (it.key == Key.Escape && it.type == KeyEventType.KeyDown) { onDismiss(); true } else false
            }.verticalScroll(rememberScrollState()).padding(horizontal = 20.dp).padding(bottom = 20.dp),
                horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(12.dp)) {
                Text("Open in Verde", Modifier.semantics { heading() }, style = MaterialTheme.typography.titleLarge)
                SelectionContainer(Modifier.pointerHoverIcon(PointerIcon.Text)) { Text(url, color = VerdeColors.Muted) }
                if (loading || busy) {
                    CircularProgressIndicator(Modifier.size(24.dp))
                } else if (target == null) {
                    Button(onClick = onPair, modifier = hand.fillMaxWidth(), shape = MaterialTheme.shapes.small) {
                        Text("Pair a computer to open links")
                    }
                    TextButton(onClick = { clipboard.setText(AnnotatedString(url)) }, modifier = hand) { Text("Copy link") }
                } else {
                    if (paired.size > 1) Box {
                        OutlinedButton(onClick = { expanded = true }, modifier = hand.fillMaxWidth(), shape = MaterialTheme.shapes.small) {
                            Text("Computer · ${target.label}")
                            ExposedDropdownMenuDefaults.TrailingIcon(expanded)
                        }
                        DropdownMenu(expanded, onDismissRequest = { expanded = false }) {
                            paired.forEach { host ->
                                DropdownMenuItem(text = { Text(host.label) }, modifier = hand, onClick = {
                                    selected = host.id
                                    expanded = false
                                    error = null
                                })
                            }
                        }
                    }
                    Button(onClick = {
                        selected = target.id
                        error = null
                        intent = manage.openLink(target.id, slug)
                    }, modifier = hand.fillMaxWidth(), shape = MaterialTheme.shapes.small) { Text("Open on ${target.label}") }
                }
                error?.let { message ->
                    SelectionContainer(Modifier.pointerHoverIcon(PointerIcon.Text)) { Text(message, color = VerdeColors.Danger) }
                }
                SelectionContainer(Modifier.pointerHoverIcon(PointerIcon.Text)) {
                    Text("Files are copied into a new folder on your computer. Nothing runs automatically.",
                        style = MaterialTheme.typography.bodyMedium, color = VerdeColors.Muted)
                }
                TextButton(onClick = onDismiss, modifier = hand) { Text("Close") }
            }
        }
    }
}
